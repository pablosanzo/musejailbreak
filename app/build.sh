#!/bin/bash
# Muse Jailbreak — build.sh
# Builds the native macOS app and generates Muse_Jailbreak.dmg
#
# Requirements: macOS 13+ and Xcode Command Line Tools
#   (if missing: xcode-select --install)
#
# Usage: ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Muse Jailbreak"
BIN_NAME="MuseJailbreak"
VERSION="0.1.0"

if ! command -v swift >/dev/null 2>&1; then
  echo "Cannot find 'swift'."
  echo "Installing Xcode Command Line Tools (a system dialog will open)…"
  xcode-select --install || true
  echo "When the installation finishes, run ./build.sh again"
  exit 1
fi

echo "==> swift build -c release"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/$BIN_NAME"
if [ ! -f "$BIN_PATH" ]; then
  echo "ERROR: binary not generated at $BIN_PATH"
  exit 1
fi

DIST="$(pwd)/.build-dist"
APP_BUNDLE="$DIST/$APP_NAME.app"
echo "==> assembling $APP_NAME.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$BIN_NAME"
cp Info.plist "$APP_BUNDLE/Contents/Info.plist"
cp AppIcon.icns "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp Sources/MuseJailbreak/Resources/MenuBarIcon.png "$APP_BUNDLE/Contents/Resources/MenuBarIcon.png"
cp Sources/MuseJailbreak/Resources/MenuBarIcon@2x.png "$APP_BUNDLE/Contents/Resources/MenuBarIcon@2x.png"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"
chmod +x "$APP_BUNDLE/Contents/MacOS/$BIN_NAME"

# Ad-hoc sign with STABLE identifier: without this, each build changes the
# cdhash and macOS silently invalidates the Accessibility permission (the
# switch stays "on" but AXIsProcessTrusted() returns false).
# With designated requirement by identifier, the permission survives rebuilds.
echo "designated => identifier \"com.musejailbreak.app\"" > "$DIST/designated.req"
codesign --force --deep -s - --identifier com.musejailbreak.app \
  -r "$DIST/designated.req" "$APP_BUNDLE" 2>/dev/null \
  && echo "==> ad-hoc signed (stable identifier)" \
  || echo "==> (ad-hoc codesign not available; continuing unsigned)"

echo "==> creating DMG"
DMG="$DIST/Muse_Jailbreak.dmg"
rm -f "$DMG"
STAGE="$(mktemp -d)"
cp -R "$APP_BUNDLE" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo ""
echo "==> OK: $DMG"
echo ""
echo "Installation: open the DMG, drag $APP_NAME to Applications and run it."
echo "First launch (unsigned developer app):"
echo "  right-click on $APP_NAME > Open > Open."
