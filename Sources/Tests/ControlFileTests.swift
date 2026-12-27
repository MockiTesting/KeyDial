// ControlFileTests.swift: contract regression tests for the KeyDial control contract.
//
// ControlFile.swift is the one file linked into BOTH the daemon and the menu-bar app, and
// it encodes the invariants BUILD.md calls non-negotiable: atomic writes, lenient parsing,
// clamping, refusing to overwrite a malformed control.json, and telling the truth about a
// dead daemon. Nothing enforced any of them until this file existed. It is pure Foundation
// file+JSON with no Core Audio, so it needs no audio hardware and no TCC grants: plain
// `swiftc` is enough (see scripts/test.sh).
//
// Deliberately no XCTest and no SPM: this repo has no Package.swift and builds everything
// with a bare swiftc line (build.sh), so a hand-rolled assert runner keeps the toolchain
// exactly as small as it already is.

import Foundation

// MARK: - the assert runner

private var failures: [String] = []
private var checks = 0

private func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1
    guard !ok else { return }
    let d = detail()
    failures.append(d.isEmpty ? label : "\(label): \(d)")
}

/// Optional on both sides so a test can assert straight against a `readControl(...)?.x`
/// without unwrapping first; a nil where a value was expected simply fails the check.
private func checkEqual<T: Equatable>(_ label: String, _ got: T?, _ want: T?) {
    check(label, got == want, "got \(String(describing: got)), want \(String(describing: want))")
}

