#!/bin/zsh
# Builds Winsome.app into build/. With "install", also copies it to
# /Applications (or ~/Applications) and relaunches it.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME=Winsome
APP="build/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -o "$APP/Contents/MacOS/$APP_NAME" Sources/*.swift Sources/Snap/*.swift
# The per-window Dock tile helper is a separate tiny executable that Winsome
# copies into a generated bundle per app at runtime (see Sources/Tile).
swiftc -O -o "$APP/Contents/MacOS/WinsomeTile" Sources/Tile/main.swift
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -f Resources/Winsome.icns ]; then
  cp Resources/Winsome.icns "$APP/Contents/Resources/Winsome.icns"
fi
# Prefer a real signing identity: it stays stable across rebuilds, so macOS
# keeps trusting the app's Accessibility grant. Ad-hoc ("-") works too but
# requires re-toggling the permission after every rebuild.
SIGN_ID="${CODESIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')}"
if [ -n "$SIGN_ID" ]; then
  echo "Signing as: $SIGN_ID"
  codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/WinsomeTile" || codesign --force --sign - "$APP/Contents/MacOS/WinsomeTile"
  codesign --force --sign "$SIGN_ID" "$APP" || codesign --force --sign - "$APP"
else
  codesign --force --sign - "$APP/Contents/MacOS/WinsomeTile"
  codesign --force --sign - "$APP"
fi
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  DEST="/Applications"
  if [ ! -w "$DEST" ]; then
    DEST="$HOME/Applications"
    mkdir -p "$DEST"
  fi
  pkill -x "$APP_NAME" 2>/dev/null || true
  sleep 0.5
  rm -rf "$DEST/$APP_NAME.app"
  ditto "$APP" "$DEST/$APP_NAME.app"
  echo "Installed to $DEST/$APP_NAME.app"
  open "$DEST/$APP_NAME.app"
  echo "Note: after rebuilding, macOS may require re-toggling Winsome in"
  echo "System Settings > Privacy & Security > Accessibility."
fi
