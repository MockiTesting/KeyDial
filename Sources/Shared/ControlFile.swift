// ControlFile.swift: the KeyDial control-file contract, shared by every Swift frontend
// (the keydial-helper daemon/CLI and the menu-bar app).
//
// The product is one daemon plus this one file contract; every user-facing thing is a thin
// frontend that writes these files. The daemon has no idea who wrote them.
//
// ~/.config/keydial/
//   control.json     {"gain": <int 0-100>, "muted": <bool>}
//                    Any frontend WRITES it; the daemon polls it every 100 ms (lenient parse:
//                    bad/partial JSON keeps the last good value). Writes MUST be atomic (unique
//                    temp file in the same directory, then rename(2)) because several frontends
//                    may write concurrently and the daemon may read mid-write. Wrap every
//                    read-modify-write in withControlLock: the rename stops a torn file but not
//                    a lost update.
//   control.lock     flock(2) around that read-modify-write. Bounded wait (~0.5 s), then it
//                    writes anyway and says so, so a stopped holder cannot freeze the daemon.
//   status.json      {"gain","muted","running","pipeline","device","pid","reason"?,
//                     "version"?,"exe"?}: the daemon's applied truth, written atomically on every
//                    change (running:false on shutdown). `pid` is what readers probe to catch a
//                    hard-killed daemon: treat the file as running:false when that process is
//                    gone.
//   brightness.json  {"percent": <int 0-100>} under brightness.lock: the single shared source of
//                    truth for external-display brightness (CLI and menu-bar app both write it).
//   devices.json     {"<device UID>": {"gain": <int 0-100>}}: the last master level per
//                    fixed-level output. Daemon-owned, additive (DeviceLevels.swift).

import Foundation

// MARK: - paths

let configDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/keydial", isDirectory: true)
let controlURL = configDir.appendingPathComponent("control.json")
let statusURL = configDir.appendingPathComponent("status.json")
let brightnessURL = configDir.appendingPathComponent("brightness.json")
let controlLockURL = configDir.appendingPathComponent("control.lock")
let brightnessLockURL = configDir.appendingPathComponent("brightness.lock")
let daemonLockURL = configDir.appendingPathComponent("daemon.lock")
let daemonLogURL = configDir.appendingPathComponent("daemon.log")

// MARK: - levels

func clampGain(_ n: Int) -> Int { min(100, max(0, n)) }

/// What a 0-100 level means as an amplitude: 0.5 dB per point, so every 6-point key press is
/// an even 3 dB step and 100 stays unity. A straight gain/100 made presses near the top
/// barely audible and presses near the bottom jump 6 dB. 0 is silent.
func loudnessMultiplier(_ gain: Int) -> Float {
    let g = clampGain(gain)
    return g == 0 ? 0 : powf(10, Float(g - 100) * 0.5 / 20)
}

struct Control: Equatable {
    var gain: Int    // 0-100
    var muted: Bool
    var multiplier: Float { muted ? 0 : loudnessMultiplier(gain) }
}

struct Status: Equatable {
    var gain: Int
    var muted: Bool
    var running: Bool
    /// Additive field: true only when the daemon's tap->gain->device pipeline is
    /// actually rendering. running && !pipeline usually means the System Audio
    /// Recording permission is missing or no output device is available.
    var pipeline: Bool
    var device: String
    /// Additive: why the pipeline is down. "" (up), "no-device", or error text.
    var reason: String
    /// Additive: the daemon's build ("1.0.0 (abc1234)") and binary path, "" from an
    /// older daemon. Lets doctor spot a stale daemon that won the lock.
    var version: String = ""
    var exe: String = ""
    /// Additive: the daemon's pid, so a frontend can probe liveness without re-reading
    /// the file. 0 when an older daemon wrote none.
    var pid: Int32 = 0
}

// MARK: - config dir

/// The config directory holds KeyDial's own config and logs (status.json, daemon.log),
/// so it is private to this user. Existing installs are tightened by the daemon at start.
func ensureConfigDir() throws {
    try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
}

// MARK: - reading

/// Lenient master parse: a malformed file, a non-object, or a missing file returns nil
/// (the caller keeps its last good values); a missing key keeps `previous`.
func readControl(previous: Control) -> Control? {
    guard let data = try? Data(contentsOf: controlURL),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var c = previous
    if let n = obj["gain"] as? NSNumber { c.gain = clampGain(n.intValue) }
    if let b = obj["muted"] as? Bool { c.muted = b }
    return c
}

