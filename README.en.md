# KeyDial

A free, open-source macOS 14.4+ utility that adds a real, keyboard-drivable software master
volume to any audio output, including fixed-level pro interfaces and DACs where the macOS
volume keys only show the crossed-out "no volume" HUD — plus a software master volume for
whatever is playing right now.

> 中文版见 [README.md](README.md)。Architecture and contract reference: [BUILD.md](BUILD.md);
> design trade-offs and history: [DECISIONS.md](DECISIONS.md).

It installs no driver and no kernel extension, and it needs no admin rights. KeyDial uses a
driverless Core Audio process tap (macOS 14.4+): a small daemon taps every app's output, mutes
the direct path, and re-renders the mix to your output device through a software gain. On an
output that has its own settable volume (the built-in speakers, for example), KeyDial drives
that device volume directly and keeps the two in sync both ways; the software gain is then
used only for mute. On fixed-level outputs it remembers your level per
device, so switching back to your interface brings back the volume you left it at. It **fails
open**: if the daemon ever dies, macOS restores the normal direct audio path immediately, so a
crash can never leave you muted.

## Build from source

Requires macOS 14.4+ and the command-line developer tools that ship with the system:
`build.sh` calls their compiler, code-signing and icon-packaging commands.

```sh
./build.sh && open build/KeyDial.app
```

That one command regenerates the icons from the SVG masters, compiles the engine
(`build/keydial-helper`, the daemon **and** the CLI in one binary), builds the menu-bar app,
bundles the daemon inside `build/KeyDial.app`, and signs it. `SKIP_ICONS=1 ./build.sh` reuses
the committed `AppIcon.icns`.

Ad-hoc-signed builds are unsigned as far as macOS is concerned: right-click → Open once, or
`xattr -dr com.apple.quarantine build/KeyDial.app`.

> **⚠️ Ad-hoc builds: re-grant after every rebuild.** With ad-hoc signing each rebuild changes
> the app's code identity, so macOS silently invalidates the grants while the Settings toggles
> still show enabled. Sign with a stable local certificate — **"Local Dev"** (preferred) or
> **"KeyDial Dev"**, or a Developer ID — and
> `build.sh` picks it up automatically: grants then survive rebuilds. To recover a build you
> already have, use the menu's **修复音量键…** row (Accessibility), the **音量控制已关闭。请检查权限…**
> row (System Audio Recording), and the **启用亮度键（输入监控）…** row (Input Monitoring).

Contract tests (no audio hardware, no permissions, ~1 s):

```sh
scripts/test.sh
```

## First run

1. Open KeyDial. macOS asks for two permissions.
2. Allow **Accessibility**. This lets KeyDial use your volume keys.
3. Allow **System Audio Recording**. This lets KeyDial change the volume. KeyDial does not
   record or save any sound.
4. Check the menu bar. You see the KeyDial knob (its indicator slot is fixed, matching the
   app icon) with the live level next to it. If you see ⚠︎, open the menu: it shows what to
   fix. If you cannot find the icon, open KeyDial again to show its menu.
5. Turn on **登录时启动** in the menu. Then the volume keys keep working after you restart.
6. Only for an external monitor: to use the brightness keys, click **启用亮度键（输入监控）…**.

Optional check in Terminal: `build/KeyDial.app/Contents/MacOS/keydial-helper get` prints
`running=true pipeline=true` and your device name.

## Pick your frontend

| Frontend | Needs | What you get |
|---|---|---|
| **Menu-bar app** (`Sources/App/`) | Accessibility + System Audio Recording (+ Input Monitoring for the brightness keys) | Volume keys work (hold **⇧ Shift** for 1% fine steps); the knob + live level in the menu bar (+ ⚠︎ when broken); volume + brightness sliders, mute, HUD; Start at Login; self-repair actions |
| **CLI** (`scripts/install-cli.sh`) | a running daemon for the volume commands; `brightness` and `doctor` need nothing | `keydial up/down/mute/set/get/brightness/doctor` from any terminal or hotkey tool |
| **Karabiner / BTT / skhd** | that tool + the CLI | Bind any key to the CLI (recipe in the appendix) |

Every frontend needs the engine built once. `./build.sh` does that; it is the one build command.

Run exactly one daemon. It enforces this itself with a lock file: a second one started from a
terminal exits immediately, and one started by launchd or the app waits and takes over when the
first one stops. The menu-bar app prefers your LaunchAgent when one is installed (and revives it
if it died); otherwise it runs its own bundled daemon.

