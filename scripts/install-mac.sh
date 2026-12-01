#!/bin/bash
# Standalone source install: no Nix, dotfiles, Koi or Tailscale required.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SERVER="$HOME/Library/Application Support/Chirp/server"
PORT="${CHIRP_PORT:-7821}"
LABEL=dev.chirp.server
MODE=app
RESTART=1
for arg in "$@"; do
  case "$arg" in
  --server-only) MODE=server ;;
  --no-restart) RESTART=0 ;;
  --help | -h)
    echo 'Usage: scripts/install-mac.sh [--server-only] [--no-restart]'
    echo '  After updating the server it checks what answers on port 7821 (CHIRP_PORT overrides)'
    echo '  and restarts it when it is the Chirp-managed LaunchAgent; --no-restart only reports.'
    exit 0
    ;;
  *)
    echo 'Unknown option. Use --help.' >&2
    exit 64
    ;;
  esac
done
if [ "$(uname -s)" != Darwin ]; then
  echo 'This installer requires macOS 14 or later.' >&2
  exit 1
fi
if ! command -v uv >/dev/null 2>&1; then
  echo 'Install uv first: https://docs.astral.sh/uv/getting-started/installation/' >&2
  exit 1
fi
if [ "$MODE" = app ] && ! xcode-select -p >/dev/null 2>&1; then
  echo 'Install Apple Command Line Tools first: xcode-select --install' >&2
  exit 1
fi
# The server install is shared with Chirp.app's "Update Server"; it copies server/ into Application Support.
"$ROOT/server/scripts/install-server.sh" "$ROOT/server"

# A server that was already running keeps running the old code until it restarts. Say which one it is.
check_running_server() {
  local pid label command plist program
  pid=$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null | head -n 1 || true)
  [ -n "$pid" ] || return 0
  label=$(launchctl list 2>/dev/null | awk -v pid="$pid" '$1 == pid { print $3; exit }' || true)
  command=$(ps -o command= -p "$pid" 2>/dev/null || true)
  plist="$HOME/Library/LaunchAgents/$LABEL.plist"
  if [ "$label" = "$LABEL" ] && [ -f "$plist" ]; then
    program=$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)
    if [ "$RESTART" = 1 ] && [ -x "$SERVER/.venv/bin/chirp-server" ]; then
      echo "Restarting the Chirp server ($LABEL, pid $pid) so it runs the code just installed…"
      "$SERVER/.venv/bin/chirp-server" --port "$PORT" setup restart || {
        echo "Restart failed. Run: $SERVER/.venv/bin/chirp-server --port $PORT setup restart" >&2
        return 0
      }
    else
      echo "The Chirp server ($LABEL, pid $pid) is still running its old code. Restart it with:"
      echo "  $SERVER/.venv/bin/chirp-server --port $PORT setup restart"
    fi
    if [ -n "$program" ] && [ "$program" != "$SERVER/.venv/bin/python" ]; then
      echo "Note: that LaunchAgent runs $program, not the copy installed in Application Support."
      echo "To switch: $SERVER/.venv/bin/chirp-server service uninstall && $SERVER/.venv/bin/chirp-server service install"
    fi
  elif [ -n "$label" ]; then
    echo "Port $PORT is served by the LaunchAgent '$label' (pid $pid), which Chirp does not manage; it was not restarted."
    echo "  running: $command"
    echo "To use the managed server instead:"
    echo "  launchctl bootout gui/$(id -u)/$label"
    echo "  $SERVER/.venv/bin/chirp-server --port $PORT setup restart"
  else
    echo "Port $PORT is served by a process Chirp did not start (pid $pid); it was not restarted."
    echo "  running: $command"
    echo "To use the managed server instead, either quit it and run:"
    echo "  $SERVER/.venv/bin/chirp-server --port $PORT setup restart"
    echo "or run the same with 'replace' instead of 'restart' to stop it for you."
  fi
}
check_running_server

if [ "$MODE" = server ]; then
  printf 'Server installed: %s\n' "$SERVER/.venv/bin/chirp-server"
  echo 'Use its setup commands to select/download models and start the server.'
  exit 0
fi
"$ROOT/mac/scripts/make-cert.sh"
"$ROOT/mac/scripts/bundle.sh"
"$ROOT/mac/scripts/install.sh"
open "$HOME/Applications/Chirp.app" --args --models
echo 'Choose your speech/correction models in Chirp, download them, then start the server.'
