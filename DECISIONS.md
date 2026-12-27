# KeyDial decisions

Short records of the choices that are not obvious from the code. Newest last. Each entry says
what was decided, why, and what it costs.

## 1. One daemon, one file contract, thin frontends

The audio engine lives in exactly one process (`keydial-helper`, run by the app or a LaunchAgent).
The menu-bar app and the `keydial` CLI never touch Core Audio; they only read and write files under
`~/.config/keydial/` and watch `status.json`.

Why: a tap pipeline must be rebuilt whenever the default device changes, and only one process can
own it. Keeping the frontends dumb means a crashed or misbehaving frontend can never leave the
audio path in a bad state — the daemon keeps rendering.

Cost: every frontend action is a file write plus a `status.json` poll, so UI feedback lags by up
to ~100 ms. Acceptable for a volume knob.

## 2. `brightness.json` is the single source of truth for brightness

DDC writes, the menu-bar slider, the brightness key handler and `keydial brightness` all go
through `brightness.json` + `brightness.lock`, exactly like volume goes through `control.json`.
No frontend keeps a private brightness value.

Why: two writers with private state drift, and the user sees a slider that does not match the
display. A file contract plus an atomic write makes the last writer win deterministically.

Cost: brightness changes are serialized through a lock and a poll. Brightness steps are slow
devices anyway.

## 3. `control.lock` wait is bounded, and going ahead without it is a warning, not an error

`withControlLock` retries 100 × 5 ms (0.5 s). If the lock is still held it logs
`keydial: control.lock still held after 0.5 s…` and proceeds with the write anyway.

Why: a stuck lock must never freeze the volume keys. A volume key that does nothing is a worse
failure than a rare lost update, and the write itself is still an atomic `rename`, so
`control.json` cannot be torn.

Cost: under a pathological lock holder, two writers can race and one update can be lost. The
window is 0.5 s wide and the loser is a volume step — see decision 4.

## 4. Every writer does a locked read-modify-write, and refuses a malformed file

`writeControl` emits exactly `{"gain":…,"muted":…}` — the byte shape the contract tests pin.
Every real caller goes through `ControlOps`, which takes `control.lock`, reads the current
master, mutates one field, and writes it back. `ControlOps.currentForWrite()` throws when
`control.json` exists but does not parse: writing the defaults back would reset the master to
100% and un-mute it. Only a MISSING file yields first-run defaults. Display paths use the lenient
`ControlOps.current()`; the daemon keeps its own last-good copy (`ControlWatcher`, `publishGain`).

Why: the rename stops a torn file but not a lost update, and a corrupted file must not be
"healed" by silently discarding the user's level.

Cost: two read paths (lenient for display, strict for writes). The strict one exits non-zero and
tells the user to fix or delete the file.

## 5. LaunchAgent uses `KeepAlive=true` and waiters yield to a newer build

The LaunchAgent keeps the daemon alive. A daemon started from a terminal exits immediately if
`daemon.lock` is already held; a daemon started by launchd or by the app polls and takes over once
the lock is free. `waiterGiveUpReason` makes a waiter give up when its own executable stamp no
longer matches the running build, or when the parent process is gone (`Takeover.swift`).

Why: `KeepAlive` plus a shared lock gives exactly one live pipeline after upgrades and relaunches,
with no window where two daemons fight over the same tap.

Cost: takeover is not instant — it is a poll, so a few hundred milliseconds of silence is possible
during an upgrade. The tap is torn down and rebuilt, which is the same path as a device change.

## 6. The build never calls git

`build.sh` derives the build stamp from a source fingerprint (`find … | sort | xargs shasum |
shasum | cut -c1-7`) instead of `git rev-parse`, and `scripts/version.sh` reads the version from
`App/Info.plist`.

Why: the build must work from an exported tree, a zip, or a machine without git, and it must not
depend on repository state.

Cost: the stamp is not a commit id, so it does not map back to a revision without the source tree.

## 7. Out of scope on purpose

No Sparkle auto-update, no Stream Deck plugin, no docs site, no release scripts. The first
requires a signing and update channel; the rest are separate products. KeyDial ships as a signed
`.app`, a CLI installer and a LaunchAgent installer.

## 8. Fixes from the independent code review

Confirmed against the code and fixed; each is guarded by a test or by a comment that states the
invariant.

