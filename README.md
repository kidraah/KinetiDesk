# KinetiDesk

**Free, open-source, local-first workspace restorer and project memory for macOS.** kDESK for short: [see it move](https://kidraah.com/kdesk/).

Close the lid on a Friday, open it on Monday, press one button: your editor reopens on the right
project, your terminals are back in the right folders, your tabs are back, every window lands where it
was — on whichever displays you have today — and the note you left yourself is waiting.

![KinetiDesk: where you left off](docs/media/resume.png)

<p align="center"><img src="docs/media/restore-tour.gif" alt="Restoring a workspace: preview, live progress, report" width="820"></p>

> Everything in these images comes from KinetiDesk's built-in `--demo` mode: a fictional developer,
> fictional projects, sandboxed data. Nothing from a real Mac.

A native Mac app: translucent sidebar, toolbar search, a Calendar-style day view, System Settings-style
preferences, a real menu-bar menu, your accent colour, and light and dark appearance.

| Light | Dark |
|---|---|
| ![Resume in light mode](docs/media/resume-light.png) | ![Workspaces in dark mode](docs/media/workspaces.png) |

## Two halves that unlock each other

| | **DeskState** — Workspace Profiles | **ContextSwitch** — Activity Memory |
|---|---|---|
| Question | "Put my Mac into my *Orbit API — Deep Work* setup" | "What was I doing Thursday at 6:42 PM?" |
| Stores | Curated blueprints: apps, project folders, terminal dirs, tabs, window layout across displays | Foreground app/window spans, inferred project sessions, snapshots with sticky notes |
| Needs | Accessibility *only* for window geometry | Nothing (Accessibility adds window titles) |

The signature moves: **Resume Previous Session** (pre-flight preview → reopen everything → arrange
windows → show your sticky note) and **Promote to Workspace Profile** (turn any past snapshot into a
reusable blueprint).

| | |
|---|---|
| ![Workspaces](docs/media/workspaces-light.png) | ![Restore preview](docs/media/restore-preview.png) |
| **Workspaces** — each one drawn as a miniature desk: your displays, wallpaper and windows where they sit. Hover a window for its title and size. | **Before anything moves** — see where every window will land on the displays you have now, and what each app will reopen. Untick anything. |
| ![Restore report](docs/media/restore-report.png) | ![Undocked restore](docs/media/restore-undocked.png) |
| **Restore report** — what happened to every app and window, never a silent failure. | **Display-aware** — saved on a Studio Display, restored on the laptop alone: windows are re-projected, and it tells you. |
| ![Activity timeline](docs/media/timeline.png) | ![Search](docs/media/search.png) |
| **Activity timeline** — a day view of project sessions and the apps behind them, with the evidence for each project. | **Full-text search** over window titles, folders, URLs and notes (SQLite FTS5). |
| ![Detected projects](docs/media/projects.png) | ![Privacy](docs/media/privacy-light.png) |
| **Projects** — the last seven days by project, and every project recognised from editor folders, terminal folders, Git roots and window titles. | **Privacy** — Private Mode, app and website exclusions, title redaction, retention, erase. |

<p align="center"><img src="docs/media/quick-hud.png" alt="⌘⇧K quick command" width="620"><br>
<b>⌘⇧K anywhere</b> — restore a workspace by name, resume, or type a note before you close the lid.</p>

## What it restores

| App family | Reopens | Arranges windows |
|---|---|---|
| VS Code, Cursor, Windsurf, VSCodium, Antigravity IDE, Zed | Workspace folders / `.code-workspace` files | ✓ |
| Terminal, iTerm2, Ghostty, Warp, kitty | Each tab's working directory (shell hook optional) | ✓ |
| Safari, Chrome, Arc, Brave, Edge *(opt-in)* | Tabs, per window; private/incognito windows skipped where reported | ✓ |
| Firefox | Launches (Firefox has no tab scripting API) | ✓ |
| Finder, Xcode | Folders, `.xcodeproj` / `.xcworkspace` | ✓ |
| Everything else | Launches the app, reopens documents it reports | ✓ |

Restores are **idempotent** — anything already open is left alone, so restoring twice never duplicates a
window, terminal or tab. Full-screen windows keep their own Space (no private Space APIs).

## Install

Requires macOS 14+ and Swift 6 — Command Line Tools are enough, no Xcode needed.

```sh
git clone https://github.com/kidraah/KinetiDesk.git
cd KinetiDesk
make install      # build, sign, and install /Applications/KinetiDesk.app
make run          # install + launch
make install-cli  # also link kdesk into ~/.local/bin
```

Then grant Accessibility once (the sidebar's **Allow window control…**, or System Settings › Privacy &
Security › Accessibility). That's only needed to move windows; tracking and reopening work without it.

**Why the grant survives rebuilds:** macOS ties privacy grants to an app's code signature. An ad-hoc
signature changes on every build, which silently revokes the grant. `make app` instead signs with a
local self-signed "KinetiDesk Dev" identity, created on first build in its own keychain
(`~/Library/Keychains/kinetidesk-dev.keychain-db`; your login keychain is untouched). `make install`
keeps one copy at a fixed path, so you grant once. Use `SIGN_IDENTITY=-` for ad-hoc, or your own
identity.

## CLI

`kdesk` talks to the running app over a 0600 UNIX socket
(`~/Library/Application Support/KinetiDesk/kdesk.sock`); Accessibility belongs to the app, not your
terminal. Read-only commands fall back to the database when the app isn't running.

```sh
kdesk profile list
kdesk profile capture "Orbit API — Deep Work"
kdesk profile restore "Orbit API — Deep Work"
kdesk context last
kdesk resume
kdesk note "Burst refill is off by one — write the failing test first"
kdesk pause 30 | kdesk unpause
kdesk search "ratelimit"
```

## One permission

KinetiDesk asks macOS for exactly one thing: Accessibility, to move windows back into place. It never
uses Automation to control Finder, and it never looks inside Desktop, Documents, Downloads, iCloud Drive
or external drives, so those prompts don't appear. Two optional switches in Privacy can make macOS ask
again, and only after you turn them on: remembering browser tabs (once per browser) and detecting
projects kept in Desktop, Documents or Downloads (once per folder).

## Privacy

Zero screenshots, zero keystrokes, zero clipboard, zero network calls. History lives in
`~/Library/Application Support/KinetiDesk/context.sqlite` (mode 0600, WAL, FTS5). Private Mode,
per-app and per-domain exclusions, regex title redaction, 7/30/90-day retention and *Wipe All History*
are one click away. Password managers and sign-in domains are excluded by default; browser tab
harvesting is opt-in.

## Development

```sh
make test         # swift-testing suite (use this, not plain `swift test`, under Command Line Tools)
make demo         # a sandboxed, fictional instance, safe to run next to your real copy
make media        # regenerate every README image and the GIF from the demo (needs ffmpeg + gifski)
```

`--demo` relocates all data to a temporary sandbox before the database opens, never starts tracking or
the socket, and simulates restores. Launch options drive it straight to a screen, which is how
`Scripts/capture-demo.sh` takes the screenshots: `--section workspaces`, `--preview "<profile>"`,
`--restore "<profile>"`, `--undocked`, `--search "<query>"`, `--hud`, `--menubar`, `--empty`, `--tour`,
`--appearance light|dark`, `--window WxH`.

```
KinetiModels    Sources/Models          value types + service protocols
KinetiAdapters  Sources/Adapters        editors, terminals, browsers, Finder/Xcode, generic AX
KinetiServices  Sources/Services        SQLite (WAL+FTS5), project inference, JSON export, UNIX-socket IPC
KinetiEngine    Sources/WindowEngine    400 ms-timeout AX engine, persistent display UUIDs, staged restorer
                Sources/ContextEngine   NSWorkspace + targeted AXObserver capture, privacy controller
KinetiDesk      Sources/UI, Sources/App SwiftUI dashboard, monitor map, timeline, ⌘⇧K HUD, menu bar, demo mode
kdesk           Sources/CLI             CLI
```

macOS boundaries are respected: no private CGS/SkyLight Space APIs, every AX message has a 400 ms
timeout and runs off the main thread, and `AXUIElementIsAttributeSettable` is checked before every move,
with a per-window outcome in the report. When a saved display is missing, windows are re-projected from
normalized coordinates onto what's connected.

License: [MIT](LICENSE).
