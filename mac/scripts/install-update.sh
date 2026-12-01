#!/bin/bash
# Install Update: the helper Chirp.app starts (detached, in its own session) after the user confirms. It carries it as
# Contents/Resources/install-update.sh, copied there by bundle.sh.
#
#   install-update.sh --repo OWNER/REPO --target SHA [--wait-pid PID] [--uv PATH] [--server-port N | --server-note TEXT]
#
#   1. Prerequisites: the Command Line Tools (xcode-select -p), git and uv. A missing one fails here, before anything
#      changes, with the exact fix.
#   2. Download: the app's own clone at ~/Library/Application Support/Chirp/source (https://github.com/OWNER/REPO.git,
#      public, no token or credential helper). Cloned when missing, else `git fetch origin main`; TARGET must be on main.
#      Then checkout --detach, reset --hard and clean -fdx: this clone belongs to the app and is always force-cleaned. No
#      other checkout is ever touched.
#   3. Build: make-cert.sh only when the "Chirp Local Dev" identity is missing, then bundle.sh with its SwiftPM scratch in
#      ~/Library/Caches/Chirp/mac-build (outside ~/Documents: no privacy prompts, and kept between updates).
#   4. Swap: copy the new app next to ~/Applications/Chirp.app, report `ready` (the app then quits itself), wait for
#      WAIT-PID to exit, stop only processes whose executable is ~/Applications/Chirp.app/Contents/MacOS/ChirpMac, keep the
#      old app as Chirp.app.prev, rename the new one into place and open it.
#   5. Server, with --server-port (the app passes it only for Chirp's own LaunchAgent install): the new app's bundled
#      install-server.sh against its bundled server, then `chirp-server --port N setup restart`, as Update Server does.
#      Otherwise --server-note says why it was left alone.
#
# On a failure before the swap the running app keeps running; after it, the previous app is put back and opened. Every
# step is logged to ~/Library/Logs/Chirp/update.log and reported in ~/Library/Application Support/Chirp/update-status.json,
# which the app reads (and shows once after it opens again).
#
# Test hooks (the app never sets them): CHIRP_UPDATE_REMOTE (a git URL instead of GitHub's), CHIRP_UPDATE_GIT (the
# git executable), CHIRP_UPDATE_OPEN (the command that opens an app instead of `open`),
# CHIRP_UPDATE_QUIT_TIMEOUT (seconds to wait for the app to quit, 120),
# CHIRP_UPDATE_LAUNCH_TIMEOUT (seconds to wait for the new app's process, 20; 0 skips the check).
set -uo pipefail

# Use Apple's Git and Swift toolchain so HTTPS clones (including SwiftPM's) trust the system keychain.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin${PATH:+:$PATH}"
GIT=${CHIRP_UPDATE_GIT:-/usr/bin/git}

REPO= TARGET= WAIT_PID= UV= SERVER_PORT= SERVER_NOTE=
while [ $# -gt 0 ]; do
    case $1 in
    --repo) REPO=${2-}; shift ;;
    --target) TARGET=${2-}; shift ;;
    --wait-pid) WAIT_PID=${2-}; shift ;;
    --uv) UV=${2-}; shift ;;
    --server-port) SERVER_PORT=${2-}; shift ;;
    --server-note) SERVER_NOTE=${2-}; shift ;;
    -h | --help) sed -n '2,/^set -u/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 64 ;;
    esac
    shift
