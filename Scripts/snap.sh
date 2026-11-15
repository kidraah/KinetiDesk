#!/bin/bash
# Scripts/snap.sh <out.png> — capture ONE KinetiDesk window (never the full screen).
#   KD_PID=<pid>     only windows of that process (use it to target a --demo instance)
#   KD_PICK=panel    the front-most floating panel (⌘⇧K HUD) instead of the largest normal window
# Needs Screen Recording for the terminal app running it.
set -euo pipefail
OUT=${1:?usage: snap.sh out.png}
WID=$(KD_PID="${KD_PID:-0}" KD_PICK="${KD_PICK:-main}" swift -e 'import CoreGraphics
import Foundation
let env = ProcessInfo.processInfo.environment
let pid = Int(env["KD_PID"] ?? "0") ?? 0, panel = env["KD_PICK"] == "panel"
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
let mine = l.filter { w in
  (w[kCGWindowOwnerName as String] as? String) == "KinetiDesk"
    && (pid == 0 || (w[kCGWindowOwnerPID as String] as? Int) == pid)
    && (panel ? ((w[kCGWindowLayer as String] as? Int) ?? 0) > 0 && ((w[kCGWindowLayer as String] as? Int) ?? 0) < 25
              : (w[kCGWindowLayer as String] as? Int) == 0) }
func area(_ w: [String: Any]) -> Double { let r = w[kCGWindowBounds as String] as? [String: Double] ?? [:]; return (r["Width"] ?? 0) * (r["Height"] ?? 0) }
let best = mine.max { area($0) < area($1) }
print(best?[kCGWindowNumber as String] as? Int ?? 0)')
[ "$WID" != 0 ] || { echo "no matching KinetiDesk window" >&2; exit 1; }
screencapture -x -o -l "$WID" "$OUT"
echo "$OUT"