### Display brightness (menu-bar app, Apple Silicon)

With an external DDC-capable monitor attached, the menu-bar app controls its brightness over
DDC/CI; the MacBook's own panel is driven through DisplayServices. Neither kind of write
needs a permission:

- The hardware brightness keys drive it. By default the keys follow the mouse; turn
  **亮度键跟随鼠标所在屏** off to only take the keys while no built-in display is active.
  Toggle the whole feature with **使用亮度键**.
- Grabbing those keys needs **Input Monitoring** (System Settings → Privacy & Security → Input
  Monitoring), and like the other grants it dies on every ad-hoc rebuild. The menu's
  **启用亮度键（输入监控）…** row appears exactly when that grant is what's missing. The slider, a
  hotkey and the CLI all work without it.
- A second slider (sun icons) appears in the dropdown, and brightness changes get their own HUD.
- All external displays move together for now. On Intel Macs the feature stays hidden.

**The universal fallback: a hotkey bound to the CLI.** Some keyboards can't be reached by key
capture at all (boards with no brightness keys, a Bluetooth Magic Keyboard with Touch ID, keys
rerouted by vendor software). For any of these, bind the permission-free CLI to a shortcut:

```sh
keydial brightness up                        # +6% on the external monitor(s) — the default
keydial brightness down --display internal   # the MacBook's own panel
keydial brightness set 40 --display all      # both at once
keydial brightness get --display all         # external=88 internal=81
```

`--display` (or `-d`) takes `external` (default, so existing bindings keep working), `internal`
or `all`; it may sit anywhere in the arguments. A single target prints `brightness=<n>`, `all`
prints `external=<n> internal=<n>`.

### Keep the daemon alive without the app (LaunchAgent)

```sh
scripts/install-daemon.sh     # installs + starts; survives logout/reboot
scripts/uninstall-daemon.sh   # clean removal
```

The installer points the LaunchAgent at the helper **inside `build/KeyDial.app`**, so the daemon
inherits the app's Info.plist (the TCC usage descriptions) and signature and the System Audio
Recording grant is attributed to KeyDial. It falls back to the bare `build/keydial-helper` with a
warning when the app has not been built; that binary is its own responsible process and has no
usage description, so prefer building the app first.

Logs go to `~/.config/keydial/daemon.log`.

### The `keydial` command

```sh
scripts/install-cli.sh        # symlinks build/keydial-helper to ~/.local/bin/keydial
```

Installed from a copy of the app instead? Link the binary inside the bundle:

```sh
mkdir -p ~/.local/bin
ln -sfn /Applications/KeyDial.app/Contents/MacOS/keydial-helper ~/.local/bin/keydial
```

```
keydial up [step]     volume += step (default 6), un-mutes, prints: gain=48 muted=false
keydial down [step]   volume -= step (default 6), un-mutes, prints the new level
keydial mute [on|off] set mute explicitly, or toggle with no argument; prints the new level
keydial set <0-100>   set the volume
keydial get           print: gain=42 muted=false running=true pipeline=true device="USB Audio Interface"
keydial doctor        diagnose the daemon, audio-capture permission, launchd and conflicts, with fixes
keydial brightness up|down [step] | set <0-100> | get [--display external|internal|all]
                      display brightness (needs NO permission, bind it to any key);
                      external = DDC monitors (default), internal = the MacBook panel
```

For repeatable shortcuts, use `keydial mute on` / `keydial mute off`. With no `on`/`off`,
`mute` still toggles, so existing key bindings keep working.

The writing subcommands (`up`/`down`/`mute`/`set`) only write
`control.json` and exit immediately; the running daemon applies the change within 100 ms. The
reading one (`get`) writes nothing: it prefers `status.json`, the
daemon's applied truth, and falls back to `control.json` when no daemon has written one.
A writing subcommand run with no daemon prints a warning on stderr: the change is
saved and applies when a daemon starts. `brightness` needs no daemon at all: it talks to the
display over DDC directly. `doctor` changes nothing you care about: it writes and immediately
deletes one probe file to prove the config dir is writable, never touches your volume, and exits
non-zero when it finds problems. For debug metering, `KEYDIAL_METER=1 keydial-helper` runs the
daemon with per-second in/out RMS logging (stop the normal daemon first, since the single-instance
lock makes a second one exit).

## Scripting: the control contract

Four JSON files in `~/.config/keydial/` are the whole API, plus the lock files that guard writes:

