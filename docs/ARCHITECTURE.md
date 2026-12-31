# SidePulse (Swift) — architecture

A lightweight Swift replacement for the Python `sidepulse` project
(`../sidepulse`). It is a CLI plus a small native macOS menu-bar app for
SidePulse Pro (8 LEDs, SD slot) and SidePulse Dot (2 LEDs, USB-C). Both devices
mount as FAT volumes and are driven by writing a small DSL to `LEDS.LED`
(see `../sidepulse/LEDS_FORMAT.md`).

## Scope

In scope:
- Agent status monitoring through hooks, for **Claude Code**, **Codex**, **OpenCode**, **Antigravity** and **Pi**.
  - Hook install and uninstall, including Codex trust hashes, the OpenCode
    plugin and the Pi extension (neither has hook settings).
  - Removal of Python-era hooks.
  - `doctor`.
- The full status state machine from the Python collector:
  - sticky permission prompts, settling, staleness and priority aggregation;
  - `latest.json`.
- LED output:
  - device discovery;
  - Dot vs Pro LED count;
  - built-in animations and the Cyan/Ember/Neon/Purple/Signal profiles;
  - Dark Hours, a schedule during which Agent devices stay dark;
  - per-device Agent/Manual mode and brightness;
  - keepalive reads of `STATUS.TXT`, past the macOS cache (8-LED/SD devices only);
  - each device's model and firmware version from `STATUS.TXT`;
  - hot-plug.
- A read-only SidePulse Pro: LED programs, firmware and the saved storage mode go through reads of `setup.html`
  (READ2ME v1, `ReadChannel`), so macOS never writes to the card. `sidepulse storage` and a setting, on by
  default, make the Pro's own firmware offer its card read-only.
- Firmware, in `sidepulse firmware version|upgrade` and the app: lists versions, and installs a verified
  package from the Python repo's `firmware/` folder by copying its `FIRMWARE.BIN` to the volume, or through
  `setup.html` to a Pro mounted read-only. A Dot
  whose hardware revision cannot be verified never gets an image.
- SidePulse Pro Eject Prevention, in the app only: a DiskArbitration eject-approval callback vetoes ejects of
  cards in the built-in SD reader and retries their mount every 5 s (`SDEjectGuard`, ported from Python's
  `sd_eject_guard.c`). The hook CLI never links DiskArbitration.
- LEDs off while the Mac sleeps: `SystemSleepWatcher` (IOKit system-power and lid notifications) plays the chosen off animation (Fade Off, Lid Closed Sweep, Slow Off or Immediate Off) on Agent Status devices before a sleep with the lid closed, or any sleep with the opt-in setting, and lights them again once the Mac is in use. Python did this by polling `ioreg` for the lid every second.
- Keep-awake while agents work: a `ProcessInfo` activity (`.idleSystemSleepDisabled`, which holds PreventUserIdleSystemSleep) with the Never / When Agents Work / Always policy, plus a low-battery safeguard.
- Menu-bar app:
  - status icon;
  - recent sessions, with Acknowledge Done;
  - Devices menus and a one-row Keep Awake policy switch;
  - a small SwiftUI Settings window (per-state animations, profiles, timeouts, Dark Hours, firmware upgrades, hooks, the sleep animation and LEDs off on any sleep, eject prevention, the read-only Pro, launch at login, logs folder, command-line tool, Stream Deck plugin, updates).
- The `~/.local/bin/sidepulse` link, which the app keeps pointed at its own CLI, and a check that the user's shell finds it.
- A Stream Deck plugin with one key action, bundled in the app and installed from Settings.
- Updates of release builds with Sparkle 2, from a feed published with each GitHub release.
- CLI: `write`, `status` (with `--watch`), `leds`, `run`, `storage` (Pro only), `install`, `uninstall`, `doctor`, `setup`, `app`, `settings`, `hook-log`, `version`, `help`.

Out of scope (dropped on purpose):
- iPhone link/push
- remote relay
- the headless service and Linux support
- battery LED mode
- closed-lid helper and the Lid Open animations
- status history and charts
- audit export
- the virtual notch device
- WASM previews
- custom animation editor and profile import/export
- transcript fallback monitoring
- reading state from message text: the Python question heuristic, notification
  phrases and `<!-- sidepulse:… -->` markers (state comes only from hook events)
- terminal resume/focus
- a `sidepulse update` command (release apps update themselves with Sparkle)
- Cursor, Grok, Junie, T3 Code and Herdr
- the OSC 7501 program-status protocol and the background daemon built around it
- hiding a Dot's drive (`sidepulse storage off`) and driving its LEDs with USB control requests, not ported yet.
  The one USB request in use only asks a Dot for its hardware revision (`DotUSB`)

