#!/bin/sh
# Builds PhotoSimilar.app if the sources changed, launches it and opens the web page.
set -eu
cd "$(dirname "$0")"
app=build/PhotoSimilar.app
bin=$app/Contents/MacOS/PhotoSimilar
url=http://127.0.0.1:8765
# Outside the project: launchd may not open files in protected folders such as ~/Documents.
log=$HOME/Library/Logs/PhotoSimilar.log

if [ ! -x "$bin" ] || [ -n "$(find Sources web Info.plist -newer "$bin")" ]; then
    pkill -x PhotoSimilar || true
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" Sources/*.swift -o "$bin"
    cp Info.plist "$app/Contents/Info.plist"
    cp web/index.html "$app/Contents/Resources/index.html"
    codesign --force --sign - "$app"
fi

# Launched through `open` so that macOS attributes the Photos permission to the app, not the terminal.
open --stdout "$log" --stderr "$log" "$app"

echo "Waiting for the app. If macOS asks for Photos access, allow full access."
tries=0
until curl -sf "$url/api/status" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 120 ]; then
        echo "Not up yet. See $log, then open $url"
        exit 1
    fi
    sleep 1
done
open "$url"
echo "Running at $url  (stop it with: pkill -x PhotoSimilar)"
