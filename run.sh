#!/bin/sh
# Builds PhotoSimilar.app if the sources changed and launches it.
set -eu
cd "$(dirname "$0")"
app=build/PhotoSimilar.app
bin=$app/Contents/MacOS/PhotoSimilar

if [ ! -x "$bin" ] || [ -n "$(find Sources Info.plist -newer "$bin")" ]; then
    pkill -x PhotoSimilar || true
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS"
    xcrun swiftc -O -swift-version 5 -target arm64-apple-macos14.0 Sources/*.swift -o "$bin"
    cp Info.plist "$app/Contents/Info.plist"
    codesign --force --sign - "$app"
fi

# Launched through `open` so that macOS attributes the Photos permission to the app, not the terminal.
open "$app"
echo "If macOS asks for Photos access, allow full access. Closing the window quits the app."
echo "Log: ~/Library/Logs/PhotoSimilar.log"
