#!/bin/sh
# Prints the identity of the server code in a git checkout: what the installed server reports as its commit (BUILD_COMMIT,
# and `commit` in health), so Update Server can tell two builds apart.
#
#   build-id.sh SOURCE_REPO        SOURCE_REPO is the checkout (or its server/ folder)
#
#   0123456789ab                   the 12-character HEAD, when server/ matches it
#   0123456789ab-dirty-1f2e3d4c    server/ has uncommitted edits; 8 hex of a hash over `git diff HEAD -- server/` and the
#                                  contents of the untracked, non-ignored files under server/
#
# Two different dirty trees therefore differ, and the same tree gives the same id each time (it is what bundle.sh puts in the
# app and install-server.sh in the installed copy). Nothing is printed, with exit status 1, outside a git checkout. Only
# server/ counts: an edit to the Mac app alone does not change the server's identity.
set -eu
repo=${1:-.}
top=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) || exit 1
sha=$(git -C "$top" rev-parse --short=12 HEAD 2>/dev/null) || exit 1
if [ -z "$(git -C "$top" status --porcelain --untracked-files=all -- server/ 2>/dev/null)" ]; then
    printf '%s\n' "$sha"
    exit 0
fi
hash=$(
    {
        git -C "$top" diff HEAD --binary -- server/
        git -C "$top" ls-files --others --exclude-standard -- server/ | LC_ALL=C sort | while IFS= read -r path; do
            printf 'untracked %s\n' "$path"
            cat "$top/$path"
        done
    } | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-8
)
printf '%s-dirty-%s\n' "$sha" "$hash"
