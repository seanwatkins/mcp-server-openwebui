;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;; Copyright (C) 2026 Sean Watkins <sean.watkins@gmail.com>
;;;; Modifications for Open WebUI compatibility (2026).
;;;;
;;;; mcp-server.lisp — Common Lisp MCP server, compatible with both
;;;; Open WebUI (MCP Streamable HTTP) and Claude.ai (OAuth 2.1 + PKCE).
;;;;
;;;; Tools exposed:
;;;;   write_file(path, content)   — create/overwrite a file under MCP_ROOT
;;;;   read_file(path)             — read a file under MCP_ROOT
;;;;   list_directory(path)        — list a directory under MCP_ROOT
;;;;   eval_lisp(code)             — evaluate Common Lisp in the running image
;;;;   exec_command(command)       — run a shell command (timeout + output cap)
;;;;   + any tools loaded from tools.lisp / saved-tools.lisp at startup
;;;;
;;;; Adding a tool at runtime (persists when :persist :disk is given):
;;;;   (define-tool disk_usage
;;;;     "Show disk usage for a path"
;;;;     (jobj "type" "object"
;;;;           "properties" (jobj "path" (jobj "type" "string"
;;;;                                           "description" "Path to check"))
;;;;           "required" (list "path"))
;;;;     :persist :disk
;;;;     (let ((path (or (gethash "path" args) "/")))
;;;;       (values (uiop:run-program (list "du" "-sh" path) :output :string) nil)))

