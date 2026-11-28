#!/bin/sh
# Copies build/Flickli.app to /Applications, putting the previous copy back if
# anything fails.
set -eu
cd "$(dirname "$0")/.."

source="$PWD/build/Flickli.app"
destination=/Applications/Flickli.app
requirement='=identifier "local.flickli"'
if [ ! -d "$source" ]; then
    printf '%s\n' "Build Flickli with ./scripts/build.sh first." >&2
    exit 1
fi
codesign --verify --strict --test-requirement "$requirement" "$source"

if [ -L "$destination" ] || { [ -e "$destination" ] &&
    [ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$destination/Contents/Info.plist" 2>/dev/null)" != local.flickli ]; }; then
    printf '%s\n' "Another app occupies $destination." >&2
    exit 1
fi

stage=$(mktemp -d /Applications/.flickli-install.XXXXXX)
replacing=false
committed=false
cleanup() {
    if [ "$replacing" = true ] && [ "$committed" = false ]; then
        if [ ! -e "$stage/Flickli.app" ] && [ -e "$destination" ]; then
            if ! mv "$destination" "$stage/failed.app"; then
                printf 'Install staging is at %s\n' "$stage" >&2
                return
            fi
        fi
        if [ -d "$stage/previous.app" ] && ! mv "$stage/previous.app" "$destination"; then
            printf 'The existing app is at %s\n' "$stage/previous.app" >&2
            return
        fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
ditto "$source" "$stage/Flickli.app"
codesign --verify --strict --test-requirement "$requirement" "$stage/Flickli.app"
replacing=true
if [ -e "$destination" ]; then
    mv "$destination" "$stage/previous.app"
fi
mv "$stage/Flickli.app" "$destination"
codesign --verify --strict --test-requirement "$requirement" "$destination"
committed=true
printf '%s\n' "$destination"
