#!/bin/bash
# Builds Smaccer.app into dist/
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="dist/Smaccer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Smaccer "$APP/Contents/MacOS/Smaccer"
cp Support/Info.plist "$APP/Contents/Info.plist"

# Prefer a real signing identity: its signature is stable across rebuilds, so
# the Accessibility permission survives updates. Ad-hoc ("-") is the fallback.
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')"
codesign --force --sign "${SIGN_ID:--}" "$APP"
echo "Signed as: ${SIGN_ID:-ad-hoc}"

echo "Built $APP"
