#!/bin/bash
# Attach screenshots to a pull request WITHOUT committing them to the repository.
#
#   scripts/pr-evidence.sh [--pr N] [--title TEXT] [--max-width PX | --full] [--dry-run] FILE...
#
# Screenshots are evidence for a PR, not repo content (see AGENTS.md). `gh` cannot do the web UI's drag-and-drop upload
# (that endpoint needs a browser session), and `gh gist create` refuses binary files, so this script pushes the images to
# a new SECRET gist with git (which does accept binaries) and prints Markdown that embeds them from the gist's raw URLs.
# GitHub proxies those through camo, so they render inline in a PR description or comment.
#
#   --pr N       post the Markdown as a comment on PR N (otherwise it is only printed, to paste into the PR description
#                with `gh pr edit N --body-file ...` or a comment)
#   --title T    heading above the images (default: "Screenshots")
#   --max-width  downscale wider images to this many pixels first (default 900; uses macOS `sips`; 0 or --full = keep)
#   --dry-run    prepare the files and print the Markdown shape, upload nothing
#
# Notes:
# * The repository is PUBLIC, so are PR comments, and a secret gist is unlisted, not private: anyone with the URL can open
#   it. Attach only synthetic fixtures. Never attach a token, pairing link, host name, personal path or real transcript.
# * Deleting the gist deletes the images from the PR, so leave it. `gh gist list` shows them (description starts with
#   "chirp PR evidence"); the operator can prune old ones.
# * Needs `gh` logged in with the `gist` scope (`gh auth refresh -s gist`).
set -euo pipefail

PR= TITLE=Screenshots MAXW=900 DRY=0
FILES=()
while [ $# -gt 0 ]; do
    case $1 in
    --pr) PR=$2; shift ;;
    --title) TITLE=$2; shift ;;
    --max-width) MAXW=$2; shift ;;
    --full) MAXW=0 ;;
    --dry-run) DRY=1 ;;
    -h | --help) sed -n '2,/^set -e/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    *) FILES+=("$1") ;;
    esac
    shift
done
[ ${#FILES[@]} -gt 0 ] || { echo "usage: scripts/pr-evidence.sh [--pr N] FILE... (see --help)" >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/chirp-pr-evidence.XXXXXX")
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
mkdir "$WORK/files"

# Copy with a unique, URL-safe name; downscale oversized images so the PR stays light.
names=()
i=0
for f in "${FILES[@]}"; do
    [ -f "$f" ] || { echo "error: not a file: $f" >&2; exit 2; }
    case "$f" in
    *.png | *.jpg | *.jpeg | *.gif | *.webp) ;;
    *) echo "error: only png/jpg/gif/webp images: $f" >&2; exit 2 ;;
    esac
    i=$((i + 1))
    base=$(basename "$f" | sed 's/[^A-Za-z0-9._-]/-/g')
    name=$(printf '%02d-%s' "$i" "$base")
    cp "$f" "$WORK/files/$name"
    if [ "$MAXW" != 0 ] && command -v sips >/dev/null 2>&1; then
        width=$(sips -g pixelWidth "$WORK/files/$name" 2>/dev/null | awk '/pixelWidth/ {print $2}')
        if [ -n "${width:-}" ] && [ "$width" -gt "$MAXW" ]; then
            sips --resampleWidth "$MAXW" "$WORK/files/$name" >/dev/null 2>&1 || true
        fi
    fi
    names+=("$name")
done
total=$(du -sk "$WORK/files" | awk '{print $1}')
if [ "$total" -gt 25000 ]; then
    echo "error: ${total} KB of images is too much for a PR; pass fewer files or lower --max-width" >&2
    exit 2
fi

if [ "$DRY" = 1 ]; then
    echo "dry run: would upload ${#names[@]} image(s), ${total} KB:"
    printf '  %s\n' "${names[@]}"
    exit 0
fi

# Create the gist with a text file (gh cannot upload binaries), then push the images with git.
{
    echo "Screenshot evidence for a pull request. Synthetic fixtures only."
    echo
    printf -- '- %s\n' "${names[@]}"
} >"$WORK/README.md"
DESC="chirp PR evidence${PR:+ (PR #$PR)}: $TITLE"
GIST_URL=$(gh gist create "$WORK/README.md" --desc "$DESC" | tail -1)
GIST_ID=${GIST_URL##*/}
OWNER=$(gh api user --jq .login)
git clone -q "https://gist.github.com/$GIST_ID.git" "$WORK/gist"
cp "$WORK/files/"* "$WORK/gist/"
(
    cd "$WORK/gist"
    git add -A
    git -c user.name=pr-evidence -c user.email=pr-evidence@users.noreply.github.com commit -qm "Add screenshots"
    git -c credential.helper= -c credential.helper='!gh auth git-credential' push -q origin HEAD
)

MD="### $TITLE"$'\n\n'
for name in "${names[@]}"; do
    raw="https://gist.githubusercontent.com/$OWNER/$GIST_ID/raw/$name"
    MD+="![${name%.*}]($raw)"$'\n'
done
MD+=$'\n'"<sub>Evidence only, hosted in [a gist]($GIST_URL); not part of the repository.</sub>"$'\n'

if [ -n "$PR" ]; then
    printf '%s' "$MD" >"$WORK/comment.md"
    gh pr comment "$PR" --body-file "$WORK/comment.md"
fi
echo "gist: $GIST_URL" >&2
printf '%s' "$MD"
