#!/bin/bash
# Scripts/capture-demo.sh [out-dir] — README screenshots from the fictional --demo build.
# Each shot launches a separate demo instance (sandboxed data, no capture, no socket), snaps only its
# window, then quits only that instance — a running real KinetiDesk is never touched.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-docs/media/raw}
APP=${APP:-build/KinetiDesk.app}
mkdir -p "$OUT"
[ -d "$APP" ] || make app

shot() {   # name, wait-seconds, [snap-mode], demo args...
  local name=$1 wait=$2 pick=$3; shift 3
  for attempt in 1 2 3; do
    open -n "$APP" --args -AppleAccentColor 4 -AppleHighlightColor "0.698039 0.843137 1.000000 Blue" --demo --appearance "${APPEARANCE:-dark}" "$@"
    local pid=""
    for _ in $(seq 1 40); do pid=$(pgrep -n -f "$APP/Contents/MacOS/KinetiDesk .*--demo" || true); [ -n "$pid" ] && break; sleep 0.2; done
    sleep "$wait"
    if KD_PID="$pid" KD_PICK="$pick" Scripts/snap.sh "$OUT/$name.png" >/dev/null 2>&1; then
      kill "$pid" 2>/dev/null || true; while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
      echo "captured $name"; return
    fi
    kill "$pid" 2>/dev/null || true; sleep 1
  done
  echo "FAILED $name" >&2
}

menu_shot() {   # name — the menu-bar extra's menu (a real NSMenu, captured as its own window)
  local name=$1
  open -n "$APP" --args -AppleAccentColor 4 -AppleHighlightColor "0.698039 0.843137 1.000000 Blue" --demo --appearance "${APPEARANCE:-dark}" --menubar
  local pid=""
  for _ in $(seq 1 40); do pid=$(pgrep -n -f "$APP/Contents/MacOS/KinetiDesk .*--demo" || true); [ -n "$pid" ] && break; sleep 0.2; done
  sleep 3.5
  local wid
  wid=$(KD_PID="$pid" swift -e 'import CoreGraphics
import Foundation
let pid = Int(ProcessInfo.processInfo.environment["KD_PID"] ?? "0") ?? 0
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
let m = l.filter { ($0[kCGWindowOwnerPID as String] as? Int) == pid && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= 100 }
print(m.first?[kCGWindowNumber as String] as? Int ?? 0)')
  if [ "$wid" != 0 ] && screencapture -x -o -l "$wid" "$OUT/$name.png"; then echo "captured $name"; else echo "FAILED $name" >&2; fi
  kill "$pid" 2>/dev/null || true; while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
}

P="Orbit API — Deep Work"
for A in dark light; do
  S=""; [ "$A" = light ] && S="-light"
  export APPEARANCE=$A
  shot resume$S            3   main
  shot workspaces$S        3   main --section workspaces
  shot restore-preview$S   3.5 main --preview "$P"
  shot restore-undocked$S  3.5 main --undocked --preview "$P"
  shot restore-running$S   4.4 main --restore "$P" --pace 2.5 --restore-delay 0.4
  shot restore-report$S    6   main --restore "$P" --pace 0.25
  shot timeline$S          3   main --section timeline
  shot projects$S          3   main --section projects
  shot privacy$S           3   main --section privacy
  shot privacy-permissions$S 3.5 main --section privacy --scroll-to permissions
  shot profile-editor$S    3.5 main --edit "$P"
  shot search$S            3.5 main --search "ratelimit"
  shot quick-hud$S         3   panel --hud
  menu_shot menu-bar$S
done
# Empty states and reflow at the smallest and a large window size.
APPEARANCE=light shot empty-resume      3 main --empty
APPEARANCE=light shot empty-workspaces  3 main --empty --section workspaces
APPEARANCE=dark  shot empty-timeline    3 main --empty --section timeline
APPEARANCE=dark  shot small-resume      3 main --window 1100x720
APPEARANCE=dark  shot small-timeline    3 main --window 1100x720 --section timeline
APPEARANCE=light shot large-workspaces  3 main --window 1700x1000 --section workspaces
