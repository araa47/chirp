#!/bin/sh
# Captures the real Notes window (Home, search, microphone banner, first visit, History) in light and dark around
# synthetic models, for review and PR evidence. Nothing of the user's is read or written, and a running Chirp is never
# touched: the debug binary runs inside a throwaway bundle with its own identifier and defaults domain.
#   scripts/notes-home-demo.sh [output-dir] [--light|--dark]
# Output defaults to <repo>/build/screenshots/mac-home (gitignored). Screenshots are PR evidence, not repo content.
# The window appears on screen for a few seconds per appearance. CHIRP_MAC_SCRATCH builds outside the checkout.
set -eu
cd "$(dirname "$0")/.."
OUT=${1:-"$(cd .. && pwd)/build/screenshots/mac-home"}
[ $# -eq 0 ] || shift
SCRATCH=${CHIRP_MAC_SCRATCH:-.build}
swift build --scratch-path "$SCRATCH"
BIN=$(swift build --scratch-path "$SCRATCH" --show-bin-path)/ChirpMac
WORK=$(mktemp -d "${TMPDIR:-/tmp}/chirp-home-demo-app.XXXXXX")
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
APP="$WORK/Chirp Notes Demo.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT"
cp "$BIN" "$APP/Contents/MacOS/ChirpMac"
ACTOOL=$(xcrun --find actool)
"$ACTOOL" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 14.0 \
    --accent-color AccentColor --output-partial-info-plist "$WORK/assets.plist" "$PWD/Assets.xcassets" >/dev/null
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.chirp.mac.notes-home-demo</string>
<key>CFBundleName</key><string>Chirp</string>
<key>CFBundleExecutable</key><string>ChirpMac</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSAccentColorName</key><string>AccentColor</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
"$APP/Contents/MacOS/ChirpMac" --notes-home-demo "$OUT" "$@"
echo "$OUT"
