#!/bin/bash
# Builds AU NAM Capture.app and nam-train with xcodebuild (needed for MLX's Metal shaders).
# Usage: scripts/build_app.sh [Debug|Release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Release}"
DERIVED=".build/xcode"
xcodebuild -scheme NAMCapture -configuration "$CONFIG" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" -skipMacroValidation -skipPackagePluginValidation build | xcbeautify 2>/dev/null || \
xcodebuild -scheme NAMCapture -configuration "$CONFIG" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" -skipMacroValidation -skipPackagePluginValidation build
xcodebuild -scheme nam-train -configuration "$CONFIG" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED" -skipMacroValidation -skipPackagePluginValidation build -quiet

PRODUCTS="$DERIVED/Build/Products/$CONFIG"
APP="build/AU NAM Capture.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/NAMCapture" "$APP/Contents/MacOS/NAMCapture"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# SwiftPM resource bundles (NAMKit's loudness stimulus, MLX's Metal library)
for b in "$PRODUCTS"/*.bundle; do
  [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"
done
# MLX also looks for mlx.metallib next to the executable.
METALLIB=$(find "$PRODUCTS" -name "default.metallib" -path "*Cmlx*" | head -1 || true)
[ -n "$METALLIB" ] && cp "$METALLIB" "$APP/Contents/MacOS/mlx.metallib"
# NAM's capture signal, if present locally (not committed).
[ -f Support/input.wav ] && cp Support/input.wav "$APP/Contents/Resources/input.wav"
codesign --force --deep --sign - "$APP"

mkdir -p build/bin
cp "$PRODUCTS/nam-train" build/bin/nam-train
for b in "$PRODUCTS"/*.bundle; do [ -e "$b" ] && cp -R "$b" build/bin/; done
[ -n "$METALLIB" ] && cp "$METALLIB" build/bin/mlx.metallib
echo "Built: $APP and build/bin/nam-train"
