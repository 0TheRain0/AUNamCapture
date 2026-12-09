#!/bin/bash
# Renders the app icon and builds Support/AppIcon.icns (all sizes 16-1024 @1x/@2x).
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
swiftc -O scripts/make_icon.swift -o "$TMP/make_icon"
"$TMP/make_icon" Support/AppIcon-1024.png
SET="$TMP/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s Support/AppIcon-1024.png --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Support/AppIcon-1024.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Support/AppIcon.icns
rm -rf "$TMP"
echo "Wrote Support/AppIcon.icns and Support/AppIcon-1024.png"
