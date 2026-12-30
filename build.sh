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
# Developer ID is the one other Macs trust; "Apple Development" only works locally.
IDENTITIES=$(security find-identity -p codesigning -v)
IDENTITY=$(awk -F'"' '/Developer ID Application/ {print $2; exit}' <<<"$IDENTITIES")
if [[ -z "$IDENTITY" && "${1:-}" != "package" ]]; then
    IDENTITY=$(awk -F'"' '/Apple Development/ {print $2; exit}' <<<"$IDENTITIES")
fi
SIGN=(--force --options runtime --entitlements Resources/MeetingScribe.entitlements --sign "${IDENTITY:--}")
if [[ "$IDENTITY" == Developer\ ID* ]]; then SIGN+=(--timestamp); fi
codesign "${SIGN[@]}" "$APP"
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"

# ./build.sh package  → also create build/MeetingScribe.zip for distribution.
# With a Developer ID, the app is notarized first. Save the login once with:
#   xcrun notarytool store-credentials "MeetingScribe"
if [[ "${1:-}" == "package" ]]; then
    ZIP=build/MeetingScribe.zip
    rm -f "$ZIP"
    if [[ -n "$IDENTITY" ]]; then
        UPLOAD=build/notarize.zip
        rm -f "$UPLOAD"
        ditto -c -k --keepParent "$APP" "$UPLOAD"
        xcrun notarytool submit "$UPLOAD" --keychain-profile "${NOTARY_PROFILE:-MeetingScribe}" --wait
        rm -f "$UPLOAD"
        # Fails, and stops the script, if Apple rejected the app.
        xcrun stapler staple "$APP"
        spctl --assess --type execute --verbose "$APP"
    else
        echo "No Developer ID certificate: the zip is NOT notarized, so macOS will block it on other Macs."
    fi
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "Packaged $ZIP"
fi

# ./build.sh install  → also replace the copy in /Applications
if [[ "${1:-}" == "install" ]]; then
    osascript -e 'quit app "MeetingScribe"' 2>/dev/null || true
    sleep 1
    rm -rf /Applications/MeetingScribe.app
    ditto "$APP" /Applications/MeetingScribe.app
    echo "Installed to /Applications/MeetingScribe.app"
fi