## Upstream sync

The Python project was last compared at commit
`4fb9f1de2909903ab9526342af7d683c31d114b4` (2026-12-27); everything up to there is ported, listed as out of
scope above, or noted here. To continue, review `git log 4fb9f1d..origin/main` in
`../sidepulse`, then update this section.

| Upstream range | Date | Ported |
|---|---|---|
| `48a04b8..6d55225` | 2026-10-04 | firmware commands, `STATUS.TXT` keepalive |
| `6d55225..7e2eff9` | 2026-12-25 | Claude and Codex question, compaction and failure rules; Codex plan reviews, internal sessions and approvals; OpenCode answers, renames and exit flush; Antigravity; Neon; Dark Hours; Acknowledge Done; Dot revisions, `--all` and in-app firmware upgrades; eject guard recovery |
| `7e2eff9..4fb9f1d` | 2026-12-29 | unused sessions leave no row when they end |

Deliberate differences in `6d55225..7e2eff9`:
- One idle timeout and one retention setting stay separate; upstream merged them (`1df7c05`).
- Claude's browser tool does not turn to Ask after 10 seconds (`0d0d867`).
- Codex transcripts are read in the hook, which logs only the outcome, instead of in the daemon.
- Two open Codex prompts leave Ask together, not with the newest one.
- A Pro is driven through `setup.html` whenever its firmware can (1.1), not only when `LEDS.LED` cannot be opened,
  because a card that lost power during sleep fails every write (upstream issue 118). The app also saves the
  read-only mode on the Pro by itself, and `sidepulse storage` changes every connected Pro and the app's setting
  instead of taking `--device`.
- Antigravity subagents report under their root conversation, a cancelled turn is Idle, and the current
  upper-case termination reasons are understood.

Deliberate differences in `7e2eff9..4fb9f1d`:
- Any unused session loses its row when it ends, not only a resumed one (`8bc6b82`).
- Codex memory jobs without a transcript are hidden, which upstream has not merged yet (upstream issue 112, pull
  request 101).
- Codex cloud threads read from the ChatGPT desktop app's log are not ported (`a82b9a9`, `d2d043a`): the log is
  undocumented and misses some states.
- Claude Code cloud sessions need the relay (`e3aec33`, `fecd624`), and the launcher app, DMG and `PATH` setup
  (`5c5cfe1`, `45e5d5d`, `3789a2a`) are covered by this app and its Settings.

## Processes

```
agent (claude/codex) ──hook──▶ sidepulse hook-log --provider P ; true
                                  │ 1. append trimmed JSON line to logs/P.jsonl
                                  │ 2. send {"provider","line"} to events.sock (0.2 s timeout)
                                  ▼
SidePulse.app (menu bar)  = SidePulseRuntime + AppKit UI
   EventSocketServer ─▶ StatusEngine ─▶ latest.json (debounced)
                              │
                              ├─▶ LedSyncService ─▶ /Volumes/<device>/LEDS.LED, or reads of a Pro's setup.html (+ STATUS.TXT reads)
                              ├─▶ KeepAwake (ProcessInfo activity)
                              └─▶ UI (icon, menu, settings)

sidepulse status     ─▶ asks the app over the socket ({"command":"status"}),
                        or falls back to scanning logs/*.jsonl when the app isn't running
sidepulse leds/run   ─▶ runs SidePulseRuntime headless in the foreground
sidepulse-streamdeck ─▶ started by Stream Deck; asks the app for status over the socket
```

Antigravity requires a JSON reply on stdout from every hook, so `hook-log` prints
one for that provider only (`AntigravityHook.reply`), even when the payload could
not be read. It must stay `{"decision":"allow"}` for `PreToolUse`: "auto_approve"
would skip Antigravity's permission prompts, and versions before 1.5.30 deny the
tool on a reply without a decision.

