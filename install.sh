#!/bin/bash
# Builds Smaccer, installs it to /Applications (falls back to ~/Applications),
# and launches it. Safe to re-run after code changes.
set -euo pipefail
cd "$(dirname "$0")"

./build.sh

pkill -x Smaccer >/dev/null 2>&1 || true
sleep 0.3

DEST="/Applications"
if ! { rm -rf "$DEST/Smaccer.app" && cp -R dist/Smaccer.app "$DEST/"; } 2>/dev/null; then
    DEST="$HOME/Applications"
    mkdir -p "$DEST"
    rm -rf "$DEST/Smaccer.app"
    cp -R dist/Smaccer.app "$DEST/"
fi

open "$DEST/Smaccer.app"
echo "Smaccer installed to $DEST and launched."
echo "If prompted, grant Accessibility access (System Settings > Privacy & Security > Accessibility)."
