#!/bin/bash
# Scripts/make-media.sh — regenerate every README image from the fictional --demo build:
# raw window captures → framed PNGs (docs/media/*.png) + the restore tour GIF/MP4.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
swiftc -O Scripts/frame-shot.swift -o "$WORK/frame-shot" 2>/dev/null
Scripts/capture-demo.sh docs/media/raw
for name in resume workspaces restore-preview restore-undocked restore-running restore-report timeline projects privacy profile-editor search resume-light workspaces-light privacy-light; do
  "$WORK/frame-shot" "docs/media/raw/$name.png" "docs/media/$name.png" 2200 >/dev/null && echo "framed $name"
done
cp docs/media/raw/quick-hud.png docs/media/quick-hud.png
Scripts/record-tour.sh docs/media
