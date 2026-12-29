# Lisp MCP Server for Open WebUI (also works with Claude)

A Common Lisp MCP server built on [seanwatkins/mcp_server](https://github.com/seanwatkins/mcp_server),
adapted so it works natively with **Open WebUI** (native MCP Streamable HTTP connectors) while remaining
compatible with **Claude.ai** custom connectors.

It runs inside a live SBCL image and exposes:
- `eval_lisp` — evaluate Common Lisp in the running image, define new tools on the fly
- `exec_command` — run shell commands (timeout + output cap, process-group cleanup)
- `read_file`, `write_file`, `list_directory` — sandboxed filesystem tools under `MCP_ROOT`
- `server_info` — uptime, tool count, hostname, allowed root
- `reverse_string`, `pig_latin`, `grafana` from `tools.lisp`, plus any tools you define at runtime

## What was broken for Open WebUI (and fixed)

1. **MCP Streamable HTTP compliance**
   - `notifications/initialized` (and other notifications) returned `""` with HTTP `200`, which MCP clients
     treat as a protocol error. Now they return **HTTP 202 Accepted** with an empty body.
   - `GET` on the MCP endpoint returned `400 invalid JSON`. Now `GET` returns **HTTP 405 Method Not Allowed**
     (with `Allow: POST`), matching Open WebUI's own stateless MCP server and preventing client GET-stream retries.
   - `DELETE` (session termination) is answered with **HTTP 200** so clients don't log session errors on close.
   - Protocol version negotiation now echoes supported versions (including `2025-03-26`, `2025-06-18`, `2025-11-25`)
     instead of hardcoding `2024-11-05`.
2. **Tool schema / JSON encoding bugs**
   - Upstream `list_directory` sent `"required": null` because Yason encodes NIL as `null` and empty lists are `NIL`.
     Now `required` is omitted when empty and non-empty lists are encoded as JSON arrays; `inputSchema` always
     contains `"type": "object"` and `"properties": {...}`.
   - `isError` was omitted on success; it is now always a proper boolean.
   - Unknown tools returned `isError: true` inside a 200 result instead of a JSON-RPC error (`-32602`).
3. **Authentication & OAuth 2.1 (Open WebUI supports `None`, `Bearer`, and `OAuth 2.1`)**
   - Upstream only worked with OAuth 2.0 (Claude-specific flow) and had **no static API key** option. Open WebUI's
     simplest connector mode is **Bearer** or **None**.
   - Added **`MCP_API_KEY`** static bearer token support (accepted alongside OAuth tokens).
   - Added **`MCP_REQUIRE_AUTH=false`** option for unauthenticated (`None`) local connectors.
   - Added `WWW-Authenticate: Bearer resource_metadata="..."` on HTTP 401, plus path-aware PRM/AS discovery
     documents (`/.well-known/oauth-protected-resource`, `/.well-known/oauth-protected-resource/mcp`,
     `/.well-known/oauth-authorization-server`, `/.well-known/openid-configuration`).
   - Fixed OAuth endpoints for Open WebUI's Starlette Authlib client:
     - Dynamic client registration (`/register`) now echoes `application_type`, `grant_types` including
       `refresh_token`, and all fields `OAuthClientInformationFull` expects.
     - Authorization responses include `iss` (RFC 9207) and validate `redirect_uri` and `client_id` at token exchange.
     - Token endpoint supports `refresh_token` grant with rotation, returns `token_type: "Bearer"`, `expires_in`,
       and `scope`.
4. **Runtime & tooling bugs in upstream**
   - `exec_command` deadlocked on commands that wrote more than ~64 KB to stderr (separate pipes only drained
     stdout in the main loop) and used `(process-kill proc 9 :pid)` which only killed the shell. Now stdout+stderr
     are merged and drained non-blockingly, timeouts kill the entire process group, output is capped at 50 KB,
     and the working directory defaults to `MCP_ROOT`.
   - Default `MCP_ENDPOINT` is `/mcp` (Open WebUI convention); `/claude` and `/` also work so existing Claude
     URLs keep working.
   - `LOG_FILE` defaults to a writable path (`/tmp/mcp-server.log` or `./data/mcp-server.log` in Docker) instead
     of failing on unwritable `/var/log/octopus/mcp-server.log`, and MQTT logging is opt-in (`MQTT_ENABLE=true`).

---

## Quickstart (bare metal — SBCL + Quicklisp)

Requires `sbcl` and Quicklisp (`~/quicklisp/setup.lisp`).

```bash
cp .env.example .env
# Edit .env: set MCP_ROOT and MCP_API_KEY to a long random secret

chmod +x start.sh
./start.sh            # start
./start.sh status     # check
./start.sh restart    # restart
./start.sh stop       # stop
```

Default MCP endpoint: **`http://localhost:8765/mcp`** (also `/claude` and `/`).

## Quickstart (Docker)

```bash
cp .env.example .env
# Edit MCP_API_KEY in .env

docker compose up -d --build
```

Note: with `network_mode` or standard bridge networking, point Open WebUI at a host/port it can reach.
From Open WebUI in Docker on the same host, use `http://host.docker.internal:8765/mcp` (or your Docker service name).

---

## Connecting in Open WebUI

Go to **Settings → Integrations** (admin) → **Tools / Connectors** → **`+` → `MCP`**.

Or import the included `openwebui-connector.json` via **Import JSON** and edit `url` and `key`.

### Option A — Bearer token (recommended)

1. Set `MCP_API_KEY` to a long random secret in `.env` and start the server.
2. In Open WebUI's MCP connection dialog:
   - **Type:** `MCP (Streamable HTTP)`
   - **URL:** `http://localhost:8765/mcp` (or `http://host.docker.internal:8765/mcp` if Open WebUI is in Docker)
   - **Auth:** `Bearer`
   - **Key:** the value of `MCP_API_KEY`
   - **Connection ID:** `lisp` (or `lisp-mcp`) — becomes the tool prefix in chats
3. Click **Verify Connection** — it should list `eval_lisp`, `exec_command`, `read_file`, `write_file`, etc.
4. Click **Save**.
5. In a chat, click **`+` → Tools** and switch on **Lisp MCP Server** (or add it to a model's default **Tools**
   in **Workspace → Models**).

Try asking: *"Use `eval_lisp` to compute `(fibonacci 10)` after defining a Fibonacci function in Common Lisp."*

### Option B — No authentication (trusted local network only)

1. Set `MCP_REQUIRE_AUTH=false` in `.env` and restart the server.
2. In Open WebUI:
   - **URL:** `http://localhost:8765/mcp`
   - **Auth:** `None`
3. **Verify Connection** → **Save**.

### Option C — OAuth 2.1 (per-user browser sign-in)

Works with both per-user OAuth in Open WebUI and Claude.ai custom connectors.

1. Leave `MCP_REQUIRE_AUTH=true` (and `MCP_API_KEY` can be empty).
2. Set `MCP_SERVER_URL` in `.env` to the URL Open WebUI will reach this server at (e.g. `https://mcp.example.com`
   if exposed through a tunnel or reverse proxy), and restart.
3. In **Open WebUI Admin → Settings → General**, set **WebUI URL** to your Open WebUI's public URL (for example
   `https://chat.example.com`). Without this, Open WebUI can't construct a valid `redirect_uri` for dynamic
   client registration.