/// Run `body` with stderr sent to a pipe and return what it wrote. Only for short output:
/// the pipe is read after `body` returns, so more than its buffer would block.
private func capturingStderr(_ body: () -> Void) -> String {
    let pipe = Pipe()
    let saved = dup(STDERR_FILENO)
    dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
    body()
    dup2(saved, STDERR_FILENO)
    close(saved)
    try? pipe.fileHandleForWriting.close()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

private func refuse(_ message: String) -> Never {
    FileHandle.standardError.write(Data("REFUSING TO RUN: \(message)\n".utf8))
    exit(2)  // scripts/test.sh checks for exactly this code to prove the guard works
}

// MARK: - safety: never touch a real ~/.config/keydial

/// These tests WRITE control.json and status.json, so running them against a real home
/// would overwrite the developer's live volume settings.
///
/// The override must be CFFIXED_USER_HOME, not HOME. `configDir` (ControlFile.swift) comes
/// from `homeDirectoryForCurrentUser`, which asks OS directory services and ignores $HOME
/// entirely: a HOME override looks like it works and silently does nothing. It also has to
/// be in the environment before this process starts: `configDir` is a lazily initialised
/// global, so anything that reads it ahead of a setenv() freezes the real path.
private func requireSandboxedHome() {
    guard let sandbox = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
          !sandbox.isEmpty else {
        refuse("CFFIXED_USER_HOME is not set, so these tests would write \(configDir.path). "
             + "Run them via scripts/test.sh, which points that at a throwaway directory.")
    }
    // Resolve symlinks on BOTH sides before comparing: /tmp and /var are symlinks into
    // /private, and CoreFoundation hands back the un-prefixed form, so comparing the raw
    // strings reports a false mismatch for a perfectly good sandbox.
    let root = URL(fileURLWithPath: sandbox).resolvingSymlinksInPath().path
    let actual = configDir.resolvingSymlinksInPath().path
    guard actual.hasPrefix(root + "/") else {
        refuse("config dir \(actual) is outside the sandbox \(root).")
    }
}

// MARK: - fixtures

/// Put an exact byte string on disk. Deliberately a plain write rather than atomicWrite:
/// these tests arrange raw and sometimes malformed input that atomicWrite could never emit.
private func writeRaw(_ text: String, to url: URL) {
    try! FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

private func removeFixtures() {
    try? FileManager.default.removeItem(at: controlURL)
    try? FileManager.default.removeItem(at: statusURL)
    try? FileManager.default.removeItem(at: brightnessURL)
}

/// A pid that is provably gone: run /usr/bin/true and wait for it to be reaped. readStatus's
/// ESRCH branch needs a genuinely dead pid: a made-up number could hit a live process and
/// make the test pass or fail for the wrong reason.
private func deadPID() -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try! p.run()
    p.waitUntilExit()
    return Int(p.processIdentifier)
}

// MARK: - clamping and multipliers

private func testClampGain() {
    checkEqual("clamp -1 to 0", clampGain(-1), 0)
    checkEqual("clamp 0 stays", clampGain(0), 0)
    checkEqual("clamp 100 stays", clampGain(100), 100)
    checkEqual("clamp 101 to 100", clampGain(101), 100)
    checkEqual("clamp Int.min", clampGain(Int.min), 0)
    checkEqual("clamp Int.max", clampGain(Int.max), 100)
}

private func testMultiplier() {
    // A mute must be a hard zero, not a small gain: anything else leaks audio.
    checkEqual("muted master is silent", Control(gain: 100, muted: true).multiplier, 0)
    checkEqual("full level is unity", Control(gain: 100, muted: false).multiplier, 1)
    checkEqual("level 0 is silent", Control(gain: 0, muted: false).multiplier, 0)
    // 0.5 dB per point: level 50 is -25 dB.
    let minus25dB = powf(10, -25 / 20)
    check("unmuted master follows the curve", abs(Control(gain: 50, muted: false).multiplier - minus25dB) < 1e-6)

    // Every 6-point key press is the same 3 dB step anywhere on the scale, and the curve
    // only ever rises. Compared with a tolerance: these are floats.
    var rises = true, evenSteps = true
    for g in 1...100 {
        if loudnessMultiplier(g) <= loudnessMultiplier(g - 1) { rises = false }
        if g >= 7 {
            let stepDB = 20 * log10(loudnessMultiplier(g) / loudnessMultiplier(g - 6))
            if abs(stepDB - 3) > 1e-3 { evenSteps = false }
        }
    }
    check("louder level is always louder", rises)
    check("every 6-point press is 3 dB", evenSteps)
    checkEqual("out-of-range level clamps", loudnessMultiplier(250), 1)
}

// MARK: - writeControl

private func testWriteControlShape() {
    removeFixtures()
    try! writeControl(Control(gain: 55, muted: true))
    checkEqual("control.json carries exactly gain and muted",
               try? String(contentsOf: controlURL, encoding: .utf8),
               #"{"gain":55,"muted":true}"#)

    // sortedKeys is what makes the file byte-stable for a given Control, which is what
    // lets callers compare two serialisations to detect "nothing actually changed".
    try! writeControl(Control(gain: 10, muted: false))
    checkEqual("keys sorted",
               try? String(contentsOf: controlURL, encoding: .utf8),
               #"{"gain":10,"muted":false}"#)

    // Clamping happens on the way out too, not only on the way in.
    try! writeControl(Control(gain: 900, muted: false))
    let clamped = ControlOps.current()
    checkEqual("write clamps master gain", clamped.gain, 100)
}

// MARK: - readControl leniency

private func testReadControlLeniency() {
    let previous = Control(gain: 42, muted: true)

    writeRaw(#"{"gain":70,"muted":false}"#, to: controlURL)
    let full = readControl(previous: previous)
    checkEqual("gain read", full?.gain, 70)
    check("mute read", full?.muted == false)

    // A file with one key missing keeps the caller's last-good value for it.
    writeRaw(#"{"gain":70}"#, to: controlURL)
    let partial = readControl(previous: previous)
    checkEqual("missing mute keeps previous", partial?.muted, true)

    // Out-of-range gains from a hand-edited or corrupt file are clamped on read.
    writeRaw(#"{"gain":999,"muted":false}"#, to: controlURL)
    checkEqual("master gain clamped on read", readControl(previous: previous)?.gain, 100)

    // Unknown keys (e.g. a leftover map from an older build) are ignored, never fatal.
    writeRaw(#"{"gain":30,"muted":true,"apps":{"x":{"gain":5}}}"#, to: controlURL)
    let legacy = readControl(previous: previous)
    checkEqual("leftover apps map is ignored", legacy?.gain, 30)
    checkEqual("leftover apps map keeps muted", legacy?.muted, true)

    // The daemon polls every 100 ms and can catch a file mid-write, so unparseable input
    // must return nil (caller keeps its last good value) rather than reset the volume.
    writeRaw(#"{"gain":70,"mut"#, to: controlURL)
    check("truncated JSON returns nil", readControl(previous: previous) == nil)
    writeRaw("", to: controlURL)
    check("empty file returns nil", readControl(previous: previous) == nil)
    writeRaw("[1,2,3]", to: controlURL)
    check("non-object JSON returns nil", readControl(previous: previous) == nil)
    removeFixtures()
    check("missing file returns nil", readControl(previous: previous) == nil)

    // …and the fallback that leniency exists to protect: defaults, never a crash.
    checkEqual("current() falls back to defaults", ControlOps.current(), Control(gain: 100, muted: false))
}

// MARK: - ControlOps

private func testNudge() {
    removeFixtures()
    // Nudging implies "I want to hear this", so it must also clear mute.
    try! writeControl(Control(gain: 40, muted: true))
    let up = try! ControlOps.nudge(6)
    checkEqual("nudge adds the delta", up.gain, 46)
    check("nudge un-mutes", up.muted == false)

    // The delta is clamped to ±100 before it is added, so a wild value can never overflow
    // Int on its way into clampGain.
    try! writeControl(Control(gain: 50, muted: false))
    checkEqual("huge positive delta saturates", try! ControlOps.nudge(Int.max).gain, 100)
    try! writeControl(Control(gain: 50, muted: false))
    checkEqual("huge negative delta saturates", try! ControlOps.nudge(Int.min).gain, 0)
}

/// An explicit mute must be idempotent: setMuted(true) twice must not toggle back, and must
/// leave the gain alone. Applied status can lag behind a command, so writers use the file.
private func testExplicitMute() {
    removeFixtures()
    let initial = Control(gain: 42, muted: false)
    try! writeControl(initial)
    writeRaw(#"{"gain":90,"muted":true,"running":false}"#, to: statusURL)
    for isMuted in [true, true, false, false] {
        let result = try! ControlOps.setMuted(isMuted)
        var expected = initial
        expected.muted = isMuted
        checkEqual("explicit master mute preserves gain", result, expected)
        checkEqual("repeated master mute persists the requested state", ControlOps.current(), expected)
    }
    check("bare master mute still toggles on", try! ControlOps.toggleMute().muted)
    check("bare master mute still toggles off", try! ControlOps.toggleMute().muted == false)
}

private func testParseMuteAction() {
    checkEqual("bare mute keeps toggle semantics", parseMuteAction([]), .toggle)
    checkEqual("mute on means muted", parseMuteAction(["on"]), .set(true))
    checkEqual("mute off means unmuted", parseMuteAction(["off"]), .set(false))
    for args in [[""], ["true"], ["ON"], ["on", "off"], ["off", "extra"]] {
        checkEqual("invalid mute arguments are rejected: \(args)", parseMuteAction(args), nil)
    }
}

// MARK: - malformed control.json must never be overwritten

/// A malformed control.json must never be overwritten with the defaults: that would reset
/// the master to 100% and un-mute it. A MISSING file is still "first run" and may be created
/// by the first write.
private func testMalformedControlRefusesWrite() {
    removeFixtures()
    writeRaw(#"{"gain":40,"muted":true}"#, to: controlURL)
    checkEqual("a good file is the base of a write", try! ControlOps.currentForWrite().gain, 40)

    writeRaw("{ this is not json", to: controlURL)
    let before = try! Data(contentsOf: controlURL)
    check("currentForWrite throws on a malformed file", (try? ControlOps.currentForWrite()) == nil)
    check("nudge refuses a malformed file", (try? ControlOps.nudge(5)) == nil)
    check("set refuses a malformed file", (try? ControlOps.set(gain: 10)) == nil)
    check("toggleMute refuses a malformed file", (try? ControlOps.toggleMute()) == nil)
    check("setMuted refuses a malformed file", (try? ControlOps.setMuted(true)) == nil)
    check("a refused write leaves the file byte-identical", (try! Data(contentsOf: controlURL)) == before)
    // Display still works (it just must never be written back).
    checkEqual("display falls back to defaults", ControlOps.current().gain, 100)

    removeFixtures()
    checkEqual("a missing file yields defaults", try! ControlOps.currentForWrite().gain, 100)
    _ = try! ControlOps.set(gain: 20)
    checkEqual("the first write creates the file", ControlOps.current().gain, 20)
}

// MARK: - readStatus

/// A SIGKILLed daemon leaves a stale `running:true` file behind. readStatus stamps and
/// checks the pid so a dead daemon can never keep claiming it is running.
private func testReadStatusDeadDaemon() {
    let dead = deadPID()
    writeRaw(#"""
    {"gain":80,"muted":false,"running":true,"pipeline":true,"device":"Scarlett","pid":\#(dead)}
    """#, to: statusURL)
    let s = readStatus()
    check("dead daemon forces running false", s?.running == false)
    checkEqual("dead daemon still reports device", s?.device, "Scarlett")
    check("dead daemon forces pipeline false", s?.pipeline == false)
    checkEqual("dead daemon still reports gain", s?.gain, 80)
}

/// The test process's own pid is guaranteed alive, so this is the healthy-daemon case.
private func testReadStatusLiveDaemon() {
    let me = getpid()
    writeRaw(#"""
    {"gain":70,"muted":true,"running":true,"pipeline":true,"device":"Scarlett","pid":\#(me),
     "version":"1.0.0 (abc1234)","exe":"/x/keydial-helper"}
    """#, to: statusURL)
    let s = readStatus()
    check("live daemon stays running", s?.running == true)
    check("live daemon keeps pipeline", s?.pipeline == true)
    check("live daemon reports muted", s?.muted == true)
    checkEqual("live daemon reports device", s?.device, "Scarlett")
    checkEqual("version is parsed", s?.version, "1.0.0 (abc1234)")
    checkEqual("exe is parsed", s?.exe, "/x/keydial-helper")
    checkEqual("pid is parsed", s?.pid, me)

    // An old daemon writes no pipeline key; with a live pid it must not read as broken.
    writeRaw(#"{"running":true,"pid":\#(me)}"#, to: statusURL)
    check("missing pipeline follows a live running", readStatus()?.pipeline == true)
    checkEqual("missing version defaults empty", readStatus()?.version, "")
    removeFixtures()
}

private func testReadStatusDefaults() {
    // Old files predate `pipeline`; it follows running so an upgrade raises no false alarm.
    writeRaw(#"{"gain":30,"muted":false,"running":false,"device":"X"}"#, to: statusURL)
    check("missing pipeline follows running", readStatus()?.pipeline == false)

    removeFixtures()
    check("missing status returns nil", readStatus() == nil)
}

/// `reason` drives the menu-bar's "why capture is broken" message, so the parser must
/// surface it. running:false skips the liveness probe, leaving reason parsed as written.
private func testReadStatusReason() {
    writeRaw(#"{"running":false,"pipeline":false,"reason":"no-device","device":"X"}"#, to: statusURL)
    checkEqual("reason is parsed", readStatus()?.reason, "no-device")
    writeRaw(#"{"running":false}"#, to: statusURL)
    checkEqual("missing reason defaults empty", readStatus()?.reason, "")
    removeFixtures()
}

// MARK: - atomicWrite

private func testAtomicWriteLeavesNoResidue() {
    removeFixtures()
    let target = configDir.appendingPathComponent("atomic-probe.json")
    let payload = Data(#"{"hello":"world"}"#.utf8)
    try! atomicWrite(payload, to: target)
    checkEqual("atomic write lands the exact bytes", try? Data(contentsOf: target), payload)

    // The temp file is .<name>.<pid>.<uuid>.tmp in the same directory. After a successful
    // rename none may survive, or a daemon writing every 100 ms slowly fills the config dir.
    let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: configDir.path)) ?? [])
        .filter { $0.hasSuffix(".tmp") }
    check("no .tmp residue after a successful write", leftovers.isEmpty, "found \(leftovers)")

    // Overwriting must replace the file wholesale: a shorter payload must not leave the
    // tail of the longer one behind, which is the classic in-place-truncate bug.
    let inodeBefore = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.systemFileNumber] as? Int
    let shorter = Data(#"{"a":1}"#.utf8)
    try! atomicWrite(shorter, to: target)
    checkEqual("atomic overwrite replaces, never appends", try? Data(contentsOf: target), shorter)
    // rename(2) installs a new inode; an in-place write would keep the old one.
    let inodeAfter = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.systemFileNumber] as? Int
    check("atomic overwrite goes through a rename", inodeBefore != nil && inodeBefore != inodeAfter,
          "inode \(String(describing: inodeBefore)) -> \(String(describing: inodeAfter))")
    // The config files carry listening history, so they are owner-only.
    let mode = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int
    checkEqual("atomic write leaves the file owner-only", mode, 0o600)

    try? FileManager.default.removeItem(at: target)
}

private func testParsePercent() {
    checkEqual("percent 0", parsePercent("0"), 0)
    checkEqual("percent 100", parsePercent("100"), 100)
    check("percent 101 refused", parsePercent("101") == nil)
    check("percent -1 refused", parsePercent("-1") == nil)
    check("percent text refused", parsePercent("loud") == nil)
}

// MARK: - render-stall watchdog (StallMath.swift)

private func testStallVerdict() {
    func verdict(ticks: UInt64, last: UInt64, quietSince: TimeInterval, now: TimeInterval,
                 active: Bool = true, pausedUntil: TimeInterval = 0) -> StallVerdict {
        stallVerdict(ticks: ticks, lastTicks: last, quietSince: quietSince, now: now,
                     anyAppActive: active, pausedUntil: pausedUntil, steadyWindow: 15, startupWindow: 60)
    }
    checkEqual("moving heartbeat re-arms", verdict(ticks: 5, last: 4, quietSince: 0, now: 100), .progressing)
    checkEqual("idle never counts", verdict(ticks: 5, last: 5, quietSince: 0, now: 100, active: false), .progressing)
    checkEqual("quiet under the window waits", verdict(ticks: 5, last: 5, quietSince: 100, now: 114), .waiting)
    checkEqual("quiet for the window stalls", verdict(ticks: 5, last: 5, quietSince: 100, now: 115),
               .stalled(window: 15))
    checkEqual("never-rendered gets the startup window", verdict(ticks: 0, last: 0, quietSince: 100, now: 159),
               .waiting)
    checkEqual("never-rendered still stalls", verdict(ticks: 0, last: 0, quietSince: 100, now: 160),
               .stalled(window: 60))
    // Just after a sleep (DarkWake) the output does not run, so nothing may count yet.
    checkEqual("paused after sleep", verdict(ticks: 0, last: 0, quietSince: 100, now: 160, pausedUntil: 190),
               .progressing)
    checkEqual("pause ends", verdict(ticks: 5, last: 5, quietSince: 190, now: 205, pausedUntil: 190),
               .stalled(window: 15))

    checkEqual("no sleep when both clocks agree", sleptSeconds(wallDelta: 2, uptimeDelta: 2), 0)
    checkEqual("clock jitter is not sleep", sleptSeconds(wallDelta: 6, uptimeDelta: 2), 0)
    checkEqual("a wall-clock jump past uptime is sleep", sleptSeconds(wallDelta: 902, uptimeDelta: 2), 900)

    checkEqual("first stall rebuild uses the grace", stallRebuildWait(lastRebuild: nil, now: 1000, grace: 2, cooldown: 300), 2)
    checkEqual("a recent rebuild stretches to the cooldown",
               stallRebuildWait(lastRebuild: 1000, now: 1100, grace: 2, cooldown: 300), 200)
    checkEqual("an old rebuild falls back to the grace",
               stallRebuildWait(lastRebuild: 1000, now: 2000, grace: 2, cooldown: 300), 2)
}

// MARK: - per-output level memory (DeviceLevels.swift)

private func testDeviceLevels() {
    // A daemon start (no previous build) never overrides the level control.json holds.
    let start = planDeviceSwitch(previousUID: nil, previousIsFixed: false, newUID: "scarlett", newIsFixed: true,
                                 currentGain: 34, levels: ["scarlett": 80])
    checkEqual("daemon start restores nothing", start, DeviceSwitchPlan(levels: ["scarlett": 80], applyGain: nil))

    // Speakers (own volume) to the Scarlett: nothing stored for the speakers, Scarlett restored.
    let toDac = planDeviceSwitch(previousUID: "speakers", previousIsFixed: false, newUID: "scarlett", newIsFixed: true,
                                 currentGain: 34, levels: ["scarlett": 80])
    checkEqual("switch to a fixed output restores its level", toDac,
               DeviceSwitchPlan(levels: ["scarlett": 80], applyGain: 80))

    // Leaving the Scarlett remembers where it was; the speakers keep their own hardware level.
    let away = planDeviceSwitch(previousUID: "scarlett", previousIsFixed: true, newUID: "speakers", newIsFixed: false,
                                currentGain: 55, levels: ["scarlett": 80])
    checkEqual("leaving a fixed output remembers it", away, DeviceSwitchPlan(levels: ["scarlett": 55], applyGain: nil))

    let unknown = planDeviceSwitch(previousUID: "speakers", previousIsFixed: false, newUID: "dac2", newIsFixed: true,
                                   currentGain: 40, levels: [:])
    checkEqual("a new fixed output inherits the current level", unknown, DeviceSwitchPlan(levels: [:], applyGain: nil))
    let same = planDeviceSwitch(previousUID: "scarlett", previousIsFixed: true, newUID: "scarlett", newIsFixed: true,
                                currentGain: 40, levels: ["scarlett": 80])
    checkEqual("a rebuild on the same output changes nothing", same, DeviceSwitchPlan(levels: ["scarlett": 80], applyGain: nil))

    try! writeDeviceLevels(["scarlett": 250, "dac": 30])
    checkEqual("device levels round-trip clamped", readDeviceLevels(), ["scarlett": 100, "dac": 30])
    writeRaw(#"{"good":{"gain":20},"bad":"x","":{"gain":5}}"#, to: deviceLevelsURL)
    checkEqual("device levels parse leniently", readDeviceLevels(), ["good": 20])
    writeRaw("not json", to: deviceLevelsURL)
    checkEqual("malformed device levels read as empty", readDeviceLevels(), [String: Int]())
    try? FileManager.default.removeItem(at: deviceLevelsURL)
}

// MARK: - waiting daemon gives up (Takeover.swift)

private func testWaiterGiveUp() {
    let a = ExecutableStamp(inode: 7, modified: 100)
    checkEqual("same binary and parent keeps waiting",
               waiterGiveUpReason(startStamp: a, nowStamp: a, startParent: 900, nowParent: 900), nil)
    checkEqual("a rebuilt binary gives up",
               waiterGiveUpReason(startStamp: a, nowStamp: ExecutableStamp(inode: 8, modified: 100),
                                  startParent: 900, nowParent: 900), "its binary changed on disk")
    checkEqual("a re-signed binary gives up",
               waiterGiveUpReason(startStamp: a, nowStamp: ExecutableStamp(inode: 7, modified: 101),
                                  startParent: 900, nowParent: 900), "its binary changed on disk")
    checkEqual("a deleted binary gives up",
               waiterGiveUpReason(startStamp: a, nowStamp: nil, startParent: 900, nowParent: 900),
               "its binary changed on disk")
    checkEqual("a dead parent gives up",
               waiterGiveUpReason(startStamp: a, nowStamp: a, startParent: 900, nowParent: 1),
               "its parent (pid 900) is gone")
    checkEqual("a launchd waiter ignores its parent",
               waiterGiveUpReason(startStamp: a, nowStamp: a, startParent: 1, nowParent: 1), nil)
    checkEqual("an unreadable start binary only checks the parent",
               waiterGiveUpReason(startStamp: nil, nowStamp: nil, startParent: 900, nowParent: 900), nil)

    // The stamp must change when a file is replaced the way build.sh does it.
    let url = configDir.appendingPathComponent("stamp-probe")
    writeRaw("one", to: url)
    let before = executableStamp(atPath: url.path)
    check("a present file has a stamp", before != nil)
    try? FileManager.default.removeItem(at: url)
    writeRaw("two", to: url)
    check("a replaced file has a new stamp", executableStamp(atPath: url.path) != before)
    try? FileManager.default.removeItem(at: url)
    checkEqual("a missing file has no stamp", executableStamp(atPath: url.path), nil)
}

private func testSanitizeForOutput() {
    checkEqual("plain text is untouched", sanitizeForOutput("Spotify"), "Spotify")
    checkEqual("tabs survive", sanitizeForOutput("a\tb"), "a\tb")
    checkEqual("ANSI escapes are stripped", sanitizeForOutput("\u{1B}[31mred\u{1B}[0m"), "[31mred[0m")
    checkEqual("C1 controls are stripped", sanitizeForOutput("a\u{9B}31mb"), "a31mb")
    checkEqual("DEL is stripped", sanitizeForOutput("a\u{7F}b"), "ab")
    checkEqual("unicode names survive", sanitizeForOutput("音乐"), "音乐")
}

// MARK: - control.lock

/// Guards the lost-update fix: every read-modify-write must really hold control.lock.
/// flock locks belong to an open file description, so a second open() in this same
/// process contends like another process would.
private func testControlLockIsHeld() {
    let lockPath = controlLockURL.path
    var heldInside = false
    withControlLock {
        let fd = open(lockPath, O_RDWR)
        defer { close(fd) }
        heldInside = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK
    }
    check("withControlLock holds control.lock", heldInside)

    let after = open(lockPath, O_RDWR)
    check("control.lock is released afterwards", after >= 0 && flock(after, LOCK_EX | LOCK_NB) == 0)

    // A holder that never lets go (a stopped process) must not block the caller forever.
    // Its stderr warning is captured, so it is checked here instead of cluttering the run.
    var ran = false
    let warning = capturingStderr { withControlLock { ran = true } }
    check("withControlLock proceeds after a bounded wait", ran)
    check("withControlLock warns when it writes unlocked", warning.contains("control.lock still held"), warning)
    close(after)
}

/// brightness.json is the shared external-display level: the CLI publishes every apply and
/// the menu-bar app reads it back when the menu opens. A missing or malformed file must
/// read as "unknown" (nil) rather than as a value, and a hand-edited out-of-range number
/// must be clamped, never trusted.
private func testBrightnessContract() {
    removeFixtures()
    check("missing brightness.json reads as nil", readBrightnessPercent() == nil)

    writeBrightnessPercent(42)
    checkEqual("brightness round-trips", readBrightnessPercent(), 42)
    let raw = try? Data(contentsOf: brightnessURL)
    checkEqual("brightness.json keeps its one-key shape",
               raw.flatMap { String(data: $0, encoding: .utf8) }, #"{"percent":42}"#)

    writeBrightnessPercent(140)
    checkEqual("a write above 100 clamps", readBrightnessPercent(), 100)
    writeBrightnessPercent(-5)
    checkEqual("a write below 0 clamps", readBrightnessPercent(), 0)

    try! Data("not json".utf8).write(to: brightnessURL)
    check("malformed brightness.json reads as nil", readBrightnessPercent() == nil)
    try! Data(#"{"percent":250}"#.utf8).write(to: brightnessURL)
    checkEqual("an out-of-range file reads clamped", readBrightnessPercent(), 100)
    try! Data(#"{"percent":"50"}"#.utf8).write(to: brightnessURL)
    check("a non-numeric percent reads as nil", readBrightnessPercent() == nil)

    removeFixtures()
}

/// tryWithBrightnessLock is the held-key path: one process per key repeat must skip
/// instead of queueing behind a slow DDC write, and must still run when the lock is free.
private func testBrightnessLockIsHeld() {
    let lockPath = brightnessLockURL.path
    var heldInside = false
    withBrightnessLock {
        let fd = open(lockPath, O_RDWR)
        defer { close(fd) }
        heldInside = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK
    }
    check("withBrightnessLock holds brightness.lock", heldInside)

    let holder = open(lockPath, O_CREAT | O_RDWR, 0o600)
    check("brightness.lock can be taken for the probe",
          holder >= 0 && flock(holder, LOCK_EX | LOCK_NB) == 0)
    var ran = false
    let skipped = tryWithBrightnessLock { () -> Int in ran = true; return 0 }
    check("tryWithBrightnessLock skips while another holder has it", skipped == nil && !ran)
    close(holder)
    checkEqual("tryWithBrightnessLock runs once the lock is free", tryWithBrightnessLock { 7 }, 7)
}

// MARK: - entry point
@main
struct ControlFileTests {
    static func main() {
        requireSandboxedHome()
        // scripts/test.sh probes the guard with this flag, so a broken guard runs no tests.
        if CommandLine.arguments.contains("--guard-only") { exit(0) }

        testClampGain()
        testMultiplier()
        testWriteControlShape()
        testReadControlLeniency()
        testNudge()
        testExplicitMute()
        testParseMuteAction()
        testMalformedControlRefusesWrite()
        testReadStatusDeadDaemon()
        testReadStatusLiveDaemon()
        testReadStatusDefaults()
        testReadStatusReason()
        testAtomicWriteLeavesNoResidue()
        testControlLockIsHeld()
        testBrightnessContract()
        testBrightnessLockIsHeld()
        testParsePercent()
        testStallVerdict()
        testDeviceLevels()
        testWaiterGiveUp()
        testSanitizeForOutput()

        guard failures.isEmpty else {
            FileHandle.standardError.write(Data("FAILED \(failures.count) of \(checks) checks:\n".utf8))
            for f in failures { FileHandle.standardError.write(Data("  x \(f)\n".utf8)) }
            exit(1)
        }
        print("ok: \(checks) contract checks passed")
    }
}