- `control.json`: `{"gain": 0-100, "muted": bool}`.
  Write it (atomically: temp file in the same directory, then rename) and the daemon applies it
  within 100 ms. On a fixed-level output one point is 0.5 dB: 100 is
  full level, 94 is 3 dB down, 50 is 25 dB down, 0 is silent. Malformed content is ignored and
  the daemon keeps its last good values.
  A **frontend** write refuses a malformed file instead of replacing it: `keydial set 50` on a
  corrupted `control.json` exits non-zero and leaves the bytes alone, because writing the
  defaults back would reset the master to 100% and un-mute it.
  Fix or delete the file, then retry. A *missing* file is still first-run defaults.
- `control.lock`: hold an exclusive `flock(2)` on it around a read-modify-write, then do the
  atomic rename. The rename stops a torn file but not a lost update: a level written
  between another writer's read and its rename disappears without the lock. Every first-party
  frontend takes it. The wait is bounded: after about 0.5 s a writer logs a warning and goes
  ahead without the lock. See `DECISIONS.md`.
- `status.json`, written by the daemon on every change:
  - `gain`, `muted`: the applied level.
  - `running`: daemon alive (`false` after a clean shutdown). Readers should also probe `pid`:
    KeyDial's own frontends treat the file as `running:false` when that process is gone, so a
    hard-killed daemon can't leave a lying status behind.
  - `pipeline`: `true` only when audio is actually being captured and re-rendered.
    `running:true, pipeline:false` almost always means the System Audio Recording permission is
    missing (or `reason:"no-device"`: no output device; `reason:"render stalled"`: the daemon tore
    the tap down after the render callbacks went quiet while apps were playing, and is rebuilding
    it).
  - `device`: current output device name. `pid`: the daemon's process id. `reason`: why the
    pipeline is down (omitted when it's up). `version` and `exe`: the daemon's build and binary
    path, which `keydial doctor` compares with its own.
- `brightness.json`: `{"percent": 0-100}`, the last applied external-display brightness, under
  `brightness.lock`. Both the CLI and the menu-bar app write it on every apply. The CLI steps
  from it; the menu-bar app re-reads the monitor (falling back to this file) at launch, on a
  display change and **every time the menu opens**, so a CLI change shows up the moment you open
  the menu instead of a stale slider. The built-in panel is not in this file: macOS owns that
  level, so it is always read back from DisplayServices.
- `devices.json`: `{"<device UID>": {"gain": 0-100}}`, the last master level per fixed-level
  output. The daemon owns it: it saves the outgoing device's level on a switch and on shutdown,
  and restores the incoming one's. Read it if you like; don't write it while the daemon runs.
- `daemon.lock`: the single-instance lock the daemon holds for its lifetime. Probing it is the
  authoritative liveness check (`keydial doctor` and the menu-bar app both do).

## Troubleshooting

Start with `keydial doctor`. It checks the config dir (with a real atomic write), the daemon (via
its lock file, immune to stale files) and its build, the audio pipeline, launchd, and known
conflicting apps, and prints the exact fix for anything broken. It does not check the
Accessibility or Input Monitoring grants: those show up in the menu-bar app (the ⚠︎ badge and the
repair rows).

- **Volume keys do nothing, but Accessibility shows KeyDial enabled.** Stale grant after a
  rebuild; see the ad-hoc warning under [Build from source](#build-from-source). Menu →
  **修复音量键…** fixes it in one click.
- **Menu says "音量控制已关闭。请检查权限…".** The daemon can't create its tap, so grant System
  Audio Recording to whichever app runs the daemon. Audio keeps playing normally until then
  (fail-open), and the volume keys deliberately fall through to macOS so you see the native
  crossed-out HUD instead of fake feedback.
- **Menu says "音量控制正在重启".** The audio path stopped and KeyDial is rebuilding it by itself,
  which can take up to 5 minutes. Sound keeps playing meanwhile, without KeyDial's volume.
- **Keys work only sometimes.** Another app that also listens for the media keys may grab them
  first, and the menu warns when one is running. Disable its volume-key handling or launch
  KeyDial after it.
- **Menu-bar icon is dimmed.** KeyDial isn't controlling audio right now. Open the menu: the
  broken row names the problem and is usually clickable as the fix.
- **Brightness keys don't respond.** First suspect the **Input Monitoring** grant, which dies on
  every ad-hoc rebuild. The menu's **启用亮度键（输入监控）…** row grants it in one click. Beyond
  that, check the **使用亮度键** and **亮度键跟随鼠标所在屏** toggles. The slider in the menu
  always works when the row is visible.

## Gotchas
- **Virtual audio devices as your default output** (any software that takes over and re-plays
  system audio): quit/uninstall it. KeyDial taps the default output and re-renders back to it;
  a virtual device that re-plays that audio creates a feedback loop. KeyDial covers the same
  "software volume" job without a driver, so it *replaces* such software rather than running
  alongside it.
- **System Audio Recording permission** is granted per responsible process: under the LaunchAgent
  that's the daemon itself; when the menu-bar app spawns the daemon, the prompt names *that* app
  instead. Grant it once per app identity. With ad-hoc signing that means again after each
  rebuild; a stable "KeyDial Dev" cert removes that.
- On a fixed-level output, the macOS volume HUD stays the crossed-out one unless you use the
  menu-bar app (which replaces it with its own HUD). Karabiner/BTT bindings change the volume
  without any HUD.
- **AirPlay speakers work as a system output.** Pick an AirPlay device in Control Center → Sound
  and KeyDial controls its volume like any other output (it follows the default output
  automatically). What it *can't* touch is in-app casting: the cast button inside a player app
  streams straight to the speaker and never passes through the Mac's audio output. No tap-based
  tool can reach that path.
- **The tap is the LAST input buffer of the aggregate.** The aggregate's input buffers are
  the sub-device's own inputs followed by one buffer per tap in `taps` order; with one global
  tap that means the last buffer. Proven on real hardware (HDMI output); the first-callback
  shape line in `daemon.log` (`in=N buffers (last tap: …, taps=1)`) lets any other device be
  checked the same way.

## Needs a real Mac to verify

Everything below is exercised by the code paths but cannot be proven in a build-only environment
(no audio hardware permission, no key events):

1. **The audio chain** — tap → aggregate → IOProc → device, including gain/mute audibility, a
   device switch, and that a killed daemon restores the direct path (fail-open).
2. **The input layout on devices with their own input streams** — the
   `first IO callback: in=… (taps=1)` line in `~/.config/keydial/daemon.log` on an audio
   interface (the tap must still be the last input buffer).
3. **TCC permissions** — System Audio Recording for the daemon's responsible process,
   Accessibility for the key tap, Input Monitoring for the HID brightness route.
4. **Key capture** — volume keys (and ⇧ Shift for 1% steps) with no native HUD, brightness keys,
   and the tap re-enabling after `kCGEventTapDisabledByTimeout`.
5. **DDC brightness** on an external display, and the brightness HUD.

## Appendix: bind keys with Karabiner / BTT / skhd

<details>
<summary>Karabiner-Elements complex modification (volume keys → KeyDial)</summary>

Paste into `~/.config/karabiner/assets/complex_modifications/keydial.json`, then enable it in
Karabiner → Complex Modifications → Add rule:

```json
{
  "title": "KeyDial volume keys",
  "rules": [
    {
      "description": "Hardware volume keys → KeyDial (F10/F11/F12 positions: mute/down/up)",
      "manipulators": [
        {
          "type": "basic",
          "from": { "consumer_key_code": "volume_increment", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial up" }]
        },
        {
          "type": "basic",
          "from": { "consumer_key_code": "volume_decrement", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial down" }]
        },
        {
          "type": "basic",
          "from": { "consumer_key_code": "mute", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial mute" }]
        }
      ]
    }
  ]
}
```

If your keyboard sends plain function keys instead (you enabled "Use F1, F2, etc. keys as standard
function keys"), swap each `from` for `{ "key_code": "f12" }` / `"f11"` / `"f10"`.

Add external-monitor brightness the same way (Karabiner captures these keys at the HID level, below
where the menu-bar app's tap loses them):

```json
{
  "type": "basic",
  "from": { "consumer_key_code": "display_brightness_increment", "modifiers": { "optional": ["any"] } },
  "to": [{ "shell_command": "$HOME/.local/bin/keydial brightness up" }]
},
{
  "type": "basic",
  "from": { "consumer_key_code": "display_brightness_decrement", "modifiers": { "optional": ["any"] } },
  "to": [{ "shell_command": "$HOME/.local/bin/keydial brightness down" }]
}
```

</details>

The same one-liners work anywhere that can run a shell command: BetterTouchTool (Execute Shell
Script → `~/.local/bin/keydial up`), skhd (`f12 : ~/.local/bin/keydial up`), or a Raycast script
command.
