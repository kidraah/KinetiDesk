#!/bin/bash
# Scripts/record-tour.sh [out-dir] — README GIF of the scripted --demo tour
# (briefing → workspaces → restore preview → live restore → report).
# Captures ONLY the demo window, frame by frame (screencapture -l), so nothing else on screen is recorded.
# Needs: ffmpeg, gifski, Screen Recording for the terminal.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-docs/media}; SECS=${SECS:-14}; FPS=${FPS:-10}
APP=${APP:-build/KinetiDesk.app}
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT" "$WORK/raw" "$WORK/framed"
[ -d "$APP" ] || make app
swiftc -O Scripts/frame-shot.swift -o "$WORK/frame-shot" 2>/dev/null

open -n "$APP" --args -AppleAccentColor 4 -AppleHighlightColor "0.698039 0.843137 1.000000 Blue" --demo --appearance dark --tour --pace 1.1
pid=""; for _ in $(seq 1 40); do pid=$(pgrep -n -f "$APP/Contents/MacOS/KinetiDesk .*--demo" || true); [ -n "$pid" ] && break; sleep 0.2; done
sleep 1.2
WID=$(KD_PID="$pid" Scripts/snap.sh "$WORK/probe.png" >/dev/null && KD_PID="$pid" swift -e 'import CoreGraphics
import Foundation
let pid = Int(ProcessInfo.processInfo.environment["KD_PID"]!)!
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
let w = l.filter { ($0[kCGWindowOwnerPID as String] as? Int) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
  .max { (($0[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) < (($1[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) }
print(w?[kCGWindowNumber as String] as? Int ?? 0)')

# Fixed-rate capture: each frame is stamped with its real time, then resampled to a constant FPS.
start=$(date +%s.%N 2>/dev/null || python3 -c 'import time;print(time.time())')
i=0
end=$(python3 -c "import time;print(time.time()+$SECS)")
while python3 -c "import time,sys;sys.exit(0 if time.time()<$end else 1)"; do
  screencapture -x -o -l "$WID" "$WORK/raw/$(printf %05d $i).png"; i=$((i+1))
  sleep $(python3 -c "print(max(0, 1/$FPS - 0.12))")
done
kill "$pid" 2>/dev/null || true
echo "captured $i frames"

for f in "$WORK"/raw/*.png; do "$WORK/frame-shot" "$f" "$WORK/framed/$(basename "$f")" 1600 >/dev/null; done
ffmpeg -loglevel error -y -framerate "$(python3 -c "print(round($i/$SECS,2))")" -i "$WORK/framed/%05d.png" \
  -vf "fps=$FPS,scale=1200:-1:flags=lanczos" -c:v libx264 -pix_fmt yuv420p -crf 18 "$OUT/restore-tour.mp4"
ffmpeg -loglevel error -y -i "$OUT/restore-tour.mp4" -vf "fps=$FPS,scale=1000:-1:flags=lanczos" "$WORK/g-%04d.png"
gifski --quiet --fps "$FPS" --quality 80 -o "$OUT/restore-tour.gif" "$WORK"/g-*.png
ls -lh "$OUT"/restore-tour.*
