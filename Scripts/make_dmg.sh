#!/bin/bash
# Build the app (if needed) and package it into a drag-to-install DMG.
set -euo pipefail
cd "$(dirname "$0")/.."

# Product name shown to users (bundle, DMG, read-me). Keep in step with APP_NAME in Scripts/build_app.sh.
APP_NAME="Gigaferry"
REPO_URL="https://github.com/brendanc321/${APP_NAME}"

APP="build/${APP_NAME}.app"
[ -d "$APP" ] || ./Scripts/build_app.sh release
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="build/${APP_NAME}-${VERSION}-arm64.dmg"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/${APP_NAME}.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/First launch – read me.txt" <<TXT
${APP_NAME} is free and open source, but it is not notarized by Apple
(that needs a paid Apple Developer account). macOS will block it the
first time you open it. To allow it:

  1. Drag ${APP_NAME} into Applications and open it once.
     When macOS says it can't verify the app, click "Done".
  2. Open System Settings → Privacy & Security, scroll down to
     "${APP_NAME} was blocked…", click "Open Anyway" and confirm.

Or, in Terminal:
  xattr -dr com.apple.quarantine /Applications/${APP_NAME}.app

Source code and help: ${REPO_URL}
TXT

rm -f "$DMG"
hdiutil create -volname "${APP_NAME} ${VERSION}" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null
shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo "==> $DMG"