done
case "/$REPO/" in */./* | */../*) REPO= ;; esac
if ! printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || ! printf '%s' "$TARGET" | grep -Eq '^[0-9a-f]{40}$'; then
    echo 'usage: install-update.sh --repo OWNER/REPO --target SHA (40 hex) [...]; see --help' >&2
    exit 64
fi
case $WAIT_PID in '' | *[!0-9]*) [ -z "$WAIT_PID" ] || { echo 'install-update.sh: --wait-pid takes a process ID' >&2; exit 64; } ;; esac
case $SERVER_PORT in '' | *[!0-9]*) [ -z "$SERVER_PORT" ] || { echo 'install-update.sh: --server-port takes a number' >&2; exit 64; } ;; esac

SUPPORT="$HOME/Library/Application Support/Chirp"
SRC="$SUPPORT/source"
STATUS="$SUPPORT/update-status.json"
LOCK="$SUPPORT/update.lock"
LOG="$HOME/Library/Logs/Chirp/update.log"
SCRATCH="$HOME/Library/Caches/Chirp/mac-build"
APPS="$HOME/Applications"
APP="$APPS/Chirp.app"
EXE="$APP/Contents/MacOS/ChirpMac"
NEW="$APPS/.Chirp.app.updating"
PREV="$APPS/Chirp.app.prev"
SERVER="$SUPPORT/server"
URL=${CHIRP_UPDATE_REMOTE:-https://github.com/$REPO.git}
OPEN=${CHIRP_UPDATE_OPEN:-open}
QUIT_TIMEOUT=${CHIRP_UPDATE_QUIT_TIMEOUT:-120}
LAUNCH_TIMEOUT=${CHIRP_UPDATE_LAUNCH_TIMEOUT:-20}
SHORT=${TARGET:0:7}
SERVER_RESULT=$SERVER_NOTE
# Public repository, no account: never a credential helper, a prompt, or the user's git configuration (an insteadOf
# rewrite to SSH, a signing hook).
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ADVICE=0

mkdir -p "$SUPPORT" "$(dirname "$LOG")" || exit 1

# One update at a time. A lock left by a helper that is gone is taken over.
if ! mkdir "$LOCK" 2>/dev/null; then
    other=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
        echo "Another update is running (pid $other)." >&2
        exit 75
    fi
    rm -rf "$LOCK"
    mkdir "$LOCK" || exit 1
fi
echo $$ >"$LOCK/pid"
trap 'rm -rf "$LOCK"; rm -rf "$NEW"' EXIT

exec >"$LOG" 2>&1
echo "Chirp Install Update $(date '+%Y-%m-%d %H:%M:%S'): $REPO at $TARGET (main)"

# A single-line JSON string: control characters dropped, newlines and tabs as spaces, \ and " escaped.
json_str() { printf '%s' "$1" | tr '\n\t' '  ' | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

write_status() { # phase [message]
    local tmp="$STATUS.tmp.$$"
    {
        printf '{"version":1,"phase":"%s","target":"%s","repository":"%s"' "$1" "$TARGET" "$REPO"
        [ -z "${2:-}" ] || printf ',"message":"%s"' "$(json_str "$2")"
        [ -z "$SERVER_RESULT" ] || printf ',"server":"%s"' "$(json_str "$SERVER_RESULT")"
        printf ',"log":"%s","helper":%d,"updated":%d}\n' "$(json_str "$LOG")" "$$" "$(date +%s)"
    } >"$tmp" && mv -f "$tmp" "$STATUS"
    echo "== $1${2:+: $2}"
}

# PIDs whose executable is exactly $1 (`ps` prints the full path a process was started from). Never a name match.
pids_of() { ps -axo pid=,comm= 2>/dev/null | EXE="$1" awk '{ pid = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if ($0 == ENVIRON["EXE"]) print pid }'; }

stop_installed() { # TERM the installed copy, then KILL what is left after 10 s
    local pids waited=0
    pids=$(pids_of "$EXE")
    [ -n "$pids" ] || return 0
    echo "Stopping the installed Chirp (pid $(echo $pids))"
    # shellcheck disable=SC2086
    kill $pids 2>/dev/null || true
    while [ -n "$(pids_of "$EXE")" ] && [ $waited -lt 20 ]; do sleep 0.5; waited=$((waited + 1)); done
    pids=$(pids_of "$EXE")
    # shellcheck disable=SC2086
    [ -z "$pids" ] || kill -9 $pids 2>/dev/null || true
}

QUIT=0 SWAPPED=0
relaunch() { [ -d "$APP" ] && "$OPEN" "$APP" || echo "Could not open $APP"; }

# The previous app goes back in place (when it was moved aside) and opens again once Chirp has quit for the update.
fail() { # message
    echo "FAILED: $1"
    if [ "$SWAPPED" = 1 ] && [ -d "$PREV" ]; then
        echo "Putting the previous Chirp back"
        stop_installed
        rm -rf "$APP" && mv "$PREV" "$APP" || echo "Could not restore $PREV; it is still there"
    fi
    [ "$QUIT" = 0 ] || relaunch
    write_status failed "$1"
    exit 1
}

# The last lines of the log, for a failure message.
tail_reason() { tail -n 40 "$LOG" | grep -v '^== ' | grep -v '^[[:space:]]*$' | tail -n 2 | tr '\n' ' ' | cut -c1-300; }

fail_with_log() { # step failure (download, checkout or build)
    if awk '
        /^== / { tls = 0 }
        tolower($0) ~ /ssl certificate (problem|.*verify result)|certificate (verify|verification) failed|unable to get local issuer certificate/ { tls = 1 }
        END { exit !tls }
    ' "$LOG"; then
        fail "$1. TLS certificate verification failed. Chirp uses macOS’s own Git, which trusts the system keychain. If a proxy or security tool intercepts HTTPS on this Mac, check that its CA is trusted in the System keychain."
    fi
    fail "$1: $(tail_reason)"
}

plist_value() { # key plist
    if command -v plutil >/dev/null 2>&1; then
        plutil -extract "$1" raw -o - "$2" 2>/dev/null
    else
        tr -d '\n' <"$2" | sed -n "s:.*<key>$1</key>[[:space:]]*<string>\([^<]*\)</string>.*:\1:p"
    fi
}

write_status starting

# 1. Prerequisites, before anything changes.
xcode-select -p >/dev/null 2>&1 ||
    fail "Apple’s Command Line Tools are missing. Run xcode-select --install in Terminal, then try again."
"$GIT" --version >/dev/null 2>&1 ||
    fail "git is missing. Run xcode-select --install in Terminal, then try again."
if [ -n "$UV" ]; then
    [ -x "$UV" ] || UV=
else
    for dir in "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin "$HOME/.cargo/bin"; do
        [ -x "$dir/uv" ] && { UV="$dir/uv"; break; }
    done
fi
[ -n "$UV" ] || fail "uv is missing. Install it (https://docs.astral.sh/uv/getting-started/installation/), then try again."
# Keep the system tools first in the PATH inherited by bundle.sh, install-server.sh and setup restart.
export PATH="$PATH:$(dirname "$UV")"

# 2. Download into the app's own clone.
write_status downloading
[ ! -L "$SRC" ] || fail "$SRC is a symbolic link; Chirp only updates its own folder. Remove it and try again."
reuse=0
if [ -d "$SRC/.git" ]; then
    top=$("$GIT" -C "$SRC" rev-parse --show-toplevel 2>/dev/null || true)
    here=$(cd "$SRC" && pwd -P)
    origin=$("$GIT" -C "$SRC" remote get-url origin 2>/dev/null || true)
    [ "$top" = "$here" ] && [ "$origin" = "$URL" ] && reuse=1
fi
if [ "$reuse" = 1 ]; then
    echo "Fetching main into $SRC"
else
    echo "Cloning $URL into $SRC"
    rm -rf "$SRC"
    "$GIT" clone --filter=blob:none --no-checkout --origin origin "$URL" "$SRC" ||
        fail_with_log "Couldn’t download $REPO from GitHub"
fi
"$GIT" -C "$SRC" fetch --filter=blob:none --prune origin "+refs/heads/main:refs/remotes/origin/main" ||
    fail_with_log "Couldn’t download $REPO from GitHub"
"$GIT" -C "$SRC" cat-file -e "$TARGET^{commit}" 2>/dev/null ||
    fail "$SHORT is not in $REPO any more. Check for updates again."
"$GIT" -C "$SRC" merge-base --is-ancestor "$TARGET" refs/remotes/origin/main ||
    fail "$SHORT is not on main of $REPO, so Chirp will not install it."
{ "$GIT" -C "$SRC" checkout --force --detach "$TARGET" &&
    "$GIT" -C "$SRC" reset --hard "$TARGET" && "$GIT" -C "$SRC" clean -fdxq; } ||
    fail_with_log "Couldn’t check out $SHORT"
echo "Source at $("$GIT" -C "$SRC" rev-parse HEAD)"

# 3. Build.
write_status building
if ! security find-identity -p codesigning 2>/dev/null | grep -q '"Chirp Local Dev"'; then
    "$SRC/mac/scripts/make-cert.sh" ||
        fail "Couldn’t create the “Chirp Local Dev” signing identity (macOS asks for your login password once)."
fi
mkdir -p "$SCRATCH"
CHIRP_MAC_SCRATCH="$SCRATCH" "$SRC/mac/scripts/bundle.sh" || fail_with_log "The build failed"
BUILT="$SRC/mac/build/Chirp.app"
[ -x "$BUILT/Contents/MacOS/ChirpMac" ] || fail "The build made no app at $BUILT."
built_commit=$(plist_value ChirpBuildCommit "$BUILT/Contents/Info.plist" || true)
[ "$built_commit" = "$TARGET" ] || fail "The new app says it is ${built_commit:-no commit}, not $SHORT."
mkdir -p "$APPS"
rm -rf "$NEW"
if command -v ditto >/dev/null 2>&1; then ditto "$BUILT" "$NEW"; else cp -pR "$BUILT" "$NEW"; fi ||
    fail "Couldn’t copy the new app into $APPS."

# 4. Swap, once the running app has quit.
write_status ready
if [ -n "$WAIT_PID" ]; then
    waited=0
    while kill -0 "$WAIT_PID" 2>/dev/null; do
        [ $waited -lt $((QUIT_TIMEOUT * 2)) ] || fail "Chirp did not quit, so the update was not installed."
        sleep 0.5
        waited=$((waited + 1))
    done
fi
QUIT=1
write_status installing
stop_installed
rm -rf "$PREV"
if [ -d "$APP" ]; then
    mv "$APP" "$PREV" || fail "Couldn’t move the current app aside."
fi
SWAPPED=1
mv "$NEW" "$APP" || fail "Couldn’t move the new app into place."
echo "Installed $APP ($TARGET); the previous app is $PREV"
"$OPEN" "$APP" || fail "Couldn’t open the new Chirp."
if [ "$LAUNCH_TIMEOUT" != 0 ]; then
    waited=0
    until [ -n "$(pids_of "$EXE")" ]; do
        [ $waited -lt $((LAUNCH_TIMEOUT * 2)) ] || fail "The new Chirp did not start, so the previous one is back."
        sleep 0.5
        waited=$((waited + 1))
    done
    sleep 2
    [ -n "$(pids_of "$EXE")" ] || fail "The new Chirp quit right after it started, so the previous one is back."
fi
SWAPPED=0

# 5. The server, only for Chirp's own install. A failure here keeps the new app: Update Server can try again.
if [ -n "$SERVER_PORT" ]; then
    write_status server
    BUNDLED="$APP/Contents/Resources/server"
    running=$(cat "$SERVER/src/chirp_server/BUILD_COMMIT" 2>/dev/null || true)
    bundled=$(cat "$BUNDLED/src/chirp_server/BUILD_COMMIT" 2>/dev/null || true)
    if [ -n "$bundled" ] && [ "$running" = "$bundled" ]; then
        SERVER_RESULT="The server already runs this build."
    elif ! /bin/bash "$APP/Contents/Resources/install-server.sh" "$BUNDLED"; then
        SERVER_RESULT="The app updated, but the server did not: $(tail_reason) Use Update Server to try again."
    elif "$SERVER/.venv/bin/chirp-server" --port "$SERVER_PORT" setup restart; then
        SERVER_RESULT="Server updated and restarted."
    else
        SERVER_RESULT="Server updated, but it did not restart. Use Restart server in Check for Updates."
    fi
fi
write_status done
echo "Done."