- **A malformed `control.json` is never overwritten.** See decision 4.
- **`brightness.lock` uses the same bounded wait as `control.lock`.** One shared
  `withBrightnessLock` (0.5 s, then fail-open with a warning) replaces two blocking `LOCK_EX`
  calls whose comments claimed fail-open. A stopped holder can no longer freeze the menu's
  brightness queue.
- **The LaunchAgent runs the app-bundled helper.** `install-daemon.sh` prefers
  `KeyDial.app/Contents/MacOS/keydial-helper`, which is covered by the app's Info.plist and
  signature, so the System Audio Recording grant is attributed to KeyDial. The bare
  `build/keydial-helper` is its own responsible process with no usage description.

Also hardened: `atomicWrite` fsyncs before the rename; the volume-key handler uses the cached
status level instead of reading `control.json` inside the CGEventTap callback; `StatusWatcher`
uses the `pid` it already parsed; `spawnDaemon` no longer force-unwraps the executable URL.

Signing prefers a stable local identity (`Local Dev`, then `KeyDial Dev`) over ad-hoc, so TCC
grants survive rebuilds.

## 9. Per-app volume was removed; the engine is one global tap

KeyDial shipped a per-app volume (one aggregate, N taps, an `apps` map in `control.json`, a live
roster in `status.json`, menu rows and `keydial apps` / `keydial app …`). It was removed on
purpose: the product is a master volume knob, and the per-app surface added a second tap topology,
a roster poll, and a rebuild decision on every control change for a feature the user did not want.

What went with it: `Sources/Engine/AppRoster.swift`, `Sources/App/AppRows.swift`,
`Sources/Shared/AppTarget.swift` (its `sanitizeForOutput` lives in `ControlFile.swift` now), the
`apps` key in both JSON files, the `apps`/`app` CLI verbs, the 1 s roster poll and process-list
listener, `skippedAppTaps`, and `KEYDIAL_NO_APP_TAPS`. `SPEC-per-app-volume.md` was deleted.

What stays proven: the single-tap buffer rule (the tap is the LAST input buffer of the aggregate)
was verified on real hardware with the meter and a time-division mute test before the removal, so
the remaining pipeline rests on measured behavior, not on the multi-tap generalisation.

Cost: apps can no longer be leveled individually; everything rides the master. If per-app volume
is ever wanted again, the removed design (single aggregate, per-app taps created first and only
successful ones excluded from the global tap, identity overrides pruned, failed taps remembered)
is the shape to rebuild — and its two hard-won lessons were: rebuild `procs` from the current scan
only, and rebuild the pipeline only when the tap SET changes, never on a level change.

## 10. The status item is ONE fixed-width image, not an image plus a title

The menu-bar item used `imagePosition = .imageLeft` with a `title`, inside a fixed 54 pt item.
AppKit centres that pair inside the item, so every step that changed the text width
("9%" → "10%" → "100%", "已静音") moved the dial sideways, and the item's slack moved with it.

Now `MenuBarIcon.statusImage` draws the dial and the text into a single template image whose
width is computed once for the widest normal text (`max("100%", "已静音")`): dial pinned at x=0,
text starting 3 pt after it, monospaced digits so 88% → 89% changes nothing at all.

Why: the item must never reflow the right side of the menu bar, and the dial must never move.
Only the ⚠︎ badge can widen the item (and it shrinks back when the problem clears) — a problem
state is exactly when a visible change is welcome.

Cost: the text is drawn by us instead of by the button cell, so it does not follow the system's
title baseline exactly; measured in the menu bar it lines up with the dial. VoiceOver reads the
level through `setAccessibilityTitle`.

## 11. Brightness has two targets, and the menu re-reads the hardware when it opens

`keydial brightness` now takes `--display external|internal|all`. `external` (the default, so
existing hotkey bindings keep working) is DDC over I2C; `internal` is the MacBook panel through
the private DisplayServices entry points, the same ones the menu-bar app already used; `all`
drives both and prints `external=<n> internal=<n>`.

Why: the CLI could only move external monitors, so a hotkey bound to it was useless on a laptop
screen — while the menu could already do both.

The menu's external slider also re-reads the real level every time the menu opens (monitor first,
`brightness.json` as the fallback), instead of showing the value the app last wrote. A CLI change
used to be invisible until a display change forced a re-read.

Cost: opening the menu now does one DDC read (~0.1–0.3 s) before the external row corrects
itself; the row shows the tracked value first and then snaps to the truth. The internal panel
needs no cache: macOS owns that level and DisplayServices reads it reliably.
