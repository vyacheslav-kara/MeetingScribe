#!/bin/bash
# Builds MeetingScribe.app into ./build and signs it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=build/MeetingScribe.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/MeetingScribe" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Prefer a real signing identity so macOS remembers privacy permissions across rebuilds.
IDENTITY=$(security find-identity -p codesigning -v | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')
# A personal "Apple Development" cert isn't trusted on other Macs, so release zips are signed ad-hoc.
if [[ "${1:-}" == "package" && "$IDENTITY" == Apple\ Development* ]]; then IDENTITY=""; fi
codesign --force --deep --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"

# ./build.sh package  → also create build/MeetingScribe.zip for distribution
if [[ "${1:-}" == "package" ]]; then
    rm -f build/MeetingScribe.zip
    ditto -c -k --keepParent "$APP" build/MeetingScribe.zip
    echo "Packaged build/MeetingScribe.zip"
fi

# ./build.sh install  → also replace the copy in /Applications
if [[ "${1:-}" == "install" ]]; then
    osascript -e 'quit app "MeetingScribe"' 2>/dev/null || true
    sleep 1
    rm -rf /Applications/MeetingScribe.app
    ditto "$APP" /Applications/MeetingScribe.app
    echo "Installed to /Applications/MeetingScribe.app"
fi
