#!/bin/sh
# Prints owner/repo for a GitHub remote URL (what `git remote get-url origin` says), or nothing for any other host or an
# unparsable one. Used by bundle.sh for Info.plist's ChirpRepository. Any credentials in the URL are dropped, never printed.
#
#   github-repo.sh https://github.com/araa47/chirp.git     -> araa47/chirp
#   github-repo.sh git@github.com:araa47/chirp.git         -> araa47/chirp
#   github-repo.sh ssh://git@github.com:22/araa47/chirp    -> araa47/chirp
set -eu
url=${1:-}
scheme=0
case $url in *://*) scheme=1 ;; esac
rest=$(printf '%s' "$url" | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#^[^@/]*@##')
case $rest in github.com[/:]*) ;; *) exit 0 ;; esac
path=${rest#github.com}
if [ "$scheme" = 1 ]; then
    path=$(printf '%s' "$path" | sed -E 's#^:[0-9]+##')
fi
path=${path#[/:]}
path=${path%/}
path=${path%.git}
case $path in */*/* | */ | /* | "" | */) exit 0 ;; esac
printf '%s' "$path" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || exit 0
printf '%s\n' "$path"
