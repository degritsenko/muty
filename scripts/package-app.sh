#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../dist"
app=muty.app
plist="$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
version="$(plutil -extract MutyReleaseVersion raw "$plist")"
build="$(plutil -extract CFBundleVersion raw "$plist")"
[[ "$version $build" == "$(cat ../VERSION)" ]] || { echo "App and VERSION differ." >&2; exit 1; }
archive="muty-$version-$build.zip"
ditto -c -k --keepParent "$app" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
