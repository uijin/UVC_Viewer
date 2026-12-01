#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'This app must be built on macOS.' >&2
  exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo 'Install Apple Command Line Tools first: xcode-select --install' >&2
  exit 1
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
APP="$PWD/UVC_Viewer.app"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
# Use the prebuilt icon resources unless the artwork or catalog has changed.
if [[ ! -f Assets.car || ! -f AppIcon.icns || "${1:-}" == "--rebuild-icon" ]] ||
   { [[ make-icon.swift -nt Assets.car || AppIcon.appiconset/Contents.json -nt Assets.car ]] &&
     xcrun --find actool >/dev/null 2>&1; }; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  SET="$TMP/Icons.xcassets/AppIcon.appiconset"
  mkdir -p "$SET" "$TMP/resources"
  cp AppIcon.appiconset/Contents.json "$SET/"
  xcrun --sdk macosx swiftc -O -sdk "$SDK" make-icon.swift -o "$TMP/make-icon"
  "$TMP/make-icon" "$TMP/icon_1024.png" >/dev/null
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  xcrun actool "$TMP/Icons.xcassets" --compile "$TMP/resources" \
    --app-icon AppIcon --platform macosx --target-device mac --minimum-deployment-target 14.0 \
    --output-partial-info-plist "$TMP/icon.plist"
  cp "$TMP/resources/AppIcon.icns" "$TMP/resources/Assets.car" .
fi
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns Assets.car "$APP/Contents/Resources/"
xcrun --sdk macosx swiftc -swift-version 5 -O \
  -sdk "$SDK" -target "$ARCH-apple-macosx14.0" \
  -framework AppKit -framework AVFoundation -framework CoreImage -framework CoreMedia \
  -framework CoreVideo -framework IOKit -framework QuartzCore \
  Sources/*.swift -o "$APP/Contents/MacOS/UVC_Viewer"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify "$APP"
touch "$APP"
echo "Built: $APP"
if [[ "${1:-}" == "--run" ]]; then open "$APP"; fi
