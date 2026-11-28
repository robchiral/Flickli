#!/bin/sh
# Builds and runs the queue tests. ./scripts/snapshot.sh covers the window itself.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$PWD/.build/module-cache" \
    Sources/PlaybackQueue.swift Tests/Queue/main.swift -o .build/queue-tests
.build/queue-tests
