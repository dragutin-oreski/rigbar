#!/bin/zsh
# Builds RigBar and wraps it in a minimal menu-bar-only .app, signed ad-hoc (enough to run it on the Mac that built it).
#
#   scripts/bundle.sh [debug|release]
#
# INSTALL_TO=~/Applications (or /Applications) also copies the app there.
# SIGN_IDENTITY="Developer ID Application: …" (or any identity from `security find-identity -p codesigning`)
# signs with that identity instead of ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP_ID="dev.rigbar.RigBar"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

swift build -c "$CONFIG" --product RigBar
swift build -c "$CONFIG" --product rig-snapshot

BIN=".build/$CONFIG"
APP="build/RigBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/RigBar" "$APP/Contents/MacOS/RigBar"
cp Sources/RigBar/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
sign() { codesign --force --sign "$SIGN_IDENTITY" --identifier "$APP_ID" --timestamp=none "$1"; }
sign "$APP"
codesign --verify --strict "$APP" && echo "signature verified ($([ "$SIGN_IDENTITY" = "-" ] && echo ad-hoc || echo "$SIGN_IDENTITY"))"

if [ -n "${INSTALL_TO:-}" ]; then
  mkdir -p "$INSTALL_TO"
  rm -rf "$INSTALL_TO/RigBar.app"
  cp -R "$APP" "$INSTALL_TO/RigBar.app"
  sign "$INSTALL_TO/RigBar.app"
  echo "installed to $INSTALL_TO/RigBar.app"
fi
echo "app: $APP   cli: $BIN/rig-snapshot"
