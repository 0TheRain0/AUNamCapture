#!/bin/bash
# Builds a Release and packages it for GitHub Releases:
#   dist/AUNamCapture-<version>-macOS-arm64.zip   (AU NAM Capture.app + nam-train folder)
#   dist/AUNamCapture-<version>-macOS-arm64.zip.sha256
#   dist/AUNamCapture-<version>-macOS-arm64.dmg   (with DMG=1)
# Needs Support/input.wav (NAM's v3 capture signal) so the app can bundle it.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f Support/input.wav ] || { echo "Support/input.wav is missing (NAM's v3 capture signal)." >&2; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Support/Info.plist)
NAME="AUNamCapture-$VERSION-macOS-arm64"

scripts/build_app.sh Release

rm -rf dist && mkdir -p "dist/$NAME"
ditto "build/AU NAM Capture.app" "dist/$NAME/AU NAM Capture.app"
ditto build/bin "dist/$NAME/nam-train"
cp README.md LICENSE THIRD_PARTY_NOTICES.md CHANGELOG.md "dist/$NAME/"
(cd dist && ditto -c -k --sequesterRsrc --keepParent "$NAME" "$NAME.zip")
(cd dist && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")

if [ "${DMG:-0}" = 1 ]; then
  STAGE=$(mktemp -d)
  ditto "build/AU NAM Capture.app" "$STAGE/AU NAM Capture.app"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "AU NAM Capture $VERSION" -srcfolder "$STAGE" -ov -format UDZO "dist/$NAME.dmg" >/dev/null
  rm -rf "$STAGE"
  (cd dist && shasum -a 256 "$NAME.dmg" > "$NAME.dmg.sha256")
fi
rm -rf "dist/$NAME"
ls -lh dist
