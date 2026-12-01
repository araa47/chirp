#!/bin/sh
# Copies build/Chirp.app to ~/Applications/Chirp.app (run bundle.sh first). Does not launch it
# and does not register a login item; use the app's "Launch at Login" for that.
set -eu
cd "$(dirname "$0")/.."
[ -d build/Chirp.app ] || { echo "build/Chirp.app missing: run scripts/bundle.sh first" >&2; exit 1; }
APP="$HOME/Applications/Chirp.app"
EXE="$APP/Contents/MacOS/ChirpMac"
mkdir -p "$HOME/Applications"
# Quit the installed copy so its files can be replaced: only processes whose executable is exactly this path (ps prints
# the full path a process started from). A debug build, a self-test or another checkout's ChirpMac keeps running, which
# `pkill -x ChirpMac` could not tell apart. Install Update's helper (install-update.sh) matches the same way.
installed_pids() { ps -axo pid=,comm= 2>/dev/null | EXE="$EXE" awk '{ pid = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if ($0 == ENVIRON["EXE"]) print pid }'; }
pids=$(installed_pids)
if [ -n "$pids" ]; then
    # shellcheck disable=SC2086
    kill $pids 2>/dev/null || true
    waited=0
    while [ -n "$(installed_pids)" ] && [ $waited -lt 20 ]; do sleep 0.5; waited=$((waited + 1)); done
fi
rm -rf "$APP"
ditto build/Chirp.app "$APP"
echo "Installed ~/Applications/Chirp.app. Start it with: open ~/Applications/Chirp.app"