/// The daemon's live status, or nil if it never wrote one (or the file is malformed).
///
/// Truthful even after a hard kill: the daemon stamps its pid, and if that
/// process is provably gone (ESRCH) the file's running/pipeline claims are
/// overridden to false: a SIGKILLed daemon can't strand a running:true file.
func readStatus() -> Status? {
    guard let data = try? Data(contentsOf: statusURL),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var running = obj["running"] as? Bool ?? false
    // Old files predate "pipeline"; assume it followed running to avoid false alarms.
    var pipeline = obj["pipeline"] as? Bool ?? running
    let pid = (obj["pid"] as? NSNumber)?.int32Value ?? 0
    if running, pid > 0, kill(pid, 0) == -1, errno == ESRCH {
        running = false
        pipeline = false
    }
    return Status(gain: clampGain((obj["gain"] as? NSNumber)?.intValue ?? 100),
                  muted: obj["muted"] as? Bool ?? false,
                  running: running,
                  pipeline: pipeline,
                  device: obj["device"] as? String ?? "",
                  reason: obj["reason"] as? String ?? "",
                  version: obj["version"] as? String ?? "",
                  exe: obj["exe"] as? String ?? "",
                  pid: pid)
}

// MARK: - writing

/// Why a control-contract operation refused to run.
enum ControlFileError: LocalizedError {
    /// control.json exists but is not readable JSON. Writing over it would destroy the
    /// user's level and mute state, so the write is refused instead.
    case malformedControl(URL)

    var errorDescription: String? {
        switch self {
        case .malformedControl(let url):
            return "\(url.path) exists but is not readable JSON; refusing to overwrite it "
                 + "(fix or delete the file, then retry)"
        }
    }
}

/// Atomic write: unique temp file in the same directory (thus same filesystem), then rename(2),
/// which atomically replaces the destination on APFS/HFS+. A reader sees either the old or the
/// new complete file, never a partial one; concurrent writers interleave but never tear it.
func atomicWrite(_ data: Data, to url: URL) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp")
    do {
        try data.write(to: tmp)
        // Owner-only before the rename, so the published file is never world-readable.
        guard chmod(tmp.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Flush the bytes before the rename: without this a power loss can publish the new
        // name with empty contents, and the next frontend write would see a malformed file.
        let fd = open(tmp.path, O_WRONLY)
        if fd >= 0 { fsync(fd); close(fd) }
    } catch {
        try? FileManager.default.removeItem(at: tmp)  // partial write (e.g. disk full)
        throw error
    }
    guard rename(tmp.path, url.path) == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        try? FileManager.default.removeItem(at: tmp)
        throw POSIXError(code)
    }
}

/// The control.json writer. Emits exactly `{"gain":…,"muted":…}` (sorted keys): the shape the
/// contract tests pin. Frontends call it through ControlOps, which holds control.lock around
/// the read-modify-write so concurrent writers don't lose each other's updates.
func writeControl(_ c: Control) throws {
    let obj: [String: Any] = ["gain": clampGain(c.gain), "muted": c.muted]
    let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    try atomicWrite(data, to: controlURL)
}

/// Hold an exclusive cross-process lock around a control.json read-modify-write,
/// so overlapping writers (the daemon's publishGain, the CLI, and the menu-bar
/// app) don't lose each other's updates. The atomic rename stops a torn file
/// but not a lost update: a gain set between another writer's read and its
/// rename would be silently dropped without this. Mirrors the brightness lock.
/// Fail-open: proceed unlocked if the lock can't be opened, or is still held
/// after about half a second.
func withControlLock<T>(_ body: () throws -> T) rethrows -> T {
    try? ensureConfigDir()
    let fd = open(controlLockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return try body() }
    defer { close(fd) }   // closing releases the flock; the kernel also drops it on exit
    // Bounded wait: holders are short read-modify-writes, but one stopped mid-write
    // (SIGSTOP, a debugger) must not freeze the daemon's engine queue forever.
    var isLocked = false
    for _ in 0..<100 {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { isLocked = true; break }
        usleep(5_000)
    }
    // Say so, because this write can now undo another writer's (DECISIONS.md).
    if !isLocked {
        FileHandle.standardError.write(Data("keydial: control.lock still held after 0.5 s, writing control.json without it\n".utf8))
    }
    return try body()
}

/// Read-modify-write operations shared by the CLI and the menu-bar app.
/// Semantics: clamp 0-100, nudge also un-mutes.
enum ControlOps {
    /// Current master for DISPLAY: file contents if valid, defaults {100, unmuted} otherwise.
    /// Never the base of a write (see `currentForWrite()`).
    static func current() -> Control {
        readControl(previous: Control(gain: 100, muted: false)) ?? Control(gain: 100, muted: false)
    }

    /// The master as it is on disk, as the base of a WRITE.
    ///
    /// A MISSING file is "first run" and yields the defaults. An existing but unreadable or
    /// malformed file is an ERROR: falling back to the defaults here would write them back
    /// and silently reset the master to 100% and un-mute it. The daemon keeps its own
    /// last-good copy (ControlWatcher / publishGain pass `previous`), so a frontend must
    /// refuse rather than invent a state it never read.
    static func currentForWrite() throws -> Control {
        guard FileManager.default.fileExists(atPath: controlURL.path) else {
            return Control(gain: 100, muted: false)
        }
        guard let c = readControl(previous: Control(gain: 100, muted: false)) else {
            throw ControlFileError.malformedControl(controlURL)
        }
        return c
    }