OpenCode has no hook settings. Its SidePulse plugin (`plugins/sidepulse.js` in
OpenCode's config directory) reads OpenCode's event stream inside OpenCode's
background service and runs the same `hook-log --provider opencode` command for
each event, one CLI at a time so records keep their order. A CLI still running
after 2 s is killed with its process group before the next one starts; past 200
waiting records, tool records are dropped first. On exit it kills the CLI still
running and sends that record and the waiting ones synchronously. The plugin subscribes again,
with a growing pause, when the event stream ends or fails.

Pi has no hook settings either. Its SidePulse extension (`extensions/sidepulse.js`
in Pi's agent directory) runs inside each Pi process and shares the plugin's queue
code (`AgentPluginInstaller.queueFunctions`). Pi awaits event handlers, so they only
queue. Subagents are found through `SIDEPULSE_PI_SESSION`, which a session sets in
its own environment for the processes and sessions it starts. Pi is not in the Python
project (which only sees it through Herdr), so there is no upstream behavior to match.

The app is the only thing that owns monitor state and LED writes. The runtime
binds the socket before it writes anything. It holds an `flock` on
`events.sock.lock` for as long as it serves, and only while holding it probes,
replaces a stale socket file and binds, so two instances starting together
cannot both win. It refuses to start if another process holds the lock or
already listens on the socket. Clients only connect to a socket file owned by
the current user, and then check with `getpeereid` that the process serving it
is too.

`EventSocketServer` reads each connection on a concurrent queue but hands the
messages to the runtime in accept order, waiting about 0.25 s behind an
unfinished earlier connection. A message that still arrives late is ignored by
`StatusEngine` if it was logged up to 5 s before its row's last update, so a
hook's `PreToolUse` is not applied after its `PostToolUse`. The socket commands
are `ping`, `status`, `open-settings` and `reload-settings`. `ping` answers
`{"ok","pid","version","kind"}`: `kind` is `headless` when the runtime has no
`onOpenSettings` handler (`sidepulse run`/`leds`), else `app`, and the CLI reads
a missing `kind` as `app`. `reload-settings` takes an optional `device` id (the
CLI sends it; without one, every device counts) and waits up to 2 s for an LED
write to that device that already passed its settings check; if it is still
running, the reply is `{"ok":false,"error":"LED write in progress"}`.

## Runtime threading

`SidePulseRuntime` (`Runtime/Runtime.swift`) keeps its engine state on a private
serial state queue. Callers rely on these rules:
- UI reads (`snapshot()`, `settings`, `deviceInfos()`, `keepAwakeActive`) come
  from lock-protected caches and never wait for the state queue, device I/O or
  a settings write.
- The menu gets project names from `DisplayNames.cachedProjectName`, which
  never touches the filesystem. The engine resolves each row's cwd on the state
  queue when it applies an event or restores a row, and the menu falls back to
  the row's label on a miss.
- `updateSettings`, `setDeviceDisplay`, `setDeviceBrightness`, `removeDevice`
  and `refresh` return at once. `settings` shows the change immediately; the
  save and its effects run on the state queue, then `onUpdate` fires.
- `ingest`, `reloadSettings`, `start` and `stop` run synchronously on the state
  queue, so a `status` reply includes an event once `ingest` returns.
- `onUpdate` and `onOpenSettings` are called on the main queue. `onUpdate` is
  coalesced: changes made while a delivery is pending ride along, and it gets
  the snapshot current at delivery time.
- LED writes run on `LedSyncService`'s serial I/O queue and `latest.json` writes
  on their own queue. Device discovery runs on a device queue, so a hung mount
  never stalls events; `start()` does not wait for the first discovery, so the
  first LED write lands a few milliseconds after it returns.
- `LedSyncService` keeps the device list and errors behind a lock. `requestSync`
  is coalesced but never drops the latest mode (the Python version could).
  The only controller reset, for a hot-plugged volume, is applied on the I/O
  queue right before the next sync.
  Normal syncs wait while a preview plays.
- Codex approvals are polled only while a matched prompt is open
  (`StatusEngine.codexApprovals`): `CodexApprovalLog` reads Codex's SQLite log on
  its own queue, and the decision is applied on the state queue, where a newer
  event wins. The row takes the decision's own time, so events logged since then
  do not count as late.
- `acknowledge` returns at once; the engine checks on the state queue that the row
  has not changed since the menu showed it.
- `LedSyncService.hold` keeps syncs, previews and keepalive reads off a device
  while it takes firmware. It waits (bounded, 5 s) for a write under way, and
  `releaseHold` ends it after a delay, and then the device's firmware version is
  read again for up to a minute, because the volume can stay mounted.
- `LedSyncService` picks the transport for each write: `LedTransport.channel` for a Pro on firmware 1.1 or newer
  with an intact `setup.html`, else the file. A `STATUS.TXT` that exists but cannot be read is an error, not a
  reason to write the file, and a failed channel never falls back to it. `ReadChannel.open` holds a `flock` on
  `setup.html`, because two senders at once garble each other. A program counts as current while the device still
  reports its transfer ID, which a restart clears, and `LEDS.LED` has not been touched from the Mac.
- With `managesStorage` (the runtime, not one-shot commands), a sync first makes each Pro's saved storage mode
  match `proReadOnly`, once per mount, firmware version and setting. It comes before the LED write because the
  device remembers only its latest transfer.
- `stop()` ends a playing preview and waits (bounded, 2 s) for queued LED
  writes, then closes `LedSyncService`'s current generation, and waits (1 s)
  for keepalive reads. LED work captures its generation when queued and
  re-checks it before writing and after `open()`, so a write still queued or
  stuck in `open()` is dropped and no LED write lands after `stop()` returns.
  `start()` opens a new generation. The LEDs keep their last program.
- `pollDevices` starts a firmware read of `STATUS.TXT` for each newly mounted
  card (dev:ino of the volume root) on a concurrent queue, at most one per card
  at a time, and retries a failed one after 60 s. `deviceInfos` reports the
  result, and `checkDeviceStatus` reports a new one so an open menu refreshes.
- `SystemSleepWatcher` delivers sleep, wake and lid events on its own queue.
  macOS waits for the `.willSleep` handler before it sleeps, so the handler
  never waits for the state queue: it reads the applied settings from the cache
  and waits (bounded, 2 s) only for the `off` writes. While the LEDs are off for
  sleep, every other LED write is skipped, including one that was stuck in
  `open()`, and a late `off` from an earlier sleep is skipped once they are back
  on. They come back on only after a wake event, once the Mac is in use
  (`SleepState.inUse`). The device poll re-checks every 2 s, because a dark
  wake that turns into a full wake sends no event. `start()` and `stop()` start
  and stop the watcher on the state queue, so a `start()` racing a `stop()`
  keeps it running, and `start()` also ends an earlier sleep.

## Paths

All paths hang off `SidePulsePaths`. SidePulse's own paths are never taken from
XDG variables, so the hook, the CLI and the app launched by the LaunchAgent
always agree. `SIDEPULSE_HOME` overrides the root; tests use it. A relative
`SIDEPULSE_HOME` resolves against `HOME`, because hooks run in each project's
working directory. Agent config locations follow the agent's own overrides:
`CLAUDE_CONFIG_DIR` for Claude Code, `CODEX_HOME` for Codex, and
`OPENCODE_CONFIG_DIR`, then `XDG_CONFIG_HOME/opencode`, then
`~/.config/opencode` for OpenCode (plugin: `plugins/sidepulse.js`), and
`PI_CODING_AGENT_DIR` for Pi (extension: `extensions/sidepulse.js`). Antigravity
always uses `~/.gemini/config/hooks.json`. An app
started by launchd does not see a variable exported only in a shell, so it then
uses the default location.

Files under the root (`~/Library/Application Support/SidePulse/`):
- `settings.json`
- `latest.json`
- `logs/claude.jsonl`, `logs/codex.jsonl`, `logs/opencode.jsonl`, `logs/antigravity.jsonl` and `logs/pi.jsonl` (rotated at
  8 MB to `.1`). The hook's append never blocks: it refuses anything but a
  regular file, skips a rotation when another process holds the log's `flock`,
  and starts on a new line when an interrupted write left the last one
  unfinished.
- `events.sock` and its instance lock `events.sock.lock`. When the root is too
  long for the 104-byte socket path limit, the socket moves to
  `/tmp/sidepulse-<uid>/events-<hash>.sock`, where the hash is the 64-bit
  FNV-1a of the root path, so each root keeps its own runtime. The server
  creates that directory with `mkdir` and refuses it unless it is a real
  directory (not a symlink) owned by the user with mode 0700 or stricter.
- `app.log` (rotated at 2 MB), plus the LaunchAgent's `app.out.log` and
  `app.err.log`

Stable CLI path: `~/.local/bin/sidepulse` (`SidePulsePaths.defaultCLILink`). It
is a symlink to `SidePulse.app/Contents/Helpers/sidepulse`, created by
`scripts/install.sh` and by the app. The CLI lives in `Helpers/` because APFS is usually
case-insensitive, so `MacOS/sidepulse` would collide with the app binary
`MacOS/SidePulse`.

`CLILink` (`System/CLILink.swift`) maintains the link from the app. At launch
(`installAtLaunch`) it links the running bundle's `Helpers/sidepulse` when the
link is missing, dangling or points into another `.app`'s `Helpers/sidepulse`,
so the command and the hooks that call the link follow the running app.
Anything else there (the Python CLI, a plain file) is replaced only by the
Settings **Install** button, which moves a non-symlink to `sidepulse.previous`.
The new link is created under a temporary name and renamed over the old one,
because hooks may run it at any moment. A SwiftPM build or a translocated app
never links. `ShellPATH` reads the login shell's `PATH` (`$SHELL -i -l -c`,
output through a temporary file, 5 s timeout, off the main thread and only when
Settings opens) and looks `sidepulse` up in it. `ShellProfile` appends the
`~/.local/bin` `PATH` line to `~/.zprofile` (or bash's first existing profile)
with `FileUtil.atomicWrite` and a backup.

`HookCLIPath` (`Presentation/HookCLIPath.swift`) is the one resolver for the
hook CLI (install, setup, doctor and the app). Order: `$SIDEPULSE_CLI_PATH` as
is, the stable link when it is a SidePulse CLI, the `Helpers/sidepulse` of the
bundle the running binary lives in, then the running CLI itself. It accepts
only a `sidepulse` inside `<X>.app/Contents/Helpers/` or the running CLI, never
the menu-bar binary or the Python CLI. A running binary under an
`/AppTranslocation/` path (an app opened in place from a download) gets no
bundled or running-CLI fallback, and `unresolvedMessage()` then asks the user
to move the app to Applications. Doctor checks the CLI the installed
hooks call with the same rule (an explicit `$SIDEPULSE_CLI_PATH` only has to
exist).

LaunchAgent: `~/Library/LaunchAgents/io.sidepulse.swift.plist`. It runs the app
binary with `RunAtLoad`, `KeepAlive={SuccessfulExit:false}` and
`EnvironmentVariables` `PATH` (the installing process's `PATH` plus
`~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`). Only `app install`,
`setup` and the Launch at Login toggle write it (the toggle throws
`AppTranslocated` rather than write a translocated path); `app start` and
`settings` open the app without it when it is missing, and every start path pings first.

Bundle: `Resources/Info.plist` is the template for
`SidePulse.app/Contents/Info.plist` (`LSUIElement`, bundle id
`io.sidepulse.swift`). Its `NSRemovableVolumesUsageDescription`, "SidePulse
writes LED programs to your SidePulse device.", is the reason macOS shows when
it asks for removable-volume access on the first device write. `build-app.sh`
signs ad hoc unless `SIDEPULSE_CODESIGN_IDENTITY` is set (`install.sh --sign`);
an ad-hoc grant does not survive a rebuild. `release.sh` uses
`build-app.sh --distribution` (arm64 binaries only, hardened runtime, secure
timestamp) with a Developer ID identity. It then notarizes and staples the app
and zips it to `dist/SidePulse-VERSION.zip`.

The app icon is drawn in `Resources/AppIcon.svg`. `scripts/make-icon.sh` renders it to
`Resources/AppIcon.icns`, which is committed so builds need no SVG renderer, and
`build-app.sh` copies it to `Contents/Resources`. After changing the SVG, run the
script and commit both files.

`build-app.sh` also copies `Sparkle.framework` from the SwiftPM build into
`Contents/Frameworks` (the app links it through the
`@executable_path/../Frameworks` rpath in `Package.swift`). It deletes the
framework's XPC services, which only sandboxed apps use, and its headers. A
`--distribution` build thins Sparkle's three binaries to arm64. Sparkle's
`Autoupdate` and `Updater.app` are signed one by one, then the framework and
then the app, without `--deep`, as Sparkle's docs require.

## Stream Deck plugin

`sidepulse-streamdeck` is a helper in `SidePulse.app/Contents/Helpers`, a
one-line wrapper around `StreamDeckPluginMain.main` in the `SidePulseStreamDeck`
library. It uses Foundation, Core Graphics, Core Text and ImageIO, no AppKit. It
is not part of the CLI, because every hook loads that.

- **Bundle.** `Resources/StreamDeck/` holds the manifest and the key's settings
  page (`ui/status.html`, plain HTML and JS). `build-app.sh` copies them to
  `Contents/Resources/StreamDeck`, sets the manifest's `Version` to the app
  version plus `.0`, and draws the manifest's PNGs with `--write-assets`, using
  the live keys' renderer. The default key image is the logo, not a state,
  because Stream Deck shows it until the plugin draws.
- **Registration.** `StreamDeckPlugin` (`SidePulseCore/System`) writes
  `Plugins/io.sidepulse.swift.streamdeck.sdPlugin` in Stream Deck's Application
  Support folder: a real folder with a copy of `manifest.json` and symlinks
  `bin/sidepulse-streamdeck`, `imgs` and `ui` into the bundle. The folder itself
  is not a symlink, so deleting the plugin in Stream Deck can never delete files
  inside the signed app. A new folder is built under a temporary name and
  swapped in with `renamex_np`. The folder counts as ours only when it is real
  and its `bin/sidepulse-streamdeck` links into an app's `Contents/Helpers`;
  anything else is `.foreign`, which only the **Install** button replaces.
- **Launch check.** `updateAtLaunch` compares the manifest's bytes and the link
  targets with the running bundle and rewrites the folder when they differ. It
  never installs a missing plugin and never restarts Stream Deck. A SwiftPM
  build or a translocated app never writes it.
- **Reload.** `ExecutableWatcher` checks the binary behind the link every 5 s.
  When two checks in a row see the same new file, or the same file in a new
  place, the plugin exits, and Stream Deck starts it again about 2 s later from
  the new app (seen with Stream Deck 8.0). Stream Deck reads the manifest when it starts, so a manifest change waits
  for that.
- **Restart.** After Install and Uninstall, `StreamDeckApp` quits Stream Deck,
  waits up to 15 s and reopens it with `--runinbk`, the argument its own login
  item uses to start without a window. Stream Deck finds new plugins only when it
  starts, and its `streamdeck://plugins/restart` link works only in developer mode.
- **Protocol.** Stream Deck starts the binary with `-port -pluginUUID
  -registerEvent -info`. `StreamDeckSocket` (`URLSessionWebSocketTask` to
  `ws://127.0.0.1:PORT`, no proxy) registers, delivers events on the main queue
  and exits the process when Stream Deck closes the socket. `StatusPlugin`
  handles `willAppear`, `willDisappear`, `didReceiveSettings`, `keyDown` and
  `systemDidWakeUp`, and sends `setImage` (a PNG data URL, target 0),
  `showAlert` and `logMessage`. The action UUID, `StatusPlugin.actionUUID`, may
  never change, because users' keys refer to it.
- **Status.** While a key is visible, `StatusPlugin` asks the runtime for
  `status` once a second on a background queue (one request at a time) and
  shows Off when nothing answers within 3 s, longer than a `reload-settings` can
  hold the runtime. It forgets the snapshot once no key is visible and discards a
  reply still on its way, so a key shown again never flashes an old state.
  `StreamDeckTilePresentation` (`SidePulseCore/Presentation`) turns the snapshot
  into a tile. A single-provider key rebuilds that provider's aggregate with
  `SnapshotBuilder` from its rows in `statuses` and `staleStatuses` (and the idle
  timeout from `settings.json`), because the snapshot demotes one provider's
  finished rows while another is active.
- **Images.** `TileRenderer` draws on a 144-point canvas (Stream Deck's @2x
  key). Working and Ask animate at two frames a second, so a few keys stay under
  Elgato's guideline of 10 updates a second. Rendered images are cached per tile
  and frame, and a key is sent an image only when it differs from the last one it
  got; `willAppear` forgets that, because Stream Deck shows the manifest image
  again after a page switch.
- **Key press.** `SidePulseOpener` sends `open-settings`; if nothing answers
  and no runtime runs, it starts the app with the `sidepulse app start` next to
  its own binary (so the LaunchAgent is used when it is installed) and retries
  for 5 s. It runs on its own queue, so polling goes on, and a press while one is
  pending is ignored.

## Updates

Only a `--distribution` build keeps `SUFeedURL` in its `Info.plist`.
`build-app.sh` deletes it from every other build, and
`AppUpdater.startIfConfigured()` creates no updater without it. So a build from
source (which might be for Intel) never replaces itself with a release, and its
menu and Settings show no update controls.

- **Feed.** `SUFeedURL` is `https://github.com/khromov/sidepulse-swift/releases/latest/download/appcast.xml`.
  GitHub redirects it to the `appcast.xml` asset of the release marked latest.
  `scripts/appcast.sh` writes a feed with one item for the new zip (`generate_appcast`,
  no deltas) whose Markdown release notes are embedded. The zip's
  `LSMinimumSystemVersion` and slices give it `sparkle:minimumSystemVersion` and
  `sparkle:hardwareRequirements` `arm64`.
- **Trust.** `SUPublicEDKey` in `Resources/Info.plist` is the public half of the
  EdDSA key in the release machine's login keychain. `appcast.sh` refuses to
  sign when the zip's key and the keychain's key differ. Sparkle also checks the
  new app's code signature.
- **Behavior.** `SUEnableAutomaticChecks` skips Sparkle's permission prompt.
  Checks run every 24 hours, and downloading automatically is off by default.
  Sparkle's own defaults (`io.sidepulse.swift` domain) hold those preferences,
  and the Settings toggles set them through `SPUUpdater`.
- **Gentle reminders.** A menu-bar app's scheduled alert would open behind other
  windows. So `AppUpdater` lets Sparkle show a scheduled update only when Sparkle
  offers immediate focus (right after launch). Otherwise it keeps
  `pendingVersion`, and the menu shows **Update Available: X.Y.Z...** until the
  update session ends. That item, **Check for Updates...** and **Check Now** all
  call `checkForUpdates`, which also brings back a pending alert.
- **Install.** Sparkle terminates the app normally (exit 0, so the LaunchAgent's
  `KeepAlive` does not restart it), replaces the bundle at the same path and
  relaunches it through LaunchServices. The relaunched copy runs outside
  launchd until the next login, like an app opened by hand. The
  `~/.local/bin/sidepulse` link, hook commands and LaunchAgent path point into
  the bundle, so they stay valid. The removable-volume grant is tied to the
  Developer ID designated requirement, so it survives too.

## Module map (`Sources/`)

| Area | Files | Notes |
|---|---|---|
| Support | `SidePulseCore/Support/{Paths,JSON,FileUtil}.swift` | order-preserving `JSONValue`, `TimeFormat`, atomic writes, backups, `DiagnosticsLog` |
| Status | `SidePulseCore/Status/*` | models, `EventParser`, `ModeClassifier`, `DisplayNames`, `StatusEngine`, `SnapshotBuilder`, `LatestStore`, `LogScanner`, `CodexSessionIndex`, `CodexApprovalLog` |
| LED | `SidePulseCore/LED/*` | `LedText`, `DeviceDiscovery`, `LedWriter`, `KeepaliveReader`, `AnimationLibrary`, `AnimationProfiles`, `LedProgram`, `AgentLedController`; `Firmware.swift`: `DeviceStatusFile` (uncached `STATUS.TXT` reads), `FirmwareInfo`, `FirmwareWriter`; `DotUSB` (hardware revision); `UncachedFile`, `ReadChannel` (READ2ME v1), `LedTransport` and `LedChannel` (injected as `CLIEnvironment.channel`) |
| Settings | `SidePulseCore/Settings/*` | `SidePulseSettings` (tolerant JSON), `DarkHours`, `SettingsStore` (locked update) |
| Hooks | `SidePulseCore/Hooks/*` | installers (Claude and Antigravity JSON, Codex TOML text, the OpenCode plugin and the Pi extension generated from JS templates in `OpenCodePluginInstaller` and `PiExtensionInstaller`, with their shared parts in `AgentPluginInstaller`), `HookInstaller.perform` (install/uninstall dispatch shared by the CLI and the app), `CodexTrust`, `HookDoctor`, `HookRuntime`, `AntigravityHook` (payload and reply), `CodexTranscript`, `OriginDetector`, `HookLogStore` |
| IPC | `SidePulseCore/IPC/*` | `IPCMessage`, `EventSocketClient`, `EventSocketServer` (accept-order delivery) |
| System | `SidePulseCore/System/{Power,SleepWatcher,LaunchAgent,SDEjectGuardRule,CLILink,StreamDeckPlugin}.swift` | battery, keep-awake policy and `ProcessInfo` activity (`KeepAwakeAssertion`), sleep, wake and lid notifications (`SystemSleepWatcher`), launchd, the eject guard's card match and disk daemon pid, the `~/.local/bin/sidepulse` link (`CLILink`, `ShellPATH`, `ShellProfile`), the folder that registers the plugin with Stream Deck (`StreamDeckPlugin`) |
| Runtime | `SidePulseCore/Runtime/*` | `LedSyncService`, `SidePulseRuntime` |
| Presentation | `SidePulseCore/Presentation/*` | UI-agnostic menu/session-row/settings view models (unit-tested, including `CLILinkPresentation`, `StreamDeckPluginPresentation` and `StreamDeckTilePresentation`), `HookCLIPath`. The UI's hook state is `ProviderDoctorInfo` (`HookState` is a typealias) |
| CLI | `SidePulseCLI/*`, `sidepulse/main.swift` | argument parsing and commands; `SidePulseCLI.main(args) -> Int32` |
| Firmware | `SidePulseFirmware/*` | a library shared by the CLI and the app: `FirmwareTarget` (model and Dot revision), `FirmwareReleases` (release lookup), `FirmwarePackage` (package and checksum checks), `FirmwareUpdateChecker` (cached checks for the app), `FirmwareInstall` and `FirmwareInstallResults` (the app's upgrade and what it shows afterwards), `ZipArchive` (stored/deflate reader whose inflate never exceeds the declared size), `HTTPDownload` (capped GET, injected as `CLIEnvironment.download`) |
| Stream Deck | `SidePulseStreamDeck/*`, `sidepulse-streamdeck/main.swift` | the plugin process: `StreamDeckPluginMain`, `StreamDeckSocket`, `StatusPlugin`, `TileRenderer`, `PluginAssets`, `SidePulseOpener`, `ExecutableWatcher` |
| App | `SidePulseApp/*` | NSStatusItem menu, SwiftUI settings, `SDEjectGuard` (DiskArbitration), `StreamDeckApp` (restarts Stream Deck), `FirmwareUpdates` and `AppUpdater`, the only file that imports Sparkle |

`SidePulseCore` must not import AppKit or SwiftUI, so the hook process starts
fast.

## Conventions

- Swift 5 language mode, macOS 26+. Sparkle is the only third-party dependency,
  and only `SidePulseApp` links it; the CLI and `SidePulseCore` have none.
- Tests use XCTest (`swift test`).
- Tests never modify the real `~/.claude`, `~/.codex`, `~/.config/opencode`, `~/.gemini`, `~/.pi`,
  `~/Library/LaunchAgents`, Stream Deck's folder or `~/Library/Application Support/SidePulse` (a few legacy-hook tests read
  copies of the real agent configs). Use a temporary directory with
  `SidePulsePaths(environment: [...], home: tmp)` and `SIDEPULSE_HOME`.
- The hook path writes to stdout only for Antigravity and always exits 0.
- Writes to user config and state files are atomic (`FileUtil.atomicWrite`).
  It resolves symlinks with `realpath` (following one hop for a dangling link),
  so a dotfiles link stays and the real file is replaced. It refuses to rewrite a read-only file
  (`<path> is read-only; make it writable and try again`), which is what a
  read-only `~/.claude/settings.json` or `~/.codex/config.toml` gives on
  install.
- `LEDS.LED` is the exception: it is written in place (`LedWriter`), and is
  truncated only after the caller re-checks, once `open()` returns, that it
  still wants the write, because `open()` can wait on the macOS
  removable-volume prompt. The runtime checks there that its generation is
  still open and that the device is still in the mode the write was made for:
  Agent for syncs and previews, Manual for the one-time `off` clear. The clear
  also goes ahead only if the file still holds exactly what the app last wrote
  to that device, so it never overwrites a program written meanwhile.
- `LedWriter` (the write and the read-back), `DeviceStatusFile` and `FirmwareWriter` open with
  `O_NOFOLLOW | O_NONBLOCK` and accept only a regular file, so a symlink or
  FIFO planted on a volume can neither redirect nor block them. Discovery
  examines a mount point under a root only if it is a local `msdos` or `exfat`
  volume, and counts a `LEDS.LED` only if it is a regular file. Only an `open()` refused with EPERM
  (and not a Finder-locked file) throws `LedError.accessDenied`, shown on the
  device as the privacy notice; EACCES is a plain write error.
- Writes from separate processes (the app and `sidepulse write`) are not locked
  against each other, so their truncate-then-write can interleave; Agent mode's
  read-back rewrites a garbled file at the next sync.
- The diagnostics log (`DiagnosticsLog`, `app.log`) uses plain POSIX writes.
- Writes to third-party configs make a backup (`<file>.bak.<stamp>`) when they
  change an existing file. The OpenCode plugin and the Pi extension are SidePulse's own files: install
  backs up a changed older copy, and uninstall deletes it without a backup.
- Hooks are identified by command markers (`HookCommand.isSidePulseCommand`),
  never by log paths. The OpenCode plugin and the Pi extension count as ours only with the marker
  line `AgentPluginInstaller.marker`; any other `sidepulse.js` is never
  replaced or deleted.
- The Codex installer edits `config.toml` as text and throws
  `HookInstallError.invalidStructure` rather than lose data: for hook tables it
  cannot extend (`staticHookDefinitionProblem`, install only), and for a key
  SidePulse did not write in one of its own groups or trust tables
  (`managedTableProblem`), which is where TOML puts a key appended after the
  block.
- Prefer `\u{2028}` style escapes in Swift sources over literal invisible
  characters.

The porting reference (a detailed analysis of the Python code) was generated
during development. Where behaviour is unclear, the Python sources in
`../sidepulse/src/sidepulse/` are the ground truth.
