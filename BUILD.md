# KeyDial build plan (architecture + contract reference)

> This file is the architecture and contract reference for an agent working **inside this
> repo**. It has no memory of any design conversation, and everything needed is here. Read it
> top to bottom before touching code.

## What KeyDial is

A free, open-source **macOS 14.4+** utility that adds a software **master output volume** to any
Mac audio output. It exists because
many pro audio interfaces (the Focusrite Scarlett 2i2 and most fixed-level interfaces/DACs)
expose no software or OS volume at all: the macOS volume keys show the crossed-out "no volume"
HUD and do nothing.

**The engine** is a driverless Core Audio **process tap**: a Swift daemon taps every
output-producing process except itself, mutes their direct path (`.mutedWhenTapped`), and
re-renders the mix to the current default output through an IOProc that multiplies each sample by
a software gain. On an output that owns a settable volume, the daemon drives that device volume
directly with two-way sync and keeps the software gain at pass-through (mute still applies);
the software gain is the master only on fixed-level devices. It **fails open**: if the daemon dies,
`coreaudiod` tears down the private taps/aggregate and audio returns to normal. No driver, no
admin, no kext.

## The architecture: one daemon, one file contract, thin frontends (read this twice)

The **product is the daemon + a one-file control contract.** Every user-facing thing is a thin
frontend that writes those files. The daemon has no idea who wrote them.

```
  keyboard vol keys ─┐
   (Karabiner / BTT / ├─► CLI:  keydial up|down|mute|set 50|get ─┐
    skhd / Raycast)   │                                          │  atomic write
  menu-bar app ───────┤  (natively grabs the volume keys)        ├─► ~/.config/keydial/control.json
   (zero-config)      │                                          │       │  daemon polls every 100 ms
                      └─► slider / mute                         ─┘       ▼
                                                                    keydial-helper applies gain
                                                                    (Core Audio process taps)
```

| # | Piece | Serves | Where |
|---|-------|--------|-------|
| 1 | Daemon (the tap engine) + CLI in the same binary | everything | `Sources/Engine/` |
| 2 | The contract (control/status/brightness/devices + locks) | every frontend | `Sources/Shared/` |
| 3 | Menu-bar app (volume keys **+ the visual layer**) | everyone: zero-config + on-screen feedback | `Sources/App/` |
| 4 | LaunchAgent + install scripts | keeping the daemon alive | `launchd/`, `scripts/` |

## Layout

```
build.sh                     the ONE build command (icons → engine → app → signed KeyDial.app)
App/Info.plist               bundle identity (com.mockitesting.keydial), TCC usage strings
App/KeyDial.entitlements     audio-input, for hardened-runtime release builds
Assets/AppIcon/AppIcon.svg   app icon master  → AppIcon.icns (scripts/make-icons.sh)
Sources/MenuBarIcon.swift    the menu-bar dial + status item, drawn in code (no raster asset)
Sources/Shared/              ControlFile.swift, Conflicts.swift,
                             DeviceLevels.swift, StallMath.swift, Takeover.swift
Sources/Engine/              keydial-helper.swift (daemon + CLI), DDC.swift, BuiltIn.swift
Sources/App/                 KeyDialApp.swift, VolumeKeyTap.swift, StatusWatcher.swift,
                             HUDWindow.swift, SystemOSD.swift, DDCBrightness.swift,
                             BuiltInBrightness.swift, SystemHotkeys.swift, BrightnessKeyListener.swift
Sources/Tests/               ControlFileTests.swift (contract regression suite)
launchd/                     com.mockitesting.keydial.plist (LaunchAgent template)
scripts/                     test.sh, install-cli.sh, install-daemon.sh, uninstall-daemon.sh,
                             version.sh, make-icons.sh + make-icons.swift
build/                       output: keydial-helper (daemon+CLI) and KeyDial.app
```

## The contract (the universal API: do not break it)