    /// gain += delta, clamped, and un-mute (nudging implies you want to hear it).
    /// delta itself is clamped to ±100 first so extreme values can't overflow Int.
    @discardableResult
    static func nudge(_ delta: Int) throws -> Control {
        try withControlLock {
            var c = try currentForWrite()
            c.gain = clampGain(c.gain + min(100, max(-100, delta)))
            c.muted = false
            try writeControl(c)
            return c
        }
    }

    @discardableResult
    static func toggleMute() throws -> Control {
        try withControlLock {
            var c = try currentForWrite()
            c.muted.toggle()
            try writeControl(c)
            return c
        }
    }

    @discardableResult
    static func setMuted(_ isMuted: Bool) throws -> Control {
        try withControlLock {
            var c = try currentForWrite()
            c.muted = isMuted
            try writeControl(c)
            return c
        }
    }

    @discardableResult
    static func set(gain: Int) throws -> Control {
        try withControlLock {
            var c = try currentForWrite()
            c.gain = clampGain(gain)
            try writeControl(c)
            return c
        }
    }
}

/// Hold brightness.lock around a DDC read-modify-write, with the SAME bounded wait as
/// control.lock: a holder stopped mid-write (SIGSTOP, a debugger) must not freeze the
/// menu-bar brightness queue or a `keydial brightness` invocation forever. Concurrent I2C
/// to one chip corrupts the DDC transaction, so the lock is still taken whenever it is free.
/// Fail-open: proceed unlocked if the lock can't be opened, or is still held after ~0.5 s.
func withBrightnessLock<T>(_ body: () throws -> T) rethrows -> T {
    try? ensureConfigDir()
    let fd = open(brightnessLockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return try body() }
    defer { close(fd) }   // closing releases the flock; the kernel also drops it on exit
    var isLocked = false
    for _ in 0..<100 {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { isLocked = true; break }
        usleep(5_000)
    }
    if !isLocked {
        FileHandle.standardError.write(Data("keydial: brightness.lock still held after 0.5 s, writing brightness without it\n".utf8))
    }
    return try body()
}

/// NON-blocking brightness.lock: nil when another process already holds it, so a held
/// (autorepeated) key that spawns one process per repeat skips the redundant step instead
/// of piling blocked processes behind a slow DDC write. Fail-open when the lock file
/// itself cannot be opened: the caller then proceeds unlocked, exactly like withBrightnessLock.
func tryWithBrightnessLock<T>(_ body: () -> T) -> T? {
    try? ensureConfigDir()
    let fd = open(brightnessLockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return body() }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
    return body()
}

/// The last external-display brightness percent either frontend applied, or nil when
/// nothing has written it yet or the file is unreadable/malformed. Clamped to 0-100, so a
/// hand-edited file can never seed a step outside the range.
func readBrightnessPercent() -> Int? {
    guard let data = try? Data(contentsOf: brightnessURL),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let n = obj["percent"] as? NSNumber else { return nil }
    return clampGain(n.intValue)
}

/// Publish the external-display level both frontends step from. Same atomic write as every
/// other ~/.config/keydial file; callers hold brightness.lock around read-modify-write.
func writeBrightnessPercent(_ percent: Int) {
    let data = (try? JSONSerialization.data(
        withJSONObject: ["percent": clampGain(percent)], options: [.sortedKeys])) ?? Data()
    try? atomicWrite(data, to: brightnessURL)
}

// MARK: - CLI argument helpers (pure, so scripts/test.sh can table-test them)

/// A CLI step or level: an integer in 0-100, or nil (the caller prints usage).
func parsePercent(_ s: String) -> Int? {
    guard let n = Int(s), (0...100).contains(n) else { return nil }
    return n
}

enum MuteAction: Equatable {
    case toggle
    case set(Bool)
}

func parseMuteAction(_ args: [String]) -> MuteAction? {
    switch args {
    case []: return .toggle
    case ["on"]: return .set(true)
    case ["off"]: return .set(false)
    default: return nil
    }
}

/// Strip C0/DEL/C1 control characters from anything printed to a terminal or a menu:
/// device and process names come from the HAL / NSRunningApplication and are not trusted.
/// Tab survives: it is whitespace, not a control sequence, and callers use it as a separator.
func sanitizeForOutput(_ s: String) -> String {
    String(s.unicodeScalars.filter { scalar in
        let v = scalar.value
        return !((v < 0x20 && v != 0x09) || v == 0x7F || (v >= 0x80 && v <= 0x9F))
    })
}