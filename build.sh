#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=build/SleepWatcher.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
cp -R Resources "$app/Contents/"
swiftc -O -warnings-as-errors -target arm64-apple-macosx13.0 Sources/*.swift -o "$app/Contents/MacOS/SleepWatcher"
codesign --force -s - "$app"
echo "빌드 완료: $app"
