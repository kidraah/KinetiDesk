#!/bin/bash
# Scripts/ui-build.sh — build a separate demo-only app for UI work (build-ui/KinetiDesk.app) using its own
# SwiftPM scratch dir, so it never collides with `make app` / the installed copy. Ad-hoc signed: fine for --demo.
set -euo pipefail
cd "$(dirname "$0")/.."
LOG=$(swift build -c release --scratch-path .build-ui --product KinetiDesk 2>&1) || { echo "$LOG" | grep -E "error|warning:" | tail -60; echo "BUILD FAILED"; exit 1; }
echo "$LOG" | grep -E "error|warning:|complete" | grep -vE "^\[" | tail -40 || true
BIN=$(swift build -c release --scratch-path .build-ui --show-bin-path)
APP=build-ui/KinetiDesk.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"; cp "$BIN/KinetiDesk" "$APP/Contents/MacOS/KinetiDesk"
codesign --force --sign - "$APP" 2>/dev/null
echo "Built $APP"
