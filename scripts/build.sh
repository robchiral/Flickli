#!/bin/sh
# Builds an optimized, signed build/Flickli.app. Set CODESIGN_IDENTITY to sign
# with a certificate; the default is an ad hoc signature.
set -eu
cd "$(dirname "$0")/.."

mkdir -p build .build
stage=$(mktemp -d "$PWD/.build/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
app="$stage/Flickli.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
sdk=$(xcrun --sdk macosx --show-sdk-path)
cache="$PWD/.build/module-cache"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
xcrun swiftc -swift-version 6 -O -whole-module-optimization \
    -sdk "$sdk" -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$cache" \
    Sources/*.swift -o "$app/Contents/MacOS/Flickli"
codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" \
    --entitlements Flickli.entitlements "$app"
codesign --verify --strict "$app"
rm -rf build/Flickli.app
mv "$app" build/Flickli.app
printf '%s\n' "$PWD/build/Flickli.app"
