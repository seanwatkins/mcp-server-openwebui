#!/usr/bin/env bash
# Start/stop the Lisp MCP server for Open WebUI (also works with Claude).
set -u
cd "$(dirname "$0")"

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

export MCP_PORT="${MCP_PORT:-8765}"
export MCP_ROOT="${MCP_ROOT:-$HOME/mcp-root}"
export LOG_FILE="${LOG_FILE:-$HOME/mcp-server.log}"
export TOOLS_FILE="${TOOLS_FILE:-$PWD/tools.lisp}"

mkdir -p "$MCP_ROOT"

SESSION="mcp-server"
CMD=(sbcl --non-interactive --load "$PWD/mcp-server.lisp")

running() {
  if command -v screen >/dev/null 2>&1; then
    screen -list 2>/dev/null | grep -q "[.]$SESSION"
  else
    [ -f .mcp-server.pid ] && kill -0 "$(cat .mcp-server.pid)" 2>/dev/null
  fi
}

case "${1:-start}" in
  start)
    if running; then
      echo "mcp-server is already running (port $MCP_PORT)"
      exit 0
    fi
    if command -v screen >/dev/null 2>&1; then
      screen -dmS "$SESSION" env MCP_PORT="$MCP_PORT" MCP_ROOT="$MCP_ROOT" \
        LOG_FILE="$LOG_FILE" TOOLS_FILE="$TOOLS_FILE" \
        MCP_API_KEY="${MCP_API_KEY:-}" MCP_REQUIRE_AUTH="${MCP_REQUIRE_AUTH:-true}" \
        MCP_SERVER_URL="${MCP_SERVER_URL:-http://localhost:$MCP_PORT}" \
        "${CMD[@]}"
    else
      nohup "${CMD[@]}" >> "$LOG_FILE" 2>&1 &
      echo $! > .mcp-server.pid
    fi
    echo "Started mcp-server on port $MCP_PORT (root: $MCP_ROOT)"
    echo "  Open WebUI MCP URL: http://localhost:$MCP_PORT/mcp"
    [ -n "${MCP_API_KEY:-}" ] && echo "  Bearer key (MCP_API_KEY): set"
    ;;
  stop)
    if command -v screen >/dev/null 2>&1 && screen -list 2>/dev/null | grep -q "[.]$SESSION"; then
      screen -S "$SESSION" -X quit
      echo "Stopped mcp-server (screen session '$SESSION')"
    elif [ -f .mcp-server.pid ] && kill -0 "$(cat .mcp-server.pid)" 2>/dev/null; then
      kill "$(cat .mcp-server.pid)" && rm -f .mcp-server.pid
      echo "Stopped mcp-server"
    else
      echo "mcp-server is not running"
    fi
    ;;
  restart)
    "$0" stop
    sleep 1
    "$0" start
    ;;
  status)
    if running; then
      echo "mcp-server is running"
      exit 0
    else
      echo "mcp-server is not running"
      exit 1
    fi
    ;;
  *)
    echo "Usage: $0 {start|stop|restart|status}"
    exit 1
    ;;
esac