;;; --- 1. Quicklisp ------------------------------------------------------------
(let ((ql-init (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
  (when (probe-file ql-init) (load ql-init)))

(require :sb-posix)
(ql:quickload '(:hunchentoot :yason :ironclad :cl-base64 :cl-ppcre :uiop :dexador
                :bordeaux-threads :usocket :sb-posix) :silent t)

;;; --- 2. Configuration --------------------------------------------------------
(defvar *port*              8765)
(defvar *bind-address*      "0.0.0.0")
(defvar *allowed-root*      "/data/projects/")
(defvar *server-url*        "http://localhost:8765")
(defvar *mcp-endpoint*      "/mcp")
(defvar *claude-endpoint*   "/claude")
(defvar *auth-token*        nil   "Static bearer token accepted in addition to OAuth tokens (MCP_API_KEY).")
(defvar *require-auth*      t     "Whether /mcp, /claude, and / require authentication.")
(defvar *tools-file*        nil)
(defvar *tools-save-file*   nil)
(defvar *log-file*          "/tmp/mcp-server.log")
(defvar *mqtt-host*         "127.0.0.1")
(defvar *mqtt-port*         1883)
(defvar *mqtt-topic*        "mcp-server/log")
(defvar *mqtt-status-topic* "mcp-server/status")
(defvar *script-directory*  nil)

(defun getenv-or (name default)
  (let ((v (uiop:getenv name)))
    (if (and v (plusp (length v))) v default)))

(defun parse-boolean (value default)
  (cond ((null value) default)
        ((member (string-downcase (string-trim '(#\Space #\Tab) value))
                 '("1" "true" "yes" "on") :test #'string=)
         t)
        ((member (string-downcase (string-trim '(#\Space #\Tab) value))
                 '("0" "false" "no" "off") :test #'string=)
         nil)
        (t default)))

(defun init-config! ()
  "Re-read all configuration from environment at startup. Safe to call repeatedly."
  (setf *port* (or (ignore-errors (parse-integer (getenv-or "MCP_PORT" "8765"))) 8765))
  (setf *bind-address* (getenv-or "MCP_BIND" "0.0.0.0"))
  (let ((root (namestring (uiop:ensure-directory-pathname
                           (getenv-or "MCP_ROOT" "/data/projects/")))))
    ;; Canonicalize trailing slash so prefix checks are directory-boundary aware.
    (setf *allowed-root*
          (let ((p (namestring (pathname root))))
            (if (uiop:string-suffix-p p "/") p (concatenate 'string p "/")))))
  (setf *server-url* (string-right-trim "/" (getenv-or "MCP_SERVER_URL"
                                                      (format nil "http://localhost:~A" *port*))))
  (let ((ep (getenv-or "MCP_ENDPOINT" "/mcp")))
    (setf *mcp-endpoint* (if (uiop:string-prefix-p "/" ep) ep (concatenate 'string "/" ep))))
  (let ((cep (getenv-or "MCP_CLAUDE_ENDPOINT" "/claude")))
    (setf *claude-endpoint* (if (uiop:string-prefix-p "/" cep)
                                cep
                                (concatenate 'string "/" cep))))
  (setf *auth-token* (let ((k (uiop:getenv "MCP_API_KEY")))
                       (and k (plusp (length k)) k)))
  (setf *require-auth* (parse-boolean (uiop:getenv "MCP_REQUIRE_AUTH") t))
  (setf *log-file* (getenv-or "LOG_FILE" "/tmp/mcp-server.log"))
  (setf *mqtt-host* (getenv-or "MQTT_HOST" "127.0.0.1"))
  (setf *mqtt-port* (or (ignore-errors (parse-integer (getenv-or "MQTT_PORT" "1883"))) 1883))
  (setf *mqtt-topic* (getenv-or "MQTT_TOPIC" "mcp-server/log"))
  (setf *mqtt-status-topic* (getenv-or "MQTT_STATUS_TOPIC" "mcp-server/status"))
  (setf *tools-file*
        (getenv-or "TOOLS_FILE"
                   (namestring (merge-pathnames "tools.lisp"
                                               (or *script-directory* (uiop:getcwd))))))
  (setf *tools-save-file*
        (let ((v (uiop:getenv "TOOLS_SAVE_FILE")))
          (cond ((and v (string-equal v "none")) nil)
                ((and v (plusp (length v))) v)
                (t (namestring (merge-pathnames ".mcp-server/saved-tools.lisp"
                                                (user-homedir-pathname)))))))
  (ignore-errors (ensure-directories-exist *allowed-root*)))

;;; --- 3. Logging & MQTT -------------------------------------------------------

(defvar *mqtt-socket* nil)
(defvar *mqtt-stream* nil)
(defvar *mqtt-enabled* (parse-boolean (uiop:getenv "MQTT_ENABLE") nil))
(defvar *log-lock* (bt:make-lock "log-lock"))
(defvar *start-time* (get-universal-time))

(defun %mqtt-bytes (s)
  (sb-ext:string-to-octets s :external-format :utf-8))

(defun %mqtt-enc-str (s)
  (let* ((b (%mqtt-bytes s)) (n (length b))
         (r (make-array (+ 2 n) :element-type '(unsigned-byte 8))))
    (setf (aref r 0) (ash n -8) (aref r 1) (logand n #xff))
    (replace r b :start1 2)
    r))

(defun %mqtt-varlen (n)
  (let (acc)
    (loop (let ((b (logand n #x7f)))
            (setf n (ash n -7))
            (push (if (> n 0) (logior b #x80) b) acc)
            (when (= n 0) (return))))
    (coerce (nreverse acc) '(vector (unsigned-byte 8)))))

(defun %mqtt-connect-pkt ()
  (let* ((vh #(0 4 77 81 84 84 4 2 0 60))
         (pl (%mqtt-enc-str "mcp-server"))
         (rl (%mqtt-varlen (+ (length vh) (length pl)))))
    (concatenate '(vector (unsigned-byte 8)) #(#x10) rl vh pl)))

(defun %mqtt-publish-pkt (topic msg)
  (let* ((tb (%mqtt-enc-str topic))
         (mb (%mqtt-bytes msg))
         (rl (%mqtt-varlen (+ (length tb) (length mb)))))
    (concatenate '(vector (unsigned-byte 8)) #(#x30) rl tb mb)))

(defun mqtt-connect ()
  (when *mqtt-enabled*
    (handler-case
        (progn
          (when *mqtt-socket*
            (ignore-errors (usocket:socket-close *mqtt-socket*)))
          (let* ((sock (usocket:socket-connect *mqtt-host* *mqtt-port*
                                               :element-type '(unsigned-byte 8)
                                               :timeout 2))
                 (stream (usocket:socket-stream sock)))
            (write-sequence (%mqtt-connect-pkt) stream)
            (finish-output stream)
            (let ((buf (make-array 4 :element-type '(unsigned-byte 8))))
              (read-sequence buf stream))
            (setf *mqtt-socket* sock *mqtt-stream* stream)
            (format t "~&[MQTT] Connected to ~A:~A~%" *mqtt-host* *mqtt-port*)))
      (error (e)
        (format t "~&[MQTT] Connect skipped/failed: ~A~%" e)
        (setf *mqtt-socket* nil *mqtt-stream* nil)))))

(defun mqtt-publish (topic message)
  (when *mqtt-stream*
    (handler-case
        (progn
          (write-sequence (%mqtt-publish-pkt topic message) *mqtt-stream*)
          (finish-output *mqtt-stream*))
      (error ()
        (ignore-errors (usocket:socket-close *mqtt-socket*))
        (setf *mqtt-socket* nil *mqtt-stream* nil)))))

(defun log-timestamp ()
  (multiple-value-bind (s m h d mo y) (decode-universal-time (get-universal-time))
    (format nil "~4D-~2,'0D-~2,'0D ~2,'0D:~2,'0D:~2,'0D" y mo d h m s)))

(defun log-message (fmt &rest args)
  (let ((line (format nil "~A ~A" (log-timestamp) (apply #'format nil fmt args))))
    (bt:with-lock-held (*log-lock*)
      (format t "~&~A~%" line)
      (finish-output)
      (handler-case
          (progn
            (ensure-directories-exist *log-file*)
            (with-open-file (f *log-file* :direction :output
                                          :if-exists :append :if-does-not-exist :create)
              (write-line line f)))
        (error () nil)) ; never spam or block requests on unwritable log files
      (mqtt-publish *mqtt-topic* line))))

;;; --- 4. Utilities ------------------------------------------------------------
(defun random-token (&optional (len 40))
  (let ((chars "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        (rng (cl:make-random-state t)))
    (coerce (loop repeat len collect (char chars (random (length chars) rng))) 'string)))

(defun base64url-encode (bytes)
  (let ((b64 (cl-base64:usb8-array-to-base64-string bytes)))
    (string-right-trim "="
      (with-output-to-string (s)
        (loop for ch across b64
              do (write-char (case ch (#\+ #\-) (#\/ #\_) (t ch)) s))))))

(defun sha256-base64url (s)
  (let ((d (ironclad:make-digest :sha256)))
    (ironclad:update-digest d (sb-ext:string-to-octets s :external-format :utf-8))
    (base64url-encode (ironclad:produce-digest d))))

(defun html-escape (s)
  (cl-ppcre:regex-replace-all
   "<" (cl-ppcre:regex-replace-all
        ">" (cl-ppcre:regex-replace-all
             "\"" (cl-ppcre:regex-replace-all
                   "&" (or s "") "&amp;")
             "&quot;")
        "&gt;")
   "&lt;"))

;;; --- 5. Path safety ----------------------------------------------------------
(defun safe-path (relative)
  "Resolve RELATIVE inside *allowed-root*. Returns an absolute pathname namestring inside
*allowed-root*, or NIL if it escapes via '..', leading '/' outside root, NUL, or symlinks."
  (let* ((raw (or relative ""))
         (clean (substitute #\/ #\\ raw)))
    (when (find #\Nul clean)
      (return-from safe-path nil))
    (let ((root (namestring (uiop:ensure-directory-pathname *allowed-root*)))
          (stack nil))
      ;; Resolve '.' and '..' on path segments. Any '..' that pops past root is rejected.
      (dolist (seg (uiop:split-string clean :separator '(#\/)))
        (cond ((or (string= seg "") (string= seg ".")) nil)
              ((string= seg "..")
               (if stack
                   (pop stack)
                   (return-from safe-path nil)))
              (t (push seg stack))))
      (let* ((parts (nreverse stack))
             (candidate (if parts
                            (concatenate 'string root (format nil "~{~A~^/~}" parts))
                            root))
             ;; If target already exists as a directory, keep trailing slash; else keep exact path.
             (real-root (ignore-errors (truename root))))
        (unless real-root
          (return-from safe-path nil))
        (let ((real-root-str (namestring (uiop:ensure-directory-pathname real-root))))
          ;; Walk up parent paths as strings until an existing filesystem entry is found,
          ;; to resolve symlinks for both existing files and new files to be written.
          (let ((probe candidate)
                (real-target nil))
            (loop while probe do
              (setf real-target (ignore-errors (truename probe)))
              (when real-target (loop-finish))
              (let ((slash (position #\/ probe :from-end t)))
                (if (and slash (plusp slash))
                    (setf probe (subseq probe 0 slash))
                    (setf probe nil))))
            (when real-target
              (let* ((rt (namestring real-target))
                     (rt-dir (if (and (plusp (length rt)) (char= (char rt (1- (length rt))) #\/))
                                 rt
                                 (string-right-trim "/" rt))))
                ;; real-root-str always ends with '/'. Compare directory boundary.
                (unless (uiop:string-prefix-p real-root-str (if (uiop:string-suffix-p rt-dir "/")
                                                              rt-dir
                                                              (concatenate 'string rt-dir "/")))
                  ;; Also allow exact root match (when candidate IS root itself).
                  (unless (string= (string-right-trim "/" rt-dir)
                                   (string-right-trim "/" real-root-str))
                    (return-from safe-path nil))))))
          candidate)))))

;;; --- 6. OAuth 2.1 state ------------------------------------------------------
(defvar *auth-codes*  (make-hash-table :test #'equal))
(defvar *auth-tokens* (make-hash-table :test #'equal))
(defvar *refresh-tokens* (make-hash-table :test #'equal))
(defvar *registered-clients* (make-hash-table :test #'equal))
(defvar *auth-lock* (bt:make-lock "auth-lock"))

(defun issue-code (redirect-uri code-challenge client-id scope resource)
  (let ((code (random-token 48)))
    (bt:with-lock-held (*auth-lock*)
      (setf (gethash code *auth-codes*)
            (list :redirect-uri redirect-uri
                  :code-challenge code-challenge
                  :client-id client-id
                  :scope scope
                  :resource resource
                  :issued (get-universal-time))))
    code))

(defun redirect-uri-allowed-p (client-id redirect-uri)
  (or (null client-id)
      (let ((entry (gethash client-id *registered-clients*)))
        (or (null entry)
            (null (getf entry :redirect-uris))
            (member redirect-uri (getf entry :redirect-uris) :test #'string=)))))

(defun consume-code (code verifier redirect-uri client-id)
  (bt:with-lock-held (*auth-lock*)
    (let ((entry (gethash code *auth-codes*)))
      (unless entry (return-from consume-code nil))
      ;; Single use even on failure (RFC 6749 §10.5).
      (remhash code *auth-codes*)
      (when (> (- (get-universal-time) (getf entry :issued)) 120)
        (return-from consume-code nil))
      (let ((saved-redirect (getf entry :redirect-uri))
            (saved-client (getf entry :client-id))
            (challenge (getf entry :code-challenge)))
        (when (and saved-redirect redirect-uri (string/= saved-redirect redirect-uri))
          (return-from consume-code nil))
        (when (and saved-client client-id (string/= saved-client client-id))
          (return-from consume-code nil))
        (when (and challenge (plusp (length challenge)))
          (unless (and verifier (plusp (length verifier))
                       (string= challenge (sha256-base64url verifier)))
            (return-from consume-code nil)))
        (values t (getf entry :scope))))))

(defun issue-token-pair (&optional scope)
  (let ((token (random-token 48))
        (refresh (random-token 48)))
    (bt:with-lock-held (*auth-lock*)
      (setf (gethash token *auth-tokens*) (get-universal-time)
            (gethash refresh *refresh-tokens*) scope))
    (log-message "[AUTH] Token issued: ~A..." (subseq token 0 8))
    (values token refresh scope)))

(defun consume-refresh-token (refresh)
  (bt:with-lock-held (*auth-lock*)
    (let ((scope (gethash refresh *refresh-tokens*)))
      (when (nth-value 1 (gethash refresh *refresh-tokens*))
        (remhash refresh *refresh-tokens*)
        (return-from consume-refresh-token (list scope))))))

(defun valid-token-p (token)
  (or (and *auth-token* token (string= token *auth-token*))
      (bt:with-lock-held (*auth-lock*)
        (and token (nth-value 1 (gethash token *auth-tokens*))))))

;;; --- 7. JSON helpers ---------------------------------------------------------
(defun jobj (&rest kv-pairs)
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on kv-pairs by #'cddr do (setf (gethash k h) v))
    h))

(defun json-encode (obj)
  "Encode OBJ as JSON.
   - Booleans: T or YASON:TRUE -> true, :FALSE or YASON:FALSE -> false, :NULL -> null.
   - NIL encodes as JSON null (pass (vector) or #() for an empty JSON array [])."
  (labels ((normalize (x)
             (cond ((stringp x) x)
                   ((eq x :false) yason:false)
                   ((eq x :true) yason:true)
                   ((eq x yason:false) yason:false)
                   ((eq x yason:true) yason:true)
                   ((eq x :null) :null)
                   ((hash-table-p x)
                    (let ((h (make-hash-table :test #'equal)))
                      (maphash (lambda (k v) (setf (gethash k h) (normalize v))) x)
                      h))
                   ((listp x) (mapcar #'normalize x))
                   ((vectorp x) (map 'vector #'normalize x))
                   ((or (eq x t) (eq x nil) (numberp x)) x)
                   (t (princ-to-string x)))))
    (with-output-to-string (s)
      (let ((yason:*symbol-encoder* #'yason:encode-symbol-as-lowercase))
        (yason:encode (normalize obj) s)))))

(defun json-parse (str)
  "Parse JSON into hash-tables for objects and VECTORS for arrays so empty [] != null."
  (when (and str (plusp (length str)))
    (ignore-errors
      (yason:parse str
                   :object-as :hash-table
                   :json-arrays-as-vectors t
                   :json-booleans-as-symbols t
                   :json-nulls-as-keyword t))))

(defun %present-p (obj key)
  (and (hash-table-p obj) (nth-value 1 (gethash key obj))))

(defun %text-or-empty (x)
  (cond ((stringp x) x)
        ((null x) "")
        (t (princ-to-string x))))

(defun format-uptime (seconds)
  (let* ((d (floor seconds 86400))
         (h (floor (mod seconds 86400) 3600))
         (m (floor (mod seconds 3600) 60))
         (s (mod seconds 60)))
    (if (> d 0)
        (format nil "~Dd ~2,'0Dh ~2,'0Dm ~2,'0Ds" d h m s)
        (format nil "~2,'0Dh ~2,'0Dm ~2,'0Ds" h m s))))

(defun start-status-thread ()
  (when *mqtt-enabled*
    (bt:make-thread
     (lambda ()
       (loop
         (when *mqtt-stream*
           (handler-case
               (let* ((uptime (- (get-universal-time) *start-time*))
                      (payload (json-encode
                                (jobj "timestamp" (log-timestamp)
                                      "uptime_s"  uptime
                                      "uptime"    (format-uptime uptime)
                                      "root"      *allowed-root*
                                      "port"      *port*
                                      "status"    "running"))))
                 (mqtt-publish *mqtt-status-topic* payload))
             (error () nil)))
         (sleep 5)))
     :name "mcp-status")))

;;; --- 8. MCP tool implementations ---------------------------------------------
(defun tool-write-file (args)
  (let* ((path    (gethash "path" args))
         (content (gethash "content" args)))
    (unless (and (stringp path) (stringp content))
      (return-from tool-write-file (values "ERROR: missing path or content" t)))
    (let ((abs (safe-path path)))
      (unless abs
        (return-from tool-write-file (values "ERROR: path outside allowed root" t)))
      (handler-case
          (progn
            (ensure-directories-exist abs)
            (with-open-file (out abs :direction :output
                                     :if-exists :supersede :if-does-not-exist :create
                                     :external-format :utf-8)
              (write-string content out))
            (log-message "[WRITE] ~A (~A chars)" path (length content))
            (values (format nil "Wrote ~A chars to ~A" (length content) path) nil))
        (error (e) (values (format nil "ERROR: ~A" e) t))))))

(defun tool-read-file (args)
  (let ((path (gethash "path" args)))
    (unless (stringp path)
      (return-from tool-read-file (values "ERROR: missing path argument" t)))
    (let ((abs (safe-path path)))
      (unless abs
        (return-from tool-read-file (values "ERROR: path outside allowed root" t)))
      (unless (probe-file abs)
        (return-from tool-read-file (values (format nil "ERROR: not found: ~A" path) t)))
      (handler-case
          (let ((content (uiop:read-file-string abs :external-format :utf-8)))
            (log-message "[READ] ~A (~A chars)" path (length content))
            (values content nil))
        (error (e) (values (format nil "ERROR: ~A" e) t))))))

(defun tool-list-directory (args)
  (let* ((rel (let ((p (gethash "path" args))) (if (stringp p) p "")))
         (abs (safe-path (if (string= rel "") "." rel))))
    (unless abs
      (return-from tool-list-directory (values "ERROR: path outside allowed root" t)))
    (unless (probe-file abs)
      (return-from tool-list-directory (values (format nil "ERROR: not found: ~A" rel) t)))
    (handler-case
        (let* ((dir (uiop:ensure-directory-pathname abs))
               (dirs  (mapcar (lambda (d)
                                (format nil "~A/" (car (last (pathname-directory d)))))
                              (uiop:subdirectories dir)))
               (files (mapcar #'file-namestring (uiop:directory-files dir)))
               (all   (sort (append dirs files) #'string<)))
          (log-message "[LIST] ~A (~A entries)" rel (length all))
          (values (if all (format nil "~{~A~^~%~}" all) "(empty directory)") nil))
      (error (e) (values (format nil "ERROR: ~A" e) t)))))

(defun tool-eval-lisp (args)
  (let ((code (gethash "code" args)))
    (unless (stringp code)
      (return-from tool-eval-lisp (values "ERROR: missing code argument" t)))
    (log-message "[EVAL] ~A" (subseq code 0 (min 80 (length code))))
    (handler-case
        (let* ((forms (let (acc)
                        (with-input-from-string (s code)
                          (loop for f = (read s nil :eof)
                                until (eq f :eof) do (push f acc)))
                        (nreverse acc)))
               (values-list nil)
               (output (with-output-to-string (*standard-output*)
                         (dolist (form forms)
                           (setf values-list (multiple-value-list (eval form))))))
               (result-str (format nil "~{~S~^~%~}" values-list))
               (text (string-trim '(#\Newline)
                                  (cond ((and (plusp (length output)) values-list)
                                         (format nil "~A~%=> ~A" output result-str))
                                        ((plusp (length output)) output)
                                        (t (format nil "=> ~A" result-str))))))
          (log-message "[EVAL] => ~A" (subseq result-str 0 (min 60 (length result-str))))
          (values (if (plusp (length text)) text "(no output)") nil))
      (sb-sys:interactive-interrupt (e)
        (declare (ignore e))
        (values "ERROR: evaluation interrupted" t))
      (error (e)
        (log-message "[EVAL] error: ~A" e)
        (values (format nil "ERROR: ~A" e) t)))))

(defparameter *exec-timeout* 30)
(defparameter *exec-max-chars* (* 50 1024))

(defun run-shell-captured (cmd timeout-secs max-chars &optional cwd)
  "Run CMD via /bin/sh in its own session (when setsid exists) so timeouts kill the
whole process group, not just the shell. Returns (values output timed-out truncated exit-code).
Reads stdout and stderr combined to prevent pipe-buffer deadlocks, up to MAX-CHARS."
  ;; SBCL's run-program places children in their own process group (pgid == process-pid),
  ;; so killpg on (process-pid proc) terminates /bin/sh and every child it spawned.
  (let* ((proc (sb-ext:run-program "/bin/sh" (list "-c" cmd)
                                   :input nil :output :stream :error :output
                                   :wait nil :external-format :utf-8
                                   :directory (or cwd *allowed-root*)))
         (stream (sb-ext:process-output proc))
         (deadline (and timeout-secs
                        (+ (get-internal-real-time)
                           (round (* timeout-secs internal-time-units-per-second)))))
         (buf (make-string-output-stream))
         (chars 0)
         (timed-out nil)
         (truncated nil)
         (finished-normally nil))
    (flet ((pump (limit)
             (loop repeat limit do
               (let ((ch (read-char-no-hang stream nil :eof)))
                 (cond ((or (null ch) (eq ch :eof)) (return))
                       (t
                        (when (or (null max-chars) (< chars max-chars))
                          (write-char ch buf))
                        (incf chars)
                        (when (and max-chars (> chars max-chars))
                          (setf truncated t)
                          (return))))))))
      (unwind-protect
           (loop
             (when (and deadline (> (get-internal-real-time) deadline))
               (setf timed-out t)
               (return))
             (pump 4096)
             (when truncated (return))
             (unless (sb-ext:process-alive-p proc)
               ;; Drain remaining buffered output.
               (pump (max 0 (- (or max-chars 1000000) chars)))
               (setf finished-normally t)
               (return))
             ;; Block briefly on FD readiness so background jobs holding the pipe
             ;; open don't spin CPU or hang us forever.
             (sb-sys:wait-until-fd-usable (sb-sys:fd-stream-fd stream) :input 0.1))
        (when (or timed-out truncated (not finished-normally) (sb-ext:process-alive-p proc))
          (let ((pid (sb-ext:process-pid proc)))
            (ignore-errors (sb-posix:kill (- pid) 9))
            (ignore-errors (sb-ext:process-kill proc 9))))
        (ignore-errors (sb-ext:process-wait proc))
        (ignore-errors (sb-ext:process-close proc)))
      (let ((out (get-output-stream-string buf)))
        (values (if (and max-chars (> (length out) max-chars))
                    (subseq out 0 max-chars)
                    out)
                timed-out
                truncated
                (sb-ext:process-exit-code proc))))))

(defun tool-exec-command (args)
  (let* ((cmd (gethash "command" args))
         (cwd (let ((c (gethash "cwd" args)))
                (cond ((or (null c) (and (stringp c) (string= c ""))) *allowed-root*)
                      ((stringp c) (or (safe-path c) (return-from tool-exec-command
                                                          (values "ERROR: cwd outside allowed root" t))))
                      (t *allowed-root*)))))
    (unless (and (stringp cmd) (plusp (length cmd)))
      (return-from tool-exec-command (values "ERROR: missing command argument" t)))
    (log-message "[EXEC] (~A) ~A" cwd cmd)
    (handler-case
        (multiple-value-bind (output timed-out truncated exit-code)
            (run-shell-captured cmd *exec-timeout* *exec-max-chars* cwd)
          (let* ((suffix (cond (timed-out
                                (format nil "~%[ERROR: command timed out after ~As and was terminated]"
                                        *exec-timeout*))
                               (truncated
                                (format nil "~%[output truncated at ~AK chars]"
                                        (floor *exec-max-chars* 1024)))
                               (t "")))
                 (is-err (or timed-out truncated (/= (or exit-code 0) 0))))
            (log-message "[EXEC] exit=~A~@[ timeout~]~@[ truncated~]"
                         exit-code timed-out truncated)
            (values (concatenate 'string output suffix) is-err)))
      (error (e) (values (format nil "ERROR: ~A" e) t)))))

;;; --- 9. Tool registry --------------------------------------------------------
;;;
;;; Built-in tools are registered with register-tool (no persistence).
;;; User tools are added with define-tool, optionally persisted to *tools-save-file*.

(defvar *tool-registry* (make-hash-table :test #'equal)
  "Maps tool name string -> (list handler-fn schema description).")
(defvar *registry-lock* (bt:make-lock "registry-lock"))

(defvar *loading-tools* nil)
(defvar *loading-saved-tools* nil)

(defun normalize-json-lists (x)
  "Recursively convert non-empty Lisp lists into vectors so JSON arrays never become null."
  (cond ((stringp x) x)
        ((hash-table-p x)
         (let ((h (make-hash-table :test #'equal)))
           (maphash (lambda (k v) (setf (gethash k h) (normalize-json-lists v))) x)
           h))
        ((listp x) (mapcar #'normalize-json-lists x))
        (t x)))

(defun register-tool (name description input-schema handler-fn)
  "Register NAME in *tool-registry*. Does not persist -- use define-tool for that."
  (let ((schema (if (hash-table-p input-schema)
                    (let ((h (normalize-json-lists input-schema)))
                      (unless (gethash "type" h) (setf (gethash "type" h) "object"))
                      (unless (hash-table-p (gethash "properties" h))
                        (setf (gethash "properties" h) (jobj)))
                      (let ((req (gethash "required" h)))
                        (when (or (null req)
                                  (and (vectorp req) (zerop (length req)))
                                  (and (listp req) (null req)))
                          (remhash "required" h)))
                      h)
                    (jobj "type" "object" "properties" (jobj)))))
    (bt:with-lock-held (*registry-lock*)
      (setf (gethash name *tool-registry*)
            (list handler-fn schema (or description ""))))
    (log-message "[TOOL] Registered: ~A" name)
    name))

(defun persist-tool-form (form target-file)
  "Append FORM as readable Lisp to TARGET-FILE."
  (handler-case
      (progn
        (ensure-directories-exist target-file)
        (with-open-file (out target-file
                             :direction :output
                             :if-exists :append
                             :if-does-not-exist :create)
          (terpri out)
          (write form :stream out :pretty t :readably t)
          (terpri out)))
    (error (e)
      (log-message "[TOOL] WARNING: could not persist to ~A: ~A" target-file e))))

(defmacro define-tool (name description input-schema &body handler-body)
  "Register a tool, optionally persisting it to disk.
   The first form of HANDLER-BODY may be :persist followed by :memory (default) or :disk."
  (let* ((persist-mode (if (and (>= (length handler-body) 2)
                                (eq (first handler-body) :persist))
                           (second handler-body)
                           :memory))
         (real-body    (if (and (>= (length handler-body) 2)
                                (eq (first handler-body) :persist))
                           (cddr handler-body)
                           handler-body))
         (name-str     (string-downcase (symbol-name name)))
         (form         `(define-tool ,name ,description ,input-schema
                          :persist ,persist-mode
                          ,@real-body)))
    `(progn
       (register-tool ,name-str
                      ,description
                      ,input-schema
                      (lambda (args) (declare (ignorable args)) ,@real-body))
       (unless (or *loading-tools* *loading-saved-tools*)
         (cond
           ((eq ,persist-mode :disk)
            (if *tools-save-file*
                (progn
                  (persist-tool-form ',form *tools-save-file*)
                  (log-message "[TOOL] Persisted (disk): ~A -> ~A" ,name-str *tools-save-file*))
                (log-message "[TOOL] WARNING: :disk requested for ~A but TOOLS_SAVE_FILE not set" ,name-str)))
           (t
            (log-message "[TOOL] Registered (memory): ~A" ,name-str))))
       ,name-str)))

(defun tools-list ()
  "Return sorted list of tool jobjs for tools/list response."
  (let (result)
    (bt:with-lock-held (*registry-lock*)
      (maphash (lambda (name entry)
                 (destructuring-bind (fn schema description) entry
                   (declare (ignore fn))
                   (push (jobj "name" name "description" description "inputSchema" schema)
                         result)))
               *tool-registry*))
    (sort result #'string< :key (lambda (h) (gethash "name" h)))))

(defun load-tools-file ()
  (if (and *tools-file* (probe-file *tools-file*))
      (handler-case
          (let ((*loading-tools* t))
            (load *tools-file*)
            (log-message "[TOOL] Loaded tools from ~A (~A total)"
                         *tools-file* (hash-table-count *tool-registry*)))
        (error (e)
          (log-message "[TOOL] ERROR loading ~A: ~A" *tools-file* e)))
      (log-message "[TOOL] No tools.lisp at ~A (optional)" *tools-file*)))

(defun load-saved-tools-file ()
  (if *tools-save-file*
      (if (probe-file *tools-save-file*)
          (handler-case
              (let ((*loading-saved-tools* t))
                (load *tools-save-file*)
                (log-message "[TOOL] Loaded saved tools from ~A" *tools-save-file*))
            (error (e)
              (log-message "[TOOL] ERROR loading saved tools ~A: ~A" *tools-save-file* e)))
          (log-message "[TOOL] No saved tools file at ~A yet" *tools-save-file*))))

(defun register-builtin-tools ()
  "Register built-in tools with descriptions reflecting the active *allowed-root*."
  (register-tool
   "write_file"
   (format nil "Write content to a file under ~A" *allowed-root*)
   (jobj "type" "object"
         "properties" (jobj "path"    (jobj "type" "string"
                                            "description" "Relative path under MCP_ROOT (e.g. notes/hello.txt)")
                            "content" (jobj "type" "string"
                                            "description" "Full file content to write"))
         "required" (vector "path" "content"))
   #'tool-write-file)

  (register-tool
   "read_file"
   (format nil "Read a file from under ~A" *allowed-root*)
   (jobj "type" "object"
         "properties" (jobj "path" (jobj "type" "string" "description" "Relative path under MCP_ROOT"))
         "required" (vector "path"))
   #'tool-read-file)

  (register-tool
   "list_directory"
   (format nil "List files and subdirectories under ~A" *allowed-root*)
   (jobj "type" "object"
         "properties" (jobj "path" (jobj "type" "string"
                                         "description" "Relative path under MCP_ROOT (default: root)")))
   #'tool-list-directory)

  (register-tool
   "eval_lisp"
   "Evaluate Common Lisp code in the running server image. Supports multiple top-level forms. Returns printed output and return values. Call with code='(+ 1 2)' to test."
   (jobj "type" "object"
         "properties" (jobj "code" (jobj "type" "string"
                                         "description" "One or more Common Lisp forms to evaluate"))
         "required" (vector "code"))
   #'tool-eval-lisp)

  (register-tool
   "exec_command"
   (format nil "Execute a shell command on the server (default working directory: ~A). Returns combined stdout/stderr. Timeout 30s, max 50KB output." *allowed-root*)
   (jobj "type" "object"
         "properties" (jobj "command" (jobj "type" "string"
                                            "description" "Shell command to execute")
                            "cwd" (jobj "type" "string"
                                        "description" "Optional working directory relative to MCP_ROOT"))
         "required" (vector "command"))
   #'tool-exec-command))

(register-builtin-tools)

;;; --- 10. MCP JSON-RPC dispatcher ---------------------------------------------
(defparameter +supported-protocol-versions+
  '("2024-11-05" "2025-03-26" "2025-06-18" "2025-11-25"))

(defparameter +default-protocol-version+ "2025-06-18")

(defun mcp-ok (id result)
  (jobj "jsonrpc" "2.0" "id" (or id :null) "result" result))

(defun mcp-err (id code message)
  (jobj "jsonrpc" "2.0" "id" (or id :null)
        "error" (jobj "code" code "message" message)))

(defun negotiated-protocol-version (params)
  (let ((v (and (hash-table-p params) (gethash "protocolVersion" params))))
    (if (and (stringp v) (member v +supported-protocol-versions+ :test #'string=))
        v
        +default-protocol-version+)))

(defun tool-server-info (args)
  (declare (ignore args))
  (let ((uptime (- (get-universal-time) *start-time*)))
    (values (format nil "Uptime: ~A~%Tools: ~A~%Host: ~A~%Root: ~A~%Lisp: ~A"
                    (format-uptime uptime)
                    (hash-table-count *tool-registry*)
                    (string-trim '(#\Newline #\Space) (uiop:run-program "hostname" :output :string))
                    *allowed-root*
                    (lisp-implementation-version))
            nil)))

(register-tool
 "server_info"
 "Returns server info: uptime, tool count, hostname, allowed root, and Lisp version."
 (jobj "type" "object" "properties" (jobj))
 #'tool-server-info)

(defun dispatch-one (req)
  "Dispatch a single JSON-RPC request object (hash-table).
   Returns a JSON-serializable response object, or NIL for notifications."
  (if (not (hash-table-p req))
      (mcp-err nil -32600 "Invalid Request")
      (let ((method (gethash "method" req))
            (id-present (nth-value 1 (gethash "id" req)))
            (id (gethash "id" req))
            (params (let ((p (gethash "params" req)))
                      (if (hash-table-p p) p (jobj)))))
        (unless (stringp method)
          (return-from dispatch-one (mcp-err (if id-present id :null) -32600 "Missing method")))
        (unless id-present (setf id nil))
        (unless (uiop:string-prefix-p "notifications/" method)
          (log-message "[REQUEST] ~A~A" method
                       (if (string= method "tools/call")
                           (format nil " -> ~A" (gethash "name" params))
                           "")))
        (cond
          ;; JSON-RPC notifications never get a response body.
          ((uiop:string-prefix-p "notifications/" method) nil)
          ((string= method "initialize")
           (let* ((info (and (hash-table-p (gethash "clientInfo" params))
                             (gethash "clientInfo" params)))
                  (client-name (and info (gethash "name" info))))
             (log-message "[INIT] Client ~A negotiating" (or client-name "?"))
             (mcp-ok id
                     (jobj "protocolVersion" (negotiated-protocol-version params)
                           "capabilities" (jobj "tools" (jobj "listChanged" :false))
                           "serverInfo" (jobj "name" "mcp-lisp-server" "version" "1.1.0"
                                             "title" "Lisp MCP Server")
                           "instructions"
                           (format nil
                                   "Live Common Lisp MCP server. Filesystem tools (read_file, write_file, list_directory) are scoped to ~A (pass paths relative to that root). eval_lisp evaluates Common Lisp in this live image. exec_command runs shell commands (in ~A). New tools can be registered at runtime with eval_lisp using (define-tool ...)."
                                   *allowed-root* *allowed-root*)))))
          ((string= method "ping")
           (mcp-ok id (jobj)))
          ((string= method "tools/list")
           (mcp-ok id (jobj "tools" (coerce (tools-list) 'vector))))
          ((string= method "tools/call")
           (let* ((name  (gethash "name" params))
                  (raw-args (gethash "arguments" params))
                  (args  (if (hash-table-p raw-args) raw-args (jobj)))
                  (entry (bt:with-lock-held (*registry-lock*)
                           (gethash (or name "") *tool-registry*))))
             (if entry
                 (handler-case
                     (multiple-value-bind (text is-err)
                         (funcall (first entry) args)
                       (mcp-ok id
                               (jobj "content"
                                     (vector (jobj "type" "text"
                                                   "text" (%text-or-empty text)))
                                     "isError" (if is-err t :false))))
                   (error (e)
                     (mcp-ok id
                             (jobj "content"
                                   (vector (jobj "type" "text"
                                                 "text" (format nil "Tool error: ~A" e)))
                                   "isError" t))))
                 (mcp-err id -32602 (format nil "Unknown tool: ~A" name)))))
          ((or (string= method "resources/list") (string= method "resources/templates/list"))
           (mcp-err id -32601 (format nil "Method not found: ~A" method)))
          ((string= method "prompts/list")
           (mcp-err id -32601 (format nil "Method not found: ~A" method)))
          (t
           (mcp-err id -32601 (format nil "Method not found: ~A" method)))))))

;;; --- 11. HTTP helpers & Streamable HTTP transport ----------------------------
(defun request-base-url ()
  "Origin (scheme://host[:port]) for the current request, respecting reverse proxy headers."
  (let* ((xfh (hunchentoot:header-in* "x-forwarded-host"))
         (host (or xfh (hunchentoot:header-in* "host")
                   (format nil "localhost:~A" *port*)))
         (xfp (hunchentoot:header-in* "x-forwarded-proto"))
         (xfssl (hunchentoot:header-in* "x-forwarded-ssl"))
         (proto (cond ((and xfp (plusp (length xfp)))
                       (first (uiop:split-string (string-downcase xfp) :separator ",")))
                      ((and xfssl (string-equal xfssl "on")) "https")
                      ((hunchentoot:ssl-p) "https")
                      (t "http"))))
    (string-right-trim "/" (format nil "~A://~A" proto (string-trim " " host)))))

(defun public-base-url ()
  "The externally visible base URL of this server.
   Prefers MCP_SERVER_URL when explicitly set, else derives from the request headers."
  (or (let ((u (uiop:getenv "MCP_SERVER_URL")))
        (and u (plusp (length u)) (string-right-trim "/" u)))
      *server-url*))

(defun full-mcp-url (&optional endpoint)
  (format nil "~A~A" (public-base-url) (or endpoint *mcp-endpoint*)))

(defun set-cors ()
  (setf (hunchentoot:header-out "Access-Control-Allow-Origin") "*")
  (setf (hunchentoot:header-out "Access-Control-Allow-Headers")
        "Content-Type, Authorization, Mcp-Session-Id, Mcp-Protocol-Version, Last-Event-ID")
  (setf (hunchentoot:header-out "Access-Control-Expose-Headers")
        "Mcp-Session-Id, Mcp-Protocol-Version, WWW-Authenticate")
  (setf (hunchentoot:header-out "Access-Control-Allow-Methods")
        "GET, POST, DELETE, OPTIONS")
  (setf (hunchentoot:header-out "Cache-Control") "no-store"))

(defun auth-bearer ()
  (let ((h (hunchentoot:header-in* "authorization")))
    (when (and h (> (length h) 7) (string-equal "Bearer " (subseq h 0 7)))
      (string-trim " " (subseq h 7)))))

(defun reject-unauthorized ()
  "Return HTTP 401 with RFC 9728 WWW-Authenticate pointing at protected-resource metadata."
  (let ((base (request-base-url)))
    (setf (hunchentoot:header-out "WWW-Authenticate")
          (format nil "Bearer resource_metadata=\"~A/.well-known/oauth-protected-resource\""
                  base)))
  (setf (hunchentoot:return-code*) 401)
  (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
  (json-encode (jobj "error" "invalid_token" "error_description" "Authentication required")))

(defun authorized-request-p ()
  (or (not *require-auth*)
      (valid-token-p (auth-bearer))))

(defun mcp-http-post-handler ()
  "Handle a JSON-RPC POST per MCP Streamable HTTP (2025-03-26 / 2025-06-18 / 2024-11-05)."
  (set-cors)
  (let ((method (hunchentoot:request-method*)))
    (cond
      ((eq method :options)
       (setf (hunchentoot:return-code*) 204)
       (return-from mcp-http-post-handler ""))
      ((eq method :get)
       ;; Open WebUI's official server returns 405 for GET when it offers no server-push stream.
       (setf (hunchentoot:header-out "Allow") "POST")
       (setf (hunchentoot:return-code*) 405)
       (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
       (return-from mcp-http-post-handler
         (json-encode (jobj "error" "Method Not Allowed" "detail" "This server is stateless; use POST"))))
      ((eq method :delete)
       ;; Stateless server: acknowledge session termination cleanly.
       (setf (hunchentoot:return-code*) 200)
       (return-from mcp-http-post-handler ""))
      ((not (eq method :post))
       (setf (hunchentoot:return-code*) 405)
       (return-from mcp-http-post-handler "")))
    (unless (authorized-request-p)
      (return-from mcp-http-post-handler (reject-unauthorized)))
    (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
    (let* ((raw (hunchentoot:raw-post-data :force-text t :external-format :utf-8))
           (trimmed (and raw (string-trim '(#\Space #\Newline #\Return #\Tab) raw))))
      (when (or (null trimmed) (string= trimmed ""))
        (setf (hunchentoot:return-code*) 400)
        (return-from mcp-http-post-handler
          (json-encode (mcp-err nil -32700 "Parse error: empty body"))))
      ;; Guard against non-JSON requests that failed urlencoded parsing in Hunchentoot.
      (let ((parsed (handler-case
                        (yason:parse trimmed :object-as :hash-table
                                             :json-arrays-as-vectors t
                                             :json-booleans-as-symbols t
                                             :json-nulls-as-keyword t)
                      (error () :parse-error))))
        (when (eq parsed :parse-error)
          (setf (hunchentoot:return-code*) 400)
          (return-from mcp-http-post-handler
            (json-encode (mcp-err nil -32700 "Parse error"))))
        ;; Batch request (JSON array): vector from json-arrays-as-vectors.
        (cond
          ((vectorp parsed)
           (let ((responses (remove nil (mapcar #'dispatch-one (coerce parsed 'list)))))
             (if (null responses)
                 ;; Pure notification batch -> 202 Accepted, empty body.
                 (progn (setf (hunchentoot:return-code*) 202) "")
                 (json-encode (coerce responses 'vector)))))
          ((hash-table-p parsed)
           (let ((response (dispatch-one parsed)))
             (if (null response)
                 ;; Notification -> 202 Accepted, empty body (NOT 400, NOT JSON "null").
                 (progn (setf (hunchentoot:return-code*) 202) "")
                 (json-encode response))))
          (t
           (setf (hunchentoot:return-code*) 400)
           (json-encode (mcp-err nil -32600 "Invalid Request"))))))))

;; Register /mcp, /claude, and / for MCP POSTs so any URL convention works.
(hunchentoot:define-easy-handler (handle-root :uri "/") ()
  (mcp-http-post-handler))

(defun mcp-endpoint-uri-p (request)
  (let ((uri (hunchentoot:script-name request)))
    (or (string= uri *mcp-endpoint*)
        (string= uri "/mcp"))))

(hunchentoot:define-easy-handler (handle-mcp :uri #'mcp-endpoint-uri-p) ()
  (mcp-http-post-handler))

(hunchentoot:define-easy-handler (handle-claude-alias :uri "/claude") ()
  (mcp-http-post-handler))

(defun serve-well-known-prm (&optional resource-path)
  (set-cors)
  (when (eq (hunchentoot:request-method*) :options)
    (setf (hunchentoot:return-code*) 204)
    (return-from serve-well-known-prm ""))
  (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
  (let ((origin (request-base-url)))
    (json-encode
     (jobj "resource" (if resource-path
                          (format nil "~A~A" origin resource-path)
                          origin)
           "authorization_servers" (list origin)
           "scopes_supported" (vector "mcp")
           "bearer_methods_supported" (vector "header")))))

(hunchentoot:define-easy-handler
    (handle-resource-meta :uri "/.well-known/oauth-protected-resource") ()
  (serve-well-known-prm))

(hunchentoot:define-easy-handler
    (handle-resource-meta-mcp :uri "/.well-known/oauth-protected-resource/mcp") ()
  (serve-well-known-prm "/mcp"))

(hunchentoot:define-easy-handler
    (handle-resource-meta-claude :uri "/.well-known/oauth-protected-resource/claude") ()
  (serve-well-known-prm "/claude"))

(defun serve-as-metadata ()
  (set-cors)
  (when (eq (hunchentoot:request-method*) :options)
    (setf (hunchentoot:return-code*) 204)
    (return-from serve-as-metadata ""))
  (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
  (let ((origin (request-base-url)))
    ;; Note: issuer is deliberately origin without a trailing slash so it matches
    ;; both OAuthMetadata AnyHttpUrl string rendering and RFC 8414 issuer equality.
    (json-encode
     (jobj "issuer" origin
           "authorization_endpoint" (format nil "~A/authorize" origin)
           "token_endpoint" (format nil "~A/token" origin)
           "registration_endpoint" (format nil "~A/register" origin)
           "response_types_supported" (vector "code")
           "response_modes_supported" (vector "query")
           "grant_types_supported" (vector "authorization_code" "refresh_token")
           "code_challenge_methods_supported" (vector "S256")
           "token_endpoint_auth_methods_supported" (vector "none" "client_secret_post")
           "scopes_supported" (vector "mcp")
           "authorization_response_iss_parameter_supported" :false))))

(hunchentoot:define-easy-handler
    (handle-oauth-discovery-alt :uri "/.well-known/oauth-authorization-server/mcp") ()
  (serve-as-metadata))

(hunchentoot:define-easy-handler
    (handle-openid-config :uri "/.well-known/openid-configuration") ()
  (serve-as-metadata))

(hunchentoot:define-easy-handler
    (handle-oauth-discovery :uri "/.well-known/oauth-authorization-server") ()
  (serve-as-metadata))

(hunchentoot:define-easy-handler (handle-register :uri "/register") ()
  (set-cors)
  (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
  (when (eq (hunchentoot:request-method*) :options)
    (setf (hunchentoot:return-code*) 204)
    (return-from handle-register ""))
  (unless (eq (hunchentoot:request-method*) :post)
    (setf (hunchentoot:return-code*) 405)
    (return-from handle-register (json-encode (jobj "error" "invalid_request"))))
  (let* ((body (json-parse (or (hunchentoot:raw-post-data :force-text t :external-format :utf-8) "{}")))
         (redirects (and body (let ((r (gethash "redirect_uris" body)))
                                (cond ((vectorp r) (coerce r 'list))
                                      ((listp r) r)
                                      (t nil)))))
         (client-id (random-token 24))
         (grant-types (let ((g (and body (gethash "grant_types" body))))
                        (cond ((vectorp g) (coerce g 'list))
                              ((listp g) g)
                              (t (list "authorization_code" "refresh_token"))))))
    (bt:with-lock-held (*auth-lock*)
      (setf (gethash client-id *registered-clients*)
            (list :redirect-uris redirects :issued (get-universal-time))))
    (log-message "[AUTH] Client registered: ~A (redirects: ~{~A~^, ~})" client-id redirects)
    ;; RFC 7591 client information response. Return a superset echoing fields Open WebUI and
    ;; Pydantic OAuthClientInformationFull expect.
    (let ((resp (jobj "client_id" client-id
                      "client_id_issued_at" (get-universal-time)
                      "token_endpoint_auth_method" "none"
                      "grant_types" (coerce (if (member "refresh_token" grant-types :test #'string=)
                                                (union grant-types '("authorization_code" "refresh_token") :test #'string=)
                                                grant-types)
                                            'vector)
                      "response_types" (vector "code")
                      "redirect_uris" (coerce redirects 'vector)
                      "application_type" "web")))
      (when body
        (dolist (key '("client_name" "scope" "client_uri" "logo_uri"))
          (let ((v (gethash key body)))
            (when (and v (not (eq v :null)))
              (setf (gethash key resp) v)))))
      (json-encode resp))))

(defun handle-authorize-response (redirect-uri state challenge client-id scope resource approved-p)
  (cond
    ((or (null redirect-uri) (string= redirect-uri ""))
     (setf (hunchentoot:return-code*) 400)
     (setf (hunchentoot:content-type*) "text/plain; charset=utf-8")
     "Missing redirect_uri")
    ((not (redirect-uri-allowed-p client-id redirect-uri))
     (setf (hunchentoot:return-code*) 400)
     (setf (hunchentoot:content-type*) "text/plain; charset=utf-8")
     "redirect_uri does not match registered redirect_uris for client_id")
    (approved-p
     ;; User clicked Authorize -> issue code and redirect with `iss` (RFC 9207) so both
     ;; Open WebUI/Authlib and the official MCP SDK accept it.
     (let* ((code (issue-code redirect-uri challenge client-id scope resource))
            (sep (if (find #\? redirect-uri :test #'char=) "&" "?"))
            (origin (request-base-url))
            (params (format nil "code=~A~A&iss=~A"
                            (hunchentoot:url-encode code)
                            (if (and state (string/= state ""))
                                (format nil "&state=~A" (hunchentoot:url-encode state))
                                "")
                            (hunchentoot:url-encode origin)))
            (location (format nil "~A~A~A" redirect-uri sep params)))
       (log-message "[AUTH] Authorization granted for client ~A" (or client-id "?"))
       (hunchentoot:redirect location :code 302)
       ""))
    (t
     (setf (hunchentoot:content-type*) "text/html; charset=utf-8")
     (format nil "<!DOCTYPE html>
<html><head><title>MCP Authorization</title>
<style>body{font-family:sans-serif;max-width:520px;margin:60px auto;padding:0 20px;color:#222}
button{background:#7c3aed;color:#fff;border:none;padding:12px 28px;font-size:16px;
border-radius:6px;cursor:pointer}button:hover{background:#6d28d9}
code{background:#f3f4f6;padding:2px 6px;border-radius:3px}</style></head>
<body><h2>Lisp MCP Server</h2>
<p>Allow this client to access your Lisp MCP tools (read/write files under <code>~A</code>, evaluate Lisp, and run shell commands)?</p>
<form method=\"post\" action=\"/authorize\">
  <input type=\"hidden\" name=\"redirect_uri\" value=\"~A\">
  <input type=\"hidden\" name=\"state\" value=\"~A\">
  <input type=\"hidden\" name=\"code_challenge\" value=\"~A\">
  <input type=\"hidden\" name=\"code_challenge_method\" value=\"~A\">
  <input type=\"hidden\" name=\"client_id\" value=\"~A\">
  <input type=\"hidden\" name=\"response_type\" value=\"code\">
  <input type=\"hidden\" name=\"scope\" value=\"~A\">
  <input type=\"hidden\" name=\"resource\" value=\"~A\">
  <button type=\"submit\">Authorize</button>
</form></body></html>"
             (html-escape *allowed-root*)
             (html-escape redirect-uri)
             (html-escape (or state ""))
             (html-escape (or challenge ""))
             "S256"
             (html-escape (or client-id ""))
             (html-escape (or scope ""))
             (html-escape (or resource ""))))))

(hunchentoot:define-easy-handler (handle-authorize :uri "/authorize") ()
  (set-cors)
  (if (eq (hunchentoot:request-method*) :post)
      (let* ((redirect-uri (hunchentoot:post-parameter "redirect_uri"))
             (state        (hunchentoot:post-parameter "state"))
             (challenge    (hunchentoot:post-parameter "code_challenge"))
             (client-id    (hunchentoot:post-parameter "client_id"))
             (scope        (hunchentoot:post-parameter "scope"))
             (resource     (hunchentoot:post-parameter "resource")))
        (handle-authorize-response redirect-uri state challenge client-id scope resource t))
      (let ((redirect-uri (hunchentoot:get-parameter "redirect_uri"))
            (state        (hunchentoot:get-parameter "state"))
            (challenge    (hunchentoot:get-parameter "code_challenge"))
            (client-id    (hunchentoot:get-parameter "client_id"))
            (scope        (hunchentoot:get-parameter "scope"))
            (resource     (hunchentoot:get-parameter "resource")))
        (handle-authorize-response redirect-uri state challenge client-id scope resource nil))))

(hunchentoot:define-easy-handler (handle-token :uri "/token") ()
  (set-cors)
  (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
  (when (eq (hunchentoot:request-method*) :options)
    (setf (hunchentoot:return-code*) 204)
    (return-from handle-token ""))
  (let ((grant-type (or (hunchentoot:post-parameter "grant_type") "authorization_code")))
    (cond
      ((string= grant-type "refresh_token")
       (let ((rt (hunchentoot:post-parameter "refresh_token")))
         (let ((info (and rt (consume-refresh-token rt))))
           (if info
               (multiple-value-bind (token new-refresh scope)
                   (issue-token-pair (first info))
                 (json-encode (jobj "access_token" token
                                    "token_type" "Bearer"
                                    "expires_in" 31536000
                                    "refresh_token" new-refresh
                                    "scope" (or scope ""))))
               (progn
                 (setf (hunchentoot:return-code*) 400)
                 (json-encode (jobj "error" "invalid_grant")))))))
      ((string= grant-type "authorization_code")
       (let ((code     (hunchentoot:post-parameter "code"))
             (verifier (hunchentoot:post-parameter "code_verifier"))
             (redirect (hunchentoot:post-parameter "redirect_uri"))
             (client   (hunchentoot:post-parameter "client_id")))
         (multiple-value-bind (ok scope) (consume-code code verifier redirect client)
           (if ok
               (multiple-value-bind (token refresh scope2) (issue-token-pair scope)
                 (json-encode (jobj "access_token" token
                                    "token_type" "Bearer"
                                    "expires_in" 31536000
                                    "refresh_token" refresh
                                    "scope" (or scope2 ""))))
               (progn
                 (setf (hunchentoot:return-code*) 400)
                 (json-encode (jobj "error" "invalid_grant")))))))
      (t
       (setf (hunchentoot:return-code*) 400)
       (json-encode (jobj "error" "unsupported_grant_type"))))))

;;; --- 12. Entry point ---------------------------------------------------------
(defclass mcp-acceptor (hunchentoot:easy-acceptor) ())

(defmethod hunchentoot:acceptor-log-message ((acceptor mcp-acceptor) log-level fmt &rest args)
  ;; Suppress noisy per-request info messages; keep warnings/errors.
  (when (member log-level '(:error :warning :fatal) :test #'eq)
    (log-message "[HTTP ~A] ~A" (string-upcase (symbol-name log-level))
                 (apply #'format nil fmt args))))

;; Use easy-acceptor's default dispatch (walks *dispatch-table*).

(defun main ()
  (init-config!)
  (register-builtin-tools)
  (unless *mqtt-enabled*
    (format t "~&[MQTT] Disabled by default (set MQTT_ENABLE=true to enable).~%"))
  (mqtt-connect)
  (start-status-thread)
  (log-message "Lisp MCP Server starting")
  (log-message "  Root       : ~A" *allowed-root*)
  (log-message "  Bind       : ~A:~A" *bind-address* *port*)
  (log-message "  Endpoint   : ~A (also /claude and /)" *mcp-endpoint*)
  (log-message "  Public URL : ~A" *server-url*)
  (log-message "  Auth       : ~A" (if *require-auth*
                                     (if *auth-token* "OAuth 2.1 + MCP_API_KEY" "OAuth 2.1")
                                     "DISABLED (MCP_REQUIRE_AUTH=false)"))
  (log-message "  Tools file : ~A" *tools-file*)
  (log-message "  Save file  : ~A" (or *tools-save-file* "not set"))
  (load-tools-file)
  (load-saved-tools-file)
  (log-message "  Tools      : ~A registered" (hash-table-count *tool-registry*))
  (let ((acceptor (make-instance 'mcp-acceptor
                                 :address *bind-address*
                                 :port *port*
                                 :access-log-destination nil
                                 :message-log-destination nil)))
    (hunchentoot:start acceptor)
    (log-message "[INFO] Server running - add ~A~A to Open WebUI (Settings > Integrations > Tools > + > MCP)"
                 *server-url* *mcp-endpoint*)
    (handler-case
        (loop (sleep 3600))
      (#+sbcl sb-sys:interactive-interrupt () #-sbcl condition ()
        (log-message "[INFO] Shutting down...")
        (hunchentoot:stop acceptor)))))

;; Only call main when running directly (not when loading into a REPL or building an image
;; with MCP_NO_AUTOSTART set).
(setf *script-directory* (and *load-truename* (directory-namestring *load-truename*)))
(unless (or (member "--save-image" sb-ext:*posix-argv* :test #'string=)
            (parse-boolean (uiop:getenv "MCP_NO_AUTOSTART") nil))
  (main))
