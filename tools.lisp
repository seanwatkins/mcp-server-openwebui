;;;; tools.lisp — Optional extra user tools loaded at startup.
;;;; Add your own `define-tool` forms here, or call `eval_lisp` with a `define-tool`
;;;; form that includes `:persist :disk` to save it to *tools-save-file* automatically.

(define-tool reverse_string
  "Reverses a string and returns it."
  (jobj "type" "object"
        "properties" (jobj "input" (jobj "type" "string"
                                         "description" "The string to reverse"))
        "required" (list "input"))
  (let ((input (gethash "input" args)))
    (if input
        (values (reverse input) nil)
        (values "ERROR: missing input" t))))

(defun to-pig-latin (word)
  (let* ((w (string-downcase word))
         (vowels "aeiou")
         (starts-vowel (and (plusp (length w)) (find (char w 0) vowels))))
    (cond ((string= w "") "")
          (starts-vowel (concatenate 'string w "yay"))
          (t (let ((i (position-if (lambda (c) (find c vowels)) w)))
               (if i
                   (concatenate 'string (subseq w i) (subseq w 0 i) "ay")
                   (concatenate 'string w "ay")))))))

(defun pig-latin-sentence (text)
  (let ((words (uiop:split-string text :separator '(#\Space))))
    (format nil "~{~A~^ ~}" (mapcar #'to-pig-latin words))))

(define-tool pig_latin
  "Converts an English text string into Pig Latin."
  (jobj "type" "object"
        "properties" (jobj "text" (jobj "type" "string"
                                        "description" "The English text to convert to Pig Latin"))
        "required" (list "text"))
  (let ((text (gethash "text" args)))
    (if text
        (values (pig-latin-sentence text) nil)
        (values "ERROR: missing text" t))))

(define-tool grafana
  "Make a Grafana REST API call (requires GRAFANA_URL env var). method=GET/POST/PUT/DELETE, path=/api/..., body=JSON string (optional)."
  (jobj "type" "object"
        "properties"
        (jobj "method" (jobj "type" "string" "description" "HTTP method: GET POST PUT DELETE")
              "path"   (jobj "type" "string" "description" "API path e.g. /api/dashboards/uid/xxx")
              "body"   (jobj "type" "string" "description" "JSON body (for POST/PUT)"))
        "required" (list "method" "path"))
  (let ((grafana-url  (uiop:getenv "GRAFANA_URL"))
        (grafana-user (or (uiop:getenv "GRAFANA_USER") "admin"))
        (grafana-pass (or (uiop:getenv "GRAFANA_PASS") "")))
    (if (not grafana-url)
        (values "ERROR: GRAFANA_URL env var not set" t)
        (let ((method (string-upcase (or (gethash "method" args) "GET")))
              (path   (gethash "path" args))
              (body   (gethash "body" args)))
          (handler-case
              (let* ((url  (format nil "~A~A" grafana-url path))
                     (auth (cl-base64:string-to-base64-string
                            (format nil "~A:~A" grafana-user grafana-pass)))
                     (hdrs (list (cons "Authorization" (format nil "Basic ~A" auth))
                                 (cons "Content-Type" "application/json")))
                     (resp (cond ((string= method "GET")    (dexador:get    url :headers hdrs))
                                 ((string= method "POST")   (dexador:post   url :headers hdrs :content (or body "{}")))
                                 ((string= method "PUT")    (dexador:put    url :headers hdrs :content (or body "{}")))
                                 ((string= method "DELETE") (dexador:delete url :headers hdrs))
                                 (t (error "Unknown method ~A" method)))))
                (values resp nil))
            (error (e) (values (format nil "ERROR: ~A" e) t)))))))