- **`~/.config/keydial/control.json`** holds `{"gain": <int 0-100>, "muted": <bool>}`.
  Any frontend WRITES this. The daemon
  reads it every 100 ms (lenient parse: bad/partial JSON keeps the last good value). Where the
  software gain is the volume (a fixed-level output), one point is
  0.5 dB: 100 is unity, 94 is -3 dB, 50 is -25 dB, 0 is silent (`loudnessMultiplier` in
  `Sources/Shared/ControlFile.swift`). On an output with its own volume the master is the
  device's own 0-100 scale instead.
  **A writer MUST read-modify-write under `control.lock`, never blind-replace the file.**
  `ControlOps` does exactly that (read the master under the lock, change it, write it back).
  `writeControl(_:)` is the raw primitive the tests pin; a frontend calls it only through
  `ControlOps`, and refuses to write at all when the existing file is malformed.
- **`~/.config/keydial/status.json`** holds `{"gain","muted","running","pipeline","device","pid",
  "reason"?,"version"?,"exe"?}`. `pipeline` is the capture pipeline's health (a daemon can
  be `running:true` with `pipeline:false` when the System Audio Recording grant is missing).
  `pid` is what readers probe to catch a hard-killed daemon: treat the file as `running:false`
  when that process is gone. The daemon WRITES this atomically on every change (and
  `running:false` on shutdown). Frontends READ it to show the live level.
- **`~/.config/keydial/brightness.json`** holds `{"percent": <int 0-100>}`. The single shared
  source of truth for external-display brightness: the CLI (`Sources/Engine/DDC.swift`) and the
  menu-bar app (`Sources/App/DDCBrightness.swift`) both write it under `brightness.lock` on every
  apply. The CLI steps from it; the app steps from its own level, reseeded from the monitor at
  launch and on a display change. See `DECISIONS.md`.
- **`~/.config/keydial/devices.json`** holds `{"<device UID>": {"gain": <int 0-100>}}`: the last
  master level per fixed-level output (`Sources/Shared/DeviceLevels.swift`). Daemon-owned and
  additive. Saved on a device switch and on shutdown, never per key press; a daemon start restores
  nothing, since `control.json` already holds the user's last level.
- **`~/.config/keydial/control.lock`** guards the read-modify-write itself. The atomic rename stops
  a torn file but not a lost update: a level written between another writer's read and
  its rename vanishes. Every Swift frontend wraps its RMW in an exclusive `flock(2)` on this file
  (`withControlLock`). The wait is bounded: a writer still blocked after about 0.5 s logs a warning
  and writes without the lock, so a stopped holder cannot freeze the daemon. `brightness.lock`
  plays the same role for `brightness.json`; `daemon.lock` is the daemon's single-instance lock.
- **All writes to these files MUST be atomic** (write a temp file in the same dir, then
  `rename()`), because several frontends may write concurrently and the daemon reads mid-write.
  This is the #1 thing to get right.

**Gate:** `scripts/test.sh`, the contract regression tests (`Sources/Tests/ControlFileTests.swift`).
Run it after any change to `Sources/Shared/`. It pins the invariants above: a malformed
control.json is never overwritten, lenient parsing keeps the last good value, gains clamp to
0-100, a dead daemon can't claim `running:true`, and `atomicWrite` leaves no `.tmp` behind. It writes to a
throwaway home via `CFFIXED_USER_HOME` (**not** `$HOME`, which `homeDirectoryForCurrentUser`
ignores) so it can never touch your real `~/.config/keydial`.

## The engine

- `Pipeline` builds **one aggregate device with one global tap** (every output-producing process
  except ourselves). Tap creation failure, aggregate failure and IOProc failure each clean up
  symmetrically and leave the direct path live (fail-open).
- **Real-time contract (non-negotiable):** the IOProc takes no lock, allocates nothing, does no
  file IO and never blocks. Gains live in a buffer allocated once per pipeline (`GainBuffer`) and
  are read as plain word-aligned 32-bit loads; the heartbeat is a plain 64-bit store. Metering
  (`KEYDIAL_METER=1`) is lock-free for the same reason and tolerates a lost sample.