4. In the MCP connection dialog:
   - **URL:** `<server-url>/mcp`
   - **Auth:** `OAuth 2.1`
   - **Connection ID:** `lisp` (no `:` or `|` characters)
5. Click **Check OAuth Discovery** (optional), then **Register Client**, then **Save**.
6. Click **Authorize OAuth** (or have each user switch the tool on in a chat and sign in).
7. On the **Lisp MCP Server** consent page, click **Authorize**. You'll be returned to Open WebUI signed in.

Note: OAuth access tokens are held in memory in the Lisp server; restarting the Lisp server means users sign in
again once via OAuth. `MCP_API_KEY` tokens persist across restarts because they come from configuration.

---

## Adding your own tools

Define tools at runtime via `eval_lisp`:

```lisp
(define-tool word_count
  "Count words in a text string."
  (jobj "type" "object"
        "properties" (jobj "text" (jobj "type" "string"))
        "required" (list "text"))
  :persist :disk
  (let ((text (gethash "text" args "")))
    (values (format nil "~A"
                    (length (remove-if (lambda (s) (string= s ""))
                                       (uiop:split-string text :separator '(#\Space #\Newline #\Tab)))))
            nil)))
```

- Omit `:persist :disk` for an in-memory tool that disappears on restart.
- With `:persist :disk`, it is appended to `TOOLS_SAVE_FILE` and loaded automatically at startup.
- You can also edit `tools.lisp` (loaded at startup via `TOOLS_FILE`).

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `MCP_PORT` | `8765` | HTTP listen port |
| `MCP_BIND` | `0.0.0.0` | Bind address |
| `MCP_ROOT` | `/data/projects` | Root directory for `read_file`, `write_file`, `list_directory` (and default `exec_command` cwd) |
| `MCP_ENDPOINT` | `/mcp` | Primary Streamable HTTP endpoint (`/claude` and `/` always work too) |
| `MCP_API_KEY` | (unset) | Optional static bearer token (used in Open WebUI Auth = `Bearer`) |
| `MCP_REQUIRE_AUTH` | `true` | Set `false` to allow unauthenticated access (Open WebUI Auth = `None`) |
| `MCP_SERVER_URL` | `http://localhost:<port>` | External URL used in status and OAuth metadata defaults |
| `TOOLS_FILE` | `tools.lisp` next to script | Optional user tools loaded at startup |
| `TOOLS_SAVE_FILE` | `~/.mcp-server/saved-tools.lisp` | File for `define-tool ... :persist :disk` (`none` disables) |
| `LOG_FILE` | `/tmp/mcp-server.log` | Log file path |
| `MQTT_ENABLE` | `false` | Enable MQTT logging (requires `MQTT_HOST`, `MQTT_PORT`, etc.) |
| `GRAFANA_URL`, `GRAFANA_USER`, `GRAFANA_PASS` | — | Used by the `grafana` tool in `tools.lisp` |

## Security note

This server intentionally exposes shell execution (`exec_command`) and Lisp evaluation (`eval_lisp`), which
can run **arbitrary commands and code as the user running SBCL**. Always require a strong `MCP_API_KEY` (or OAuth),
keep `MCP_ROOT` restricted to a dedicated directory, and do not expose it to the public internet without TLS and
a reverse proxy or tunnel you trust.

## License

GPL-3.0-or-later (same as upstream). Original code © Sean Watkins; modifications © 2026.
