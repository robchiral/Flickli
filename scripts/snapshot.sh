#!/bin/bash
# Runs Flickli with scripted steps on a copy of Tests/Fixtures/Library and saves
# PNGs to .build/snapshots. The window shows on screen while it runs.
# Steps are listed in Tests/Snapshot/main.swift; $LIB stands for the library copy.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/snapshots"
library="$PWD/.build/snapshot-library"
mkdir -p "$out"
rm -rf "$library"
cp -R Tests/Fixtures/Library "$library"
# Start unrated, whatever earlier runs left on the fixtures.
find "$library" -type f -exec xattr -d com.flickli.rating {} + 2>/dev/null || true

sources=()
for file in Sources/*.swift; do
    [ "$(basename "$file")" = main.swift ] || sources+=("$file")
done
xcrun swiftc -swift-version 6 -Onone -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$PWD/.build/module-cache" \
    "${sources[@]}" Tests/Snapshot/main.swift -o .build/flickli-snapshot

if [ $# -eq 0 ]; then
    set -- snap:empty.png 'open:$LIB' wait:1.2 grey snap:playing.png \
        key:4 wait:0.3 snap:rated.png key:1:opt wait:0.5 snap:moved.png \
        key:z:cmd wait:0.5 snap:undone.png status
fi
steps=()
for step in "$@"; do steps+=("${step//\$LIB/$library}"); done
cd "$out"
"$PWD/../flickli-snapshot" "${steps[@]}"