- **Tap-buffer order:** the aggregate's input ABL is the sub-device's inputs followed by one
  buffer per tap in `taps` order, so with one tap the tap is the LAST input buffer (proven on
  real hardware). The shape is logged at the first callback so any other device can be checked
  the same way.
- `Engine` owns the pipeline lifecycle: default-output and device listeners, the 2 s retry loop
  (fail-open), the device-volume scalar two-way sync, the per-output level memory, the
  render-stall watchdog (`StallMath.swift`), and the status publisher.
- **Single instance:** the daemon holds an exclusive `flock` on `daemon.lock` for its lifetime. A
  second one from a terminal exits at once; one started by launchd or the app waits (polling once
  a second) and takes over when the winner exits, stepping aside for a newer binary or a dead
  parent (`Takeover.swift`).

## Frontends

- **CLI** (`keydial-helper` with a subcommand): `up|down|mute|set|get`, `brightness`, `doctor`,
  `--version`. The volume verbs never touch
  Core Audio: they read/modify/atomic-write `control.json` and exit. `brightness` takes
  `--display external|internal|all` (default `external` = DDC, `internal` = the MacBook panel via
  DisplayServices, `all` = both) and needs no daemon and no permission.
- **Menu-bar app**: a session `CGEventTap` for the volume keys (⇧ Shift = 1% fine steps) and the
  brightness hotkeys, the knob mark + live level in the menu bar, sliders, mute, a status-driven
  HUD (it reacts to *any* frontend), Start at Login, permission
  detection with one-click repair, DDC + built-in brightness, and daemon ownership (prefers a
  LaunchAgent, falls back to its bundled daemon).

## How to work

- Verify by **measurement and by ear**, not by assumption: after every change to the audio path,
  confirm with `KEYDIAL_METER=1` and by listening. Everything in "Needs a real Mac to verify"
  (README) is exactly the list a build-only environment cannot prove.
- Keep the daemon **fail-open** at all times: no change may leave a path where a crash mutes audio
  permanently.

## Gotchas you MUST carry into code + docs

- **Background Music (biggest conflict):** BGM must be quit/uninstalled. With BGM as the default
  output the daemon double-captures and feeds back. KeyDial *replaces* BGM, so say so in the
  README.
- **TCC (System Audio Recording):** process taps need this grant for the *responsible* process.
  Under the LaunchAgent it's the daemon's context; under the menu-bar app it's that app. First run
  triggers the prompt. A packaged `.app` needs `NSAudioCaptureUsageDescription` in its
  `Info.plist`.
- **Atomic writes** to the contract files (temp + `rename`) are non-negotiable with multiple
  frontends.
- **Ad-hoc signing mints a new identity per build**, so every TCC grant resets. Sign with a stable
  cert ("KeyDial Dev" or a Developer ID) for anything you will actually run.

## Constraints

- **Never run any `git` command.** Prepare changes only; the user runs git. `build.sh` stamps a
  source fingerprint instead of a commit id, so the build never needs git either.
- **Never run `--fix`/`--force`** on any repair/migration tool. Show what it would do.
- **Timestamped backup before editing any config/plist in place** (`install-daemon.sh` does this).
- **No locks, allocations, file IO or blocking calls inside the audio IOProc.**
- **No change may break fail-open.**
- Swift: keep it tight and idiomatic, match the existing style. **No new dependencies** without
  justification.
- Keep everything generic and open-source-clean: no machine names, no account names, no personal
  refs.
- Small, composable, surgical changes; every changed line traces to this plan.

## Definition of done

1. `./build.sh` produces `build/keydial-helper` and a signed `build/KeyDial.app`.
2. `scripts/test.sh` passes.
3. `keydial up/down/mute/set/get/brightness/doctor` behave as documented, and concurrent
   writes never corrupt `control.json`.
4. On a real Mac (see README, "Needs a real Mac to verify"): volume keys drive KeyDial with no
   macOS HUD, the menu-bar knob and HUD track any frontend, and killing the daemon restores the
   direct path immediately.
