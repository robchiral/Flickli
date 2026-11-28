#!/bin/sh
# Builds and runs the queue and video deduplication tests. ./scripts/snapshot.sh covers the window itself.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
target="$(uname -m)-apple-macosx15.0"
cache="$PWD/.build/module-cache"
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -target "$target" -module-cache-path "$cache" \
    Sources/PlaybackQueue.swift Tests/Queue/main.swift -o .build/queue-tests
.build/queue-tests
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -target "$target" -module-cache-path "$cache" \
    Sources/FolderReader.swift Sources/MediaFiles.swift Sources/VideoDeduplicator.swift \
    Tests/Dedup/main.swift -o .build/dedup-tests
.build/dedup-tests
