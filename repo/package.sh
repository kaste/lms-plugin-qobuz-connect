#!/bin/sh
# Build from tracked plugin files, never from the working directory. The
# commit's date on the files and an uncompressed ZIP keep the SHA stable for
# the same commit. The date must change between releases: LMS compiles a
# cached settings page again only when its date does.
set -eu
tree=${2:-HEAD}
tree=$(git rev-parse --verify "$tree^{tree}")
date=$(git log -1 --format=%ct HEAD)
TZ=UTC git archive -0 --format=zip --mtime="@$date" \
  --output="${1:?usage: sh repo/package.sh OUTPUT.zip [TREE]}" "${tree}" -- \
  ':(top,glob)*.pm' ':(top,glob)HTML/**/*.html' install.xml strings.txt README.md
