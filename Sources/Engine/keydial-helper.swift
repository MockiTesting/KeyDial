// keydial-helper.swift: KeyDial system-audio gain daemon + CLI (macOS 14.4+ process taps)
//
// Taps output-producing processes and re-renders them to the current default output device
// (or --device <UID>) through an IOProc that multiplies samples by a software gain. One
// GLOBAL tap covers every app; direct paths are muted (.mutedWhenTapped), so nothing can
// play around the gain.
//
// Control:  ~/.config/keydial/control.json  {"gain","muted"}  polled every 100 ms
// Status:   ~/.config/keydial/status.json   {"gain","muted","running","pipeline","device",
//                                            "pid","reason"?,"version"?,"exe"?}
//           written atomically at startup, on every change, and on shutdown (running:false).
//           Readers must treat the file as running:false once "pid" is gone, or a
//           hard-killed daemon leaves a status claiming it still works.
//
// Fail-open: if this process dies for any reason, coreaudiod destroys the taps + aggregate
// (they are private objects owned by this HAL client) and audio returns to the normal direct
// path. Nothing here may create a state where a crash leaves an app muted.
//
// Build:  ./build.sh is the single source of the build command (source list, frameworks,
//         and the -target that pins the macOS 14.4 floor).
// Usage:  keydial-helper [--device <UID>]      (daemon)
//         keydial-helper up|down|mute|set|get|doctor|brightness   (CLI)
//         The volume verbs write control.json and exit without touching Core Audio; the
//         running daemon applies the change on its next 100 ms poll.
// Debug:  KEYDIAL_METER=1 keydial-helper       (per-second in/out RMS logging)

import Foundation
import CoreAudio
import AudioToolbox
import AppKit
import Darwin   // errno/flock/isatty, and the POSIX sleep the takeover loop uses

// MARK: - logging

private let logTimestamp = ISO8601DateFormatter()

enum LogLevel: String { case info = "INFO", error = "ERROR" }

/// Up to three daemons (app, LaunchAgent, a second app copy) share daemon.log, so every
/// line carries the pid to tie it to its process, and a level so failures can be grepped.
func log(_ msg: String, _ level: LogLevel = .info) {
    let line = "[\(logTimestamp.string(from: Date()))] [pid \(getpid())] \(level.rawValue) \(msg)\n"
    FileHandle.standardError.write(Data(line.utf8))
}

// MARK: - small HAL helpers

func fourCC(_ st: OSStatus) -> String {
    let u = UInt32(bitPattern: st)
    let bytes = [UInt8((u >> 24) & 0xff), UInt8((u >> 16) & 0xff), UInt8((u >> 8) & 0xff), UInt8(u & 0xff)]
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
        return "'\(String(bytes: bytes, encoding: .ascii)!)' (\(st))"
    }
    return "\(st)"
}

func gaddr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func getIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
    var a = gaddr(sel); var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == 0, size > 0 else { return [] }
    var out = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &out) == 0 else { return [] }
    return out
}

func getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = gaddr(sel); var cf: CFString? = nil
    var size = UInt32(MemoryLayout<CFString?>.size)
    let st = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    guard st == 0 else { return nil }
    return cf as String?
}

struct Dev { let id: AudioObjectID; let uid: String; let name: String }

func device(for id: AudioObjectID) -> Dev? {
    guard id != kAudioObjectUnknown, let uid = getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
    return Dev(id: id, uid: uid, name: sanitizeForOutput(getString(id, kAudioObjectPropertyName) ?? uid))
}

func deviceMatching(uid: String) -> Dev? {
    for id in getIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
        if getString(id, kAudioDevicePropertyDeviceUID) == uid { return device(for: id) }
    }
    return nil
}

func defaultOutputDevice() -> Dev? {
    guard let id = getIDs(AudioObjectID(kAudioObjectSystemObject),
                          kAudioHardwarePropertyDefaultOutputDevice).first else { return nil }
    return device(for: id)
}

/// HAL process object for a pid (needed to exclude ourselves from the global tap).
func processObject(forPID pid: pid_t) -> AudioObjectID? {
    var a = gaddr(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var qualifier = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = withUnsafePointer(to: &qualifier) { qp in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                   UInt32(MemoryLayout<pid_t>.size), qp, &size, &obj)
    }
    if st == 0, obj != kAudioObjectUnknown { return obj }
    // Fallback: scan the process object list for our pid.
    for p in getIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
        var pa = gaddr(kAudioProcessPropertyPID); var v: pid_t = 0
        var vs = UInt32(MemoryLayout<pid_t>.size)
        if AudioObjectGetPropertyData(p, &pa, 0, nil, &vs, &v) == 0, v == pid { return p }
    }
    return nil
}

/// Whether ANY other process is producing output right now, asked of the HAL on
/// demand (no listeners, no roster kept in memory). The stall watchdog calls it
/// once per sample: with nothing playing, no IO callbacks are expected, so a quiet
/// pipeline must not be mistaken for a wedged one.
func anyProcessIsProducingOutput() -> Bool {
    let me = getpid()
    for obj in getIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
        var runningAddr = gaddr(kAudioProcessPropertyIsRunningOutput)
        var running: UInt32 = 0
        var rs = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &runningAddr, 0, nil, &rs, &running) == 0,
              running != 0 else { continue }
        var pidAddr = gaddr(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var ps = UInt32(MemoryLayout<pid_t>.size)
        if AudioObjectGetPropertyData(obj, &pidAddr, 0, nil, &ps, &pid) == 0, pid == me { continue }
        return true
    }
    return false
}

// MARK: - status file (the shared control/status contract lives in ControlFile.swift)

/// Where this binary runs from, so doctor can tell the app's daemon from a repo copy.
let executablePath = Bundle.main.executablePath ?? CommandLine.arguments[0]

/// Serialize the status contract: byte-stable via sortedKeys so the publisher can
/// dedup identical states with a plain Data compare.
func statusData(_ c: Control, running: Bool, pipeline: Bool, device: String,
                reason: String) -> Data? {
    var obj: [String: Any] = ["gain": c.gain, "muted": c.muted, "running": running,
                              "pipeline": pipeline, "device": device, "pid": Int(getpid()),
                              "version": keydialVersion, "exe": executablePath]
    if !reason.isEmpty { obj["reason"] = reason }
    return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}

// MARK: - tap -> aggregate -> gain pipeline

/// The per-tap gains, allocated ONCE per pipeline. A tiny class so ARC owns the lifetime:
/// if a Pipeline's initializer throws, releasing this reference frees the buffer exactly
/// once, with no manual bookkeeping and no double free.
final class GainBuffer {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(count: Int, initial: Float) {
        self.count = count
        pointer = UnsafeMutablePointer<Float>.allocate(capacity: max(count, 1))
        pointer.initialize(repeating: initial, count: max(count, 1))
    }

    deinit { pointer.deallocate() }
}

/// One aggregate device, one IOProc, one GLOBAL tap (every output-producing process except
/// ourselves). The aggregate's input ABL is the sub-device's own input streams followed by
/// one buffer per tap, appended in the order of the aggregate's `taps` list — so the tap is
/// the LAST input buffer (proven on real hardware). The shape is logged at the first
/// callback so a real-machine run can confirm it on other devices too.
///
/// REAL-TIME CONTRACT: the IOProc below takes no lock, allocates nothing, does no file IO and
/// never blocks. Gains live in a buffer allocated once at build time and are read as plain
/// word-aligned 32-bit loads (atomic on arm64) while the control loop stores into it.
final class Pipeline {
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)   // global tap
    private(set) var aggID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    /// Readable so the engine's stall watchdog only ever judges a pipeline the
    /// HAL was actually asked to run.
    private(set) var started = false

    /// The master gain. Allocated once, freed when the pipeline goes away, so the render
    /// thread never sees a reallocation.
    private let gains: GainBuffer

    // First-callback ABL shape, captured with plain word stores (the render
    // thread must not allocate, lock, or do IO) and logged later off-thread.
    // `loggedShape` is written on the render thread and read on the engine queue with no
    // synchronisation: a deliberate, benign race. It is diagnostics only — one aligned word,
    // no correctness dependency, and the worst case is logging the shape twice or not at all.
    // Making it atomic would need Synchronization.Atomic (macOS 15+) or a lock, and a lock is
    // exactly what the render thread may not take.
    private var loggedShape = false
    private var shapeInBufs: Int32 = 0, shapeOutBufs: Int32 = 0
    private var shapeTapCh: Int32 = 0, shapeOutCh: Int32 = 0
    private var shapeTapBytes: UInt32 = 0, shapeOutBytes: UInt32 = 0

    /// Render heartbeat: bumped once per IO callback so the engine can tell a
    /// live pipeline from a wedged one. Same lock-free deal as the gains: the IO
    /// thread is the only writer, everyone else only reads, and a word-aligned
    /// 64-bit store is atomic on arm64. Wraps harmlessly: the watchdog only compares samples.
    private var heartbeatCount: UInt64 = 0
    /// Callbacks whose input did not carry one buffer per tap, so they rendered a
    /// degraded mix while the heartbeat still moved. Diagnostics only, read off the render thread.
    private var incompleteCount: UInt64 = 0

    // Optional per-second metering (KEYDIAL_METER=1). Deliberately LOCK-FREE: the contract
    // forbids locks on the render thread, so the reader (engine queue) accepts a torn or
    // lost sample. Diagnostics only.
    private let meterEnabled: Bool
    private var sumIn = 0.0, sumOut = 0.0
    private var meterSamples = 0
    private var callbacks: UInt64 = 0

    /// The global tap's effective multiplier (what the engine used to call `gain`).
    var gain: Float {
        get { gains.pointer[0] }
        set { gains.pointer[0] = newValue }
    }

    init(excludeProcs: [AudioObjectID], outUID: String, gain: Float, meter: Bool) throws {
        self.meterEnabled = meter
        self.gains = GainBuffer(count: 1, initial: gain)
        try buildOutput(excludeProcs: excludeProcs, outUID: outUID)
    }

    /// Build the global tap, the aggregate device, and the IOProc. Cleans up the
    /// HAL objects it creates on failure.
    private func buildOutput(excludeProcs: [AudioObjectID], outUID: String) throws {
        // Global stereo mixdown of every output-producing process except us.
        // New processes are covered automatically.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludeProcs)
        desc.name = "KeyDial tap"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped

        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapErr = AudioHardwareCreateProcessTap(desc, &tap)
        guard tapErr == 0, tap != kAudioObjectUnknown else {
            throw Self.halError(tapErr, "AudioHardwareCreateProcessTap failed")
        }
        tapID = tap
        let tapUID = getString(tapID, kAudioTapPropertyUID) ?? desc.uuid.uuidString

        // Aggregate: real output device as sub-device + the one global tap.
        let tapList: [[String: Any]] = [["uid": tapUID, "drift": true]]
        let aggDesc: [String: Any] = [
            "name": "KeyDial",
            "uid": UUID().uuidString,
            "private": true,
            "master": outUID,
            "subdevices": [["uid": outUID, "drift": false]],
            "taps": tapList,
            "tapautostart": true,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let aggErr = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
        guard aggErr == 0, agg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tap)
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw Self.halError(aggErr, "AudioHardwareCreateAggregateDevice failed")
        }
        aggID = agg

        // unowned(unsafe): a weak capture would do refcount/side-table work in
        // every render callback. Safe because destroy() runs
        // AudioDeviceStop + AudioDeviceDestroyIOProcID before this Pipeline can
        // be released, so no callback can outlive self. The gains pointer is captured as a
        // plain value for the same reason: reading the class property would be refcount work.
        let gainsPtr = gains.pointer
        let io: AudioDeviceIOBlock = { [unowned(unsafe) self] _, inInputData, _, outOutputData, _ in
            // Heartbeat first, before any early return below: what the watchdog
            // needs to know is whether the HAL is still calling us at all.
            self.heartbeatCount = self.heartbeatCount &+ 1

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)

            for ob in outList where ob.mData != nil {
                memset(ob.mData!, 0, Int(ob.mDataByteSize))
            }

            let nIn = inList.count
            guard nIn >= 1, outList.count > 0 else {
                self.incompleteCount = self.incompleteCount &+ 1
                return
            }
            let ob = outList[0]
            guard let dstRaw = ob.mData else { return }
            let dst = dstRaw.assumingMemoryBound(to: Float32.self)
            let outCh = max(Int(ob.mNumberChannels), 1)
            let outCount = Int(ob.mDataByteSize) / MemoryLayout<Float32>.size

            if !self.loggedShape {
                let gib = inList[nIn - 1]
                self.shapeInBufs = Int32(nIn)
                self.shapeOutBufs = Int32(outList.count)
                self.shapeTapCh = Int32(gib.mNumberChannels)
                self.shapeTapBytes = gib.mDataByteSize
                self.shapeOutCh = Int32(ob.mNumberChannels)
                self.shapeOutBytes = ob.mDataByteSize
                self.loggedShape = true
            }

            // The aggregate's input ABL = the sub-device's own input streams first (e.g. an
            // interface's mic/line inputs), then one buffer per tap appended in `taps` order.
            // With one tap, the tap is the LAST input buffer (proven on real hardware).
            var sIn = 0.0
            let g = gainsPtr[0]
            let ib = inList[nIn - 1]
            if let srcRaw = ib.mData {
                Self.mix(dst: dst, outCount: outCount, outCh: outCh,
                         src: srcRaw.assumingMemoryBound(to: Float32.self),
                         inCount: Int(ib.mDataByteSize) / MemoryLayout<Float32>.size,
                         inCh: max(Int(ib.mNumberChannels), 1),
                         gain: g, meter: self.meterEnabled, sumIn: &sIn)
            } else {
                // No tap payload in this callback: count it, keep the heartbeat moving.
                self.incompleteCount = self.incompleteCount &+ 1
            }

            if self.meterEnabled {
                var sOut = 0.0
                var k = 0
                while k < outCount { let w = dst[k]; sOut += Double(w * w); k += 1 }
                self.sumIn += sIn; self.sumOut += sOut
                self.meterSamples += outCount; self.callbacks += 1
            }
        }

        var procID: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil, io)
        guard ioErr == 0, procID != nil else {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
            AudioHardwareDestroyProcessTap(tap)
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw Self.halError(ioErr, "AudioDeviceCreateIOProcIDWithBlock failed")
        }
        ioProcID = procID
    }

    /// Accumulate one tap buffer into the (pre-zeroed) output with its gain folded in.
    /// `@inline(__always)` and pointer-only: no allocation, no locking, no branching on
    /// anything but the buffer geometry.
    @inline(__always)
    private static func mix(dst: UnsafeMutablePointer<Float32>, outCount: Int, outCh: Int,
                            src: UnsafeMutablePointer<Float32>, inCount: Int, inCh: Int,
                            gain: Float, meter: Bool, sumIn: inout Double) {
        if inCh == outCh {
            let n = min(inCount, outCount)
            var k = 0
            while k < n {
                let v = src[k]
                dst[k] += v * gain
                if meter { sumIn += Double(v * v) }
                k += 1
            }
        } else {
            // Channel counts differ (e.g. stereo tap -> multichannel device): map
            // channel-for-channel per frame, leave extra output channels silent (the output
            // was zeroed above).
            let frames = min(inCount / inCh, outCount / outCh)
            let ch = min(inCh, outCh)
            var f = 0
            while f < frames {
                var c = 0
                while c < ch {
                    let v = src[f * inCh + c]
                    dst[f * outCh + c] += v * gain
                    if meter { sumIn += Double(v * v) }
                    c += 1
                }
                f += 1
            }
        }
    }

    private static func halError(_ code: OSStatus, _ what: String) -> NSError {
        NSError(domain: "keydial", code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "\(what): \(fourCC(code))"])
    }

    func start() throws {
        guard let p = ioProcID, !started else { return }
        let st = AudioDeviceStart(aggID, p)
        guard st == 0 else {
            throw NSError(domain: "keydial", code: Int(st),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed: \(fourCC(st))"])
        }
        started = true
    }

    /// Non-nil once the first IO callback ran; string building happens on the
    /// caller's thread, never the render thread.
    func shapeDescription() -> String? {
        guard loggedShape else { return nil }
        return "in=\(shapeInBufs) buffers (last tap: \(shapeTapCh)ch/\(shapeTapBytes)B, taps=1) "
             + "out=\(shapeOutBufs) buffers ([0]=\(shapeOutCh)ch/\(shapeOutBytes)B)"
    }

    /// Current render heartbeat. Monotonic for the life of this pipeline, so
    /// "unchanged since the last sample" means no IO callback ran in between.
    func heartbeat() -> UInt64 { heartbeatCount }
    func incompleteCallbacks() -> UInt64 { incompleteCount }

    /// (rms in, rms out, callbacks) since last call, then resets. Lock-free by contract:
    /// a sample can be lost or torn, which is fine for diagnostics.
    func drainMeter() -> (Double, Double, UInt64) {
        let n = meterSamples
        let out = (n > 0 ? (sumIn / Double(n)).squareRoot() : 0,
                   n > 0 ? (sumOut / Double(n)).squareRoot() : 0,
                   callbacks)
        sumIn = 0; sumOut = 0; meterSamples = 0; callbacks = 0
        return out
    }

    func destroy() {
        if let p = ioProcID {
            if started { AudioDeviceStop(aggID, p); started = false }
            AudioDeviceDestroyIOProcID(aggID, p)
            ioProcID = nil
        }
        if aggID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

}

// MARK: - engine: pipeline lifecycle + device tracking

final class Engine {
    private let overrideUID: String?
    private let meterEnabled: Bool
    private let queue = DispatchQueue(label: "com.mockitesting.keydial.engine")
    private var pipeline: Pipeline?
    private var doc = Control(gain: 100, muted: false)
    private var currentDevice: Dev?
    /// Throttle state for the per-change control log line. Every nudge writes a
    /// status.json + control.json + daemon.log line; on a spinning knob (or a held
    /// key) that is three metadata writes per step, which on a near-full APFS
    /// volume measurably delays the next step. Log only when the level crosses a
    /// step boundary (aligned with the 6% coarse step) or after a quiet gap.
    private var lastLoggedGain = 100
    private var lastLoggedAt = Date.distantPast
    /// Set inside shutdown(); late queue work (an in-flight watcher poll's
    /// apply, a straggling listener rebuild) must not resurrect the pipeline
    /// or republish running:true after the final status write.
    private var isShutdown = false
    private var pendingWork: DispatchWorkItem?
    /// Last status.json bytes we wrote, for deduping redundant writes (the payload
    /// is byte-stable, so comparing serialized bytes is an exact equality check).
    private var lastStatusData: Data?
    /// Why the pipeline is down: "" (it's up), "no-device", or the error text.
    private var lastReason = ""
    private var meterTimer: DispatchSourceTimer?
    /// The retry loop runs every 2 s while the pipeline cannot build. Its failure is
    /// logged once, again when the text changes, then as a periodic summary.
    private var retryFailure: (text: String, since: Date, attempts: Int, lastLogged: TimeInterval)?
    private static let retrySummaryInterval: TimeInterval = 300.0
    /// Remembered master level per fixed-level output (DeviceLevels.swift), and the output
    /// the last build targeted. Nil until the first build, so a daemon start restores nothing.
    private var deviceLevels = readDeviceLevels()
    private var lastTargetUID: String?
    private var lastTargetIsFixed = false

    // Render-stall watchdog. The aggregate can stop calling our IOProc without
    // the HAL firing any of the listeners we have (the classic aggregate glitch
    // on USB DAC / Bluetooth churn), and because every app is muted-when-tapped
    // that is total silence with nothing to notice it.
    private var stallTimer: DispatchSourceTimer?
    private var lastHeartbeat: UInt64 = 0
    /// When the heartbeat last moved (or was last deliberately re-armed), on the
    /// uptime clock. Set for real on every successful build.
    private var lastHeartbeatMove: TimeInterval = 0
    /// Wall and uptime clocks at the previous watchdog sample, to notice that the Mac
    /// slept in between, and the uptime until which stall checks stay paused after it.
    private var lastSampleWall = Date().timeIntervalSince1970
    private var lastSampleUptime: TimeInterval = 0
    private var stallPausedUntil: TimeInterval = 0
    private static let afterSleepPause: TimeInterval = 90.0
    /// Uptime at which the last stall-triggered rebuild is (or was) due to run,
    /// for the cooldown below.
    private var lastStallRebuild: TimeInterval?
    /// How often we sample the heartbeat.
    private static let stallPoll: TimeInterval = 2.0
    /// How long the heartbeat may sit still, with an app actively producing
    /// output, before we call the pipeline wedged. Deliberately generous: the
    /// aggregate does not always call us promptly (see scheduleShapeLog, which
    /// polls for up to a minute), and a false-positive teardown is worse than a
    /// missed stall.
    private static let stallWindow: TimeInterval = 15.0
    /// The same for a pipeline that has NEVER rendered a callback: much longer
    /// rope, because a fresh aggregate can take a while to start pumping and an
    /// app can be "producing output" on a device that isn't ours.
    private static let startupStallWindow: TimeInterval = 60.0
    /// Grace between the stall teardown and its rebuild: let the HAL settle.
    private static let stallRebuildDelay: TimeInterval = 2.0
    /// Rebuild after a stall at most this often. A pipeline that wedges again
    /// straight away is not something a fast rebuild loop fixes.
    private static let stallRebuildCooldown: TimeInterval = 300.0

    // Listener blocks are retained so they can be removed symmetrically.
    private var systemListener: AudioObjectPropertyListenerBlock!
    private var deviceListener: AudioObjectPropertyListenerBlock!
    private var deviceListenerTarget = AudioObjectID(kAudioObjectUnknown)

    private var defaultOutAddr = gaddr(kAudioHardwarePropertyDefaultOutputDevice)
    private var rateAddr = gaddr(kAudioDevicePropertyNominalSampleRate)
    private var aliveAddr = gaddr(kAudioDevicePropertyDeviceIsAlive)

    // Device-volume support (Touch Bar, and any app that sets the output level).
    // When the output device owns a settable master volume (built-in speakers,
    // most DACs), that scalar IS the master: the Touch Bar / keys / menu all
    // drive it, and KeyDial keeps its software gain at pass-through. A fixed-
    // level device (Scarlett) has no scalar, so KeyDial synthesises the volume
    // in software as before. Fail-open safe: KeyDial sets the scalar to the
    // user's actual level (never pins it to 100%), so a crash leaves the device
    // at the right volume, not full blast.
    private var masterViaScalar = false
    private var volumeAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    private var volumeListener: AudioObjectPropertyListenerBlock!
    /// The scalar KeyDial itself last wrote: lets the listener ignore its own
    /// echo and react only to external changes (Touch Bar, another app).
    private var lastAppliedScalar: Float = -1

    init(overrideUID: String?, meter: Bool) {
        self.overrideUID = overrideUID
        self.meterEnabled = meter
    }

    func start(initial: Control) {
        queue.sync {
            doc = initial

            // NOTE: deliberately NO kAudioHardwarePropertyDevices listener: our
            // own aggregate create/destroy fires it, which feedback-loops into
            // endless rebuilds (observed live). Hot-plug of a missing target
            // device is covered by the 2s retry loop instead; removal/rate
            // changes by the per-device listeners below.
            systemListener = { [weak self] _, _ in
                guard let self else { return }
                // Only rebuild if the default output actually moved elsewhere.
                let newUID = defaultOutputDevice()?.uid
                guard newUID != self.currentDevice?.uid else { return }
                self.scheduleRebuild(reason: "default output changed")
            }
            deviceListener = { [weak self] _, _ in
                guard let self else { return }
                self.scheduleRebuild(reason: "output device sample rate / alive changed")
            }
            volumeListener = { [weak self] _, _ in self?.onExternalVolume() }
            if overrideUID == nil {
                let st = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                             &defaultOutAddr, queue, systemListener)
                if st != 0 { log("default-output listener registration failed (\(fourCC(st))): output switches won't be followed", .error) }
            }
            rebuildLocked(reason: "startup")

            // Watch the render heartbeat. Always on: this is the one failure the
            // daemon cannot see any other way.
            let s = DispatchSource.makeTimerSource(queue: queue)
            s.schedule(deadline: .now() + Self.stallPoll, repeating: Self.stallPoll)
            s.setEventHandler { [weak self] in self?.checkRenderStall() }
            s.resume()
            stallTimer = s

            if meterEnabled {
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + 1, repeating: 1)
                t.setEventHandler { [weak self] in
                    guard let self, let p = self.pipeline else { return }
                    let (rIn, rOut, cbs) = p.drainMeter()
                    log(String(format: "meter: cb=%d inRMS=%.5f outRMS=%.5f gain=%.2f", cbs, rIn, rOut, p.gain))
                }
                t.resume()
                meterTimer = t
            }
        }
    }

    /// Called from the control watcher whenever control.json changed.
    func apply(_ new: Control) {
        queue.async { [self] in
            guard !isShutdown else { return }
            guard new != doc else { return }
            let previous = doc
            doc = new
            updateGains()
            // On a device that owns its volume, the master IS the device scalar:
            // drive it (echo-guarded) so the Touch Bar / Sound settings and
            // KeyDial stay one control. Never pins to 100%: sets the real level.
            // Only on an actual master-gain change, so a mute doesn't rewrite
            // (and slightly re-round) the device level.
            if masterViaScalar, new.gain != previous.gain, let dev = currentDevice {
                // If the set fails, resync our idea of the level to the device's
                // actual value so control doesn't drift ahead of the hardware.
                if !writeScalar(dev.id, Float(new.gain) / 100), let s = readScalar(dev.id) {
                    doc.gain = clampGain(Int((s * 100).rounded()))
                }
            }
            // Throttle the per-change log line: a knob/key burst would otherwise
            // write daemon.log on every step, each a metadata update on disk.
            let crossedStep = new.gain / 6 != lastLoggedGain / 6
            let quietGap = Date().timeIntervalSince(lastLoggedAt) >= 1.0
            if crossedStep || quietGap || new.muted != previous.muted {
                log("control: gain=\(new.gain) muted=\(new.muted) -> master \(new.multiplier)")
                lastLoggedGain = new.gain
                lastLoggedAt = Date()
            }
            publishStatus()
        }
    }

    func shutdown() {
        queue.sync {
            isShutdown = true
            pendingWork?.cancel()
            meterTimer?.cancel()
            stallTimer?.cancel()
            removeDeviceListeners()
            if overrideUID == nil {
                _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                           &defaultOutAddr, queue, systemListener)
            }
            pipeline?.destroy()
            pipeline = nil
            // Keep the current fixed-level output's level for next time.
            if let uid = lastTargetUID, lastTargetIsFixed, deviceLevels[uid] != doc.gain {
                deviceLevels[uid] = doc.gain
                saveDeviceLevels()
            }
            writeStatus(doc, running: false, pipeline: false,
                        device: currentDevice?.name ?? "", reason: "")
            log("shutdown: taps + aggregate destroyed, direct audio path restored")
        }
    }

    // MARK: internals (all on `queue`)

    private func scheduleRebuild(reason: String, after: TimeInterval = 0.3) {
        guard !isShutdown else { return }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuildLocked(reason: reason) }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + after, execute: work)
    }

    /// Seconds on the uptime clock, which does NOT advance while the machine is
    /// asleep. The watchdog measures "how long since a callback" against it so a
    /// sleep/wake gap (or any wall-clock step) can never look like a stall the
    /// way Date() would: no callbacks are expected while suspended, so none of
    /// that time may count. Same clock the poll timer itself runs on.
    private func uptimeNow() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    /// Push the current master gain into the pipeline's preallocated buffer.
    /// Plain store; the render thread reads it unsynchronized.
    private func updateGains() {
        guard let p = pipeline else { return }
        p.gain = softwareGain(doc)
    }

    /// One sample of the render heartbeat. Conservative on purpose: it only
    /// acts on a pipeline that has gone completely quiet for the whole stall
    /// window with at least one app actively producing output the whole time.
    private func checkRenderStall() {
        guard !isShutdown else { return }

        // Sample the clocks even while the pipeline is down, so a sleep in that time
        // still pauses the checks for the next pipeline.
        let now = uptimeNow()
        let wall = Date().timeIntervalSince1970
        let slept = sleptSeconds(wallDelta: wall - lastSampleWall, uptimeDelta: now - lastSampleUptime)
        lastSampleWall = wall
        lastSampleUptime = now
        if slept > 0 {
            stallPausedUntil = now + Self.afterSleepPause
            log("woke after \(Int(slept))s asleep: stall checks paused for \(Int(Self.afterSleepPause))s")
        }

        guard let p = pipeline, p.started else { return }
        let ticks = p.heartbeat()
        // Nothing playing means no callbacks are expected, so an idle stretch never counts.
        // A build that never rendered gets the longer window but is never exempt: a live
        // tap whose IOProc never fires is silence with the daemon reporting healthy.
        let verdict = stallVerdict(ticks: ticks, lastTicks: lastHeartbeat, quietSince: lastHeartbeatMove,
                                   now: now, anyAppActive: anyProcessIsProducingOutput(),
                                   pausedUntil: stallPausedUntil,
                                   steadyWindow: Self.stallWindow, startupWindow: Self.startupStallWindow)
        let window: TimeInterval
        switch verdict {
        case .progressing:
            lastHeartbeat = ticks
            lastHeartbeatMove = now
            return
        case .waiting:
            return
        case .stalled(let w):
            window = w
        }
        lastHeartbeatMove = now

        // Destroying the taps IS the fix: muteBehavior is .mutedWhenTapped, so
        // every app unmutes the instant its tap dies and sound is back on the
        // direct path before any rebuild starts.
        let what = ticks == 0 ? "never produced an IO callback in \(Int(window))s"
                              : "no IO callback for \(Int(window))s"
        log("render stalled: \(what) while apps are producing output "
            + "(destroying the taps, audio returns to the direct path, fail-open)", .error)
        pipeline?.destroy()
        pipeline = nil
        lastReason = "render stalled"
        publishStatus()

        // Rate-limited, but always retried. Nothing else brings the pipeline
        // back while it is nil (apply(document:) no-ops then), and on a device
        // with no volume scalar of its own that would leave the user with no
        // volume control at all.
        let delay = stallRebuildWait(lastRebuild: lastStallRebuild, now: now,
                                     grace: Self.stallRebuildDelay, cooldown: Self.stallRebuildCooldown)
        lastStallRebuild = now + delay
        if delay > Self.stallRebuildDelay {
            log("a stall rebuild ran less than \(Int(Self.stallRebuildCooldown))s ago: "
                + "waiting \(Int(delay))s before rebuilding again (audio stays on the direct path)")
        }
        scheduleRebuild(reason: "render stalled", after: delay)
    }

    // MARK: device-volume (scalar) plumbing, all on `queue`

    /// Whether `dev` exposes a settable master output volume scalar.
    private func deviceHasSettableVolume(_ dev: AudioObjectID) -> Bool {
        var a = volumeAddr
        guard AudioObjectHasProperty(dev, &a) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(dev, &a, &settable) == 0 && settable.boolValue
    }
    private func readScalar(_ dev: AudioObjectID) -> Float? {
        var a = volumeAddr; var v: Float32 = 0; var s = UInt32(MemoryLayout<Float32>.size)
        // Sanitize: a buggy/hostile HAL device could report NaN/Inf/out-of-range,
        // which would trap Int((v*100).rounded()) at the callers. Reject non-finite,
        // clamp to [0,1] so every downstream conversion is safe.
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &s, &v) == 0, v.isFinite else { return nil }
        return min(1, max(0, v))
    }
    @discardableResult
    private func writeScalar(_ dev: AudioObjectID, _ value: Float) -> Bool {
        var a = volumeAddr; var v = Float32(min(1, max(0, value)))
        // Advance the echo guard only on success: a failed set leaves the
        // device at its old level (a no-op volume change, never full blast).
        guard AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == 0 else {
            log("device volume set failed (scalar \(v)); level unchanged this cycle", .error)
            return false
        }
        lastAppliedScalar = v
        return true
    }
    /// Software master gain fed to the pipeline: pass-through (mute still
    /// honoured) when the device owns the volume, else the full multiplier.
    private func softwareGain(_ c: Control) -> Float {
        masterViaScalar ? (c.muted ? 0 : 1) : c.multiplier
    }
    /// Publish a new master gain to control.json by re-reading the file and changing only
    /// `gain`, so a frontend's write that landed in the last poll window (the CLI, the
    /// menu-bar slider) is merged forward instead of being overwritten by our snapshot.
    private func publishGain(_ gain: Int) {
        // Under the shared control.lock so the re-read→write can't lose a change a frontend
        // writes in the same window (the re-read alone only covers edits that landed before it).
        withControlLock {
            var merged = readControl(previous: doc) ?? doc
            merged.gain = clampGain(gain)
            try? writeControl(merged)
        }
    }
    /// An external device-volume change (the Touch Bar, another app): mirror it
    /// into control.json so every frontend and our own pipeline follow. The
    /// 100 ms control watcher then re-applies it through the normal path.
    private func onExternalVolume() {
        guard !isShutdown, masterViaScalar, let dev = currentDevice,
              let s = readScalar(dev.id) else { return }
        if abs(s - lastAppliedScalar) < 0.004 { return }   // our own echo, ignore
        let g = clampGain(Int((s * 100).rounded()))
        guard g != doc.gain else { return }
        lastAppliedScalar = s   // pre-claim so the resulting write→apply→writeScalar echo is ignored
        publishGain(g)
        log("device volume changed externally (e.g. Touch Bar) -> gain=\(g)")
    }

    private func saveDeviceLevels() {
        do { try writeDeviceLevels(deviceLevels) }
        catch { log("devices.json write failed: \(error.localizedDescription)", .error) }
    }

    private func logRebuildFailure(reason: String, _ text: String) {
        let now = uptimeNow()
        guard let f = retryFailure, f.text == text else {
            retryFailure = (text: text, since: Date(), attempts: 1, lastLogged: now)
            log("rebuild(\(reason)): \(text)", .error)
            return
        }
        retryFailure?.attempts += 1
        guard now - f.lastLogged >= Self.retrySummaryInterval else { return }
        retryFailure?.lastLogged = now
        log("still failing after \(f.attempts + 1) attempts since \(logTimestamp.string(from: f.since)): \(text)", .error)
    }

    private func rebuildLocked(reason: String) {
        guard !isShutdown else { return }
        removeDeviceListeners()
        pipeline?.destroy()
        pipeline = nil

        let target: Dev?
        if let uid = overrideUID {
            target = deviceMatching(uid: uid)
            if target == nil { logRebuildFailure(reason: reason, "the --device override is not present, retrying in 2s") }
        } else {
            target = defaultOutputDevice()
            if target == nil { logRebuildFailure(reason: reason, "no default output device, retrying in 2s") }
        }
        guard let dev = target else {
            currentDevice = nil
            lastReason = "no-device"
            publishStatus()
            scheduleRebuild(reason: "retry", after: 2.0)   // fail-open: audio stays on the direct path
            return
        }

        guard let selfProc = processObject(forPID: getpid()) else {
            logRebuildFailure(reason: reason, "cannot resolve own HAL process object yet, retrying in 2s")
            // The old pipeline is already destroyed: publish that truthfully,
            // or status.json keeps claiming pipeline:true through the retries.
            currentDevice = nil
            lastReason = "cannot resolve own HAL process object"
            publishStatus()
            scheduleRebuild(reason: "retry", after: 2.0)
            return
        }

        // Does this output own its volume? Both capability AND a successful read
        // are required: otherwise fall back to software gain as master (safe).
        // The device level is adopted AFTER the listener is live (below).
        masterViaScalar = deviceHasSettableVolume(dev.id) && readScalar(dev.id) != nil

        // Remember the level the outgoing fixed-level output was at and bring back the
        // incoming one's. Done before the build, so the pipeline never starts at the level
        // inherited from the previous output (on a DAC that errs loud).
        let plan = planDeviceSwitch(previousUID: lastTargetUID, previousIsFixed: lastTargetIsFixed,
                                    newUID: dev.uid, newIsFixed: !masterViaScalar,
                                    currentGain: doc.gain, levels: deviceLevels)
        lastTargetUID = dev.uid
        lastTargetIsFixed = !masterViaScalar
        if plan.levels != deviceLevels {
            deviceLevels = plan.levels
            saveDeviceLevels()
        }
        if let g = plan.applyGain {
            doc.gain = g
            publishGain(g)
            log("restored this output's last level: gain=\(g)")
        }

        // Build the pipeline and start its IOProc, cleaning up on any failure.
        // `start()` (AudioDeviceStart) is NOT covered by Pipeline's internal
        // fail-open: only tap/aggregate/IOProc *creation* is. Without a start
        // failure orphaning the live tap+aggregate inside coreaudiod on every
        // retry (the daemon stays alive, so die-time cleanup never happens),
        // destroy explicitly before rethrowing.
        func buildAndStart() throws -> Pipeline {
            let p = try Pipeline(excludeProcs: [selfProc], outUID: dev.uid,
                                 gain: softwareGain(doc), meter: meterEnabled)
            do {
                try p.start()
            } catch {
                p.destroy()
                throw error
            }
            return p
        }

        do {
            let p = try buildAndStart()
            pipeline = p
            currentDevice = dev
            lastReason = ""
            // Fresh pipeline, fresh heartbeat baseline (its counter starts at 0).
            lastHeartbeat = 0
            lastHeartbeatMove = uptimeNow()
            addDeviceListeners(dev.id)
            // Listener is now live: adopt the device's current level so a rebuild
            // never jumps it, and any change from here on fires onExternalVolume.
            // If the read fails now (it succeeded during detection), don't trust a
            // stale gain: fall back to software gain as master (safe, no jump).
            if masterViaScalar {
                if let s = readScalar(dev.id) {
                    doc.gain = clampGain(Int((s * 100).rounded()))
                    lastAppliedScalar = s
                } else {
                    masterViaScalar = false
                }
            }
            updateGains()
            if let f = retryFailure {
                log("recovered after \(f.attempts) failed attempts since \(logTimestamp.string(from: f.since))")
                retryFailure = nil
            }
            log("pipeline live (\(reason)): global tap -> master \(softwareGain(doc)) (gain=\(doc.gain)) -> \(dev.name)")
            scheduleShapeLog(for: p)
            // If we adopted the device's own volume, sync control.json so every
            // frontend shows that level (our watcher re-applying it is a no-op).
            if masterViaScalar { publishGain(doc.gain) }
            publishStatus()
        } catch {
            logRebuildFailure(reason: reason, "failed: \(error.localizedDescription); audio untouched (fail-open), retrying in 2s")
            currentDevice = nil
            lastReason = error.localizedDescription
            publishStatus()
            scheduleRebuild(reason: "retry", after: 2.0)
        }
    }

    /// Log the first IO callback's buffer shape once it exists. The render
    /// thread only captures it (plain stores, no IO); we poll from this queue
    /// because silence can mean no tap callbacks for a while.
    private func scheduleShapeLog(for p: Pipeline, attempt: Int = 0) {
        queue.asyncAfter(deadline: .now() + 2) { [weak self, weak p] in
            guard let self, let p, p === self.pipeline else { return }
            if let shape = p.shapeDescription() {
                log("first IO callback: \(shape) (after \(p.incompleteCallbacks()) incomplete)")
            } else if attempt < 30 {
                self.scheduleShapeLog(for: p, attempt: attempt + 1)
            } else {
                log("no complete IO callback in 60s: callbacks=\(p.heartbeat()) incomplete=\(p.incompleteCallbacks())", .error)
            }
        }
    }

    private func addDeviceListeners(_ dev: AudioObjectID) {
        deviceListenerTarget = dev
        let rateSt = AudioObjectAddPropertyListenerBlock(dev, &rateAddr, queue, deviceListener)
        let aliveSt = AudioObjectAddPropertyListenerBlock(dev, &aliveAddr, queue, deviceListener)
        if rateSt != 0 || aliveSt != 0 {
            log("device listener registration failed (rate \(fourCC(rateSt)), alive \(fourCC(aliveSt))): "
                + "rate or removal changes won't rebuild", .error)
        }
        if masterViaScalar {
            let st = AudioObjectAddPropertyListenerBlock(dev, &volumeAddr, queue, volumeListener)
            if st != 0 { log("volume listener registration failed (\(fourCC(st))): external volume changes won't mirror", .error) }
        }
    }

    private func removeDeviceListeners() {
        guard deviceListenerTarget != kAudioObjectUnknown else { return }
        _ = AudioObjectRemovePropertyListenerBlock(deviceListenerTarget, &rateAddr, queue, deviceListener)
        _ = AudioObjectRemovePropertyListenerBlock(deviceListenerTarget, &aliveAddr, queue, deviceListener)
        // Harmless if it was never added (non-scalar device); we always clear it.
        _ = AudioObjectRemovePropertyListenerBlock(deviceListenerTarget, &volumeAddr, queue, volumeListener)
        deviceListenerTarget = AudioObjectID(kAudioObjectUnknown)
    }

    private func publishStatus() {
        guard let data = statusData(doc, running: true, pipeline: pipeline != nil,
                                    device: currentDevice?.name ?? "", reason: lastReason) else { return }
        if lastStatusData == data { return }
        // Only mark this state as published once the write actually lands: a
        // transient write failure must not suppress the retry on the next tick.
        do {
            try atomicWrite(data, to: statusURL)
            lastStatusData = data
        } catch { log("status write failed: \(error.localizedDescription)", .error) }
    }

    private func writeStatus(_ c: Control, running: Bool, pipeline: Bool, device: String,
                             reason: String) {
        guard let data = statusData(c, running: running, pipeline: pipeline,
                                    device: device, reason: reason) else { return }
        do { try atomicWrite(data, to: statusURL) }
        catch { log("status write failed: \(error.localizedDescription)", .error) }
    }
}

// MARK: - control file watcher (100ms poll)

final class ControlWatcher {
    private let queue = DispatchQueue(label: "com.mockitesting.keydial.control")
    private var timer: DispatchSourceTimer?
    private var lastSignature: String = ""
    private var lastGood: Control
    private var warnedBadFile = false
    private let onChange: (Control) -> Void

    init(initial: Control, onChange: @escaping (Control) -> Void) {
        self.lastGood = initial
        self.onChange = onChange
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func poll() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: controlURL.path) else { return }
        let sig = "\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(attrs[.size] as? Int ?? 0)"
        guard sig != lastSignature else { return }
        lastSignature = sig

        guard let c = readControl(previous: lastGood) else {
            if !warnedBadFile {
                warnedBadFile = true
                log("control.json unreadable/malformed, keeping gain=\(lastGood.gain) muted=\(lastGood.muted)", .error)
            }
            return
        }
        warnedBadFile = false
        guard c != lastGood else { return }
        lastGood = c
        onChange(c)
    }
}

// MARK: - main

let usageText = """
usage: keydial-helper [--device <UID>]   run the gain daemon (default: current output device)
       keydial-helper up [step]          gain += step (default 6), un-mute
       keydial-helper down [step]        gain -= step (default 6), un-mute
       keydial-helper mute [on|off]      set mute explicitly, or toggle with no argument
       keydial-helper set <0-100>        set gain
       keydial-helper get                print current level (status.json if present)
       keydial-helper doctor             diagnose the daemon, audio-capture permission, launchd and conflicts
       keydial-helper --version          print the build version
       keydial-helper brightness up|down [step] | set <0-100> | get [--display <target>]
                                         display brightness (no permission needed)
                                         --display external (default) | internal | all
"""

func usage() -> Never {
    print(usageText)
    exit(64)
}

@main
enum KeyDialHelper {
    // Static so they live for the whole daemon run: Swift may release locals
    // after their last use even though dispatchMain() never returns, which
    // would cancel the dispatch sources.
    private static var engine: Engine!
    private static var watcher: ControlWatcher!
    private static var signalSources: [DispatchSourceSignal] = []

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        switch args.first {
        case "up", "down", "mute", "set", "get":
            runCLI(args)
        case "doctor":
            runDoctor()
        case "brightness":
            runBrightness(Array(args.dropFirst()))
        case "--version":
            print("keydial \(keydialVersion)")
            exit(0)
        default:
            runDaemon(args)
        }
    }

    // MARK: CLI subcommands, read/modify/atomic-write control.json, then exit.
    // They never touch Core Audio; the running daemon applies the change on
    // its next 100 ms poll.

    /// The volume verbs only write control.json; without a live daemon nothing applies it.
    /// Warn on stderr but keep exit 0, because the change is saved and applies on next start.
    private static func warnIfNoDaemon() {
        guard readStatus()?.running != true else { return }
        FileHandle.standardError.write(Data(
            "warning: no KeyDial daemon running, change saved but not applied (run `keydial doctor`)\n".utf8))
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        exit(1)
    }

    private static func runCLI(_ args: [String]) -> Never {
        do {
            switch args[0] {
            case "up", "down":
                guard args.count <= 2 else { usage() }
                var step = 6
                if args.count == 2 {
                    // 0-100 only: gain saturates there anyway, and a sane range
                    // means the negation below can never overflow.
                    guard let s = parsePercent(args[1]) else { usage() }
                    step = s
                }
                let c = try ControlOps.nudge(args[0] == "up" ? step : -step)
                print("gain=\(c.gain) muted=\(c.muted)")
                warnIfNoDaemon()
            case "mute":
                guard let action = parseMuteAction(Array(args.dropFirst())) else { usage() }
                let c: Control
                switch action {
                case .toggle: c = try ControlOps.toggleMute()
                case .set(let isMuted): c = try ControlOps.setMuted(isMuted)
                }
                print("gain=\(c.gain) muted=\(c.muted)")
                warnIfNoDaemon()
            case "set":
                guard args.count == 2, let g = Int(args[1]) else { usage() }
                try ControlOps.set(gain: g)
                warnIfNoDaemon()
            case "get":
                guard args.count == 1 else { usage() }
                if let s = readStatus() {
                    print("gain=\(s.gain) muted=\(s.muted) running=\(s.running) "
                        + "pipeline=\(s.pipeline) device=\"\(s.device)\"")
                } else {
                    let c = ControlOps.current()
                    print("gain=\(c.gain) muted=\(c.muted) running=false pipeline=false device=\"\"")
                }
            default:
                usage()
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(
                Data("error: cannot write \(controlURL.path): \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    // MARK: brightness: external monitors over DDC, the built-in panel over DisplayServices.
    // Neither needs a permission, which is why both work from a plain terminal or hotkey tool.

    /// Which panel(s) a brightness command drives. `external` stays the default so existing
    /// hotkey bindings keep their meaning; `internal` is the MacBook's own panel.
    private enum BrightnessTarget: String {
        case external
        case builtin = "internal"   // `internal` is a Swift keyword; the CLI still spells it that way
        case all
        var drivesExternal: Bool { self != .builtin }
        var drivesInternal: Bool { self != .external }
    }

    /// `--display external|internal|all` (or `-d`, or `--display=…`) may sit anywhere in the
    /// arguments; everything else is the verb and its operand. An unknown value or a missing
    /// operand prints the usage instead of silently driving the wrong panel.
    private static func parseBrightnessArgs(_ args: [String]) -> (BrightnessTarget, [String]) {
        var target = BrightnessTarget.external
        var rest: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--display" || arg == "-d" {
                guard index + 1 < args.count,
                      let parsed = BrightnessTarget(rawValue: args[index + 1]) else { usage() }
                target = parsed
                index += 2
            } else if arg.hasPrefix("--display=") {
                guard let parsed = BrightnessTarget(rawValue: String(arg.dropFirst("--display=".count)))
                else { usage() }
                target = parsed
                index += 1
            } else {
                rest.append(arg)
                index += 1
            }
        }
        return (target, rest)
    }

    private static func runBrightness(_ args: [String]) -> Never {
        let (target, rest) = parseBrightnessArgs(args)
        func step(_ operand: [String]) -> Int {
            guard let s = operand.first else { return 6 }
            guard let n = parsePercent(s) else { usage() }
            return n
        }
        enum Verb {
            case up, down, set(Int), get
        }
        let verb: Verb
        switch rest.first {
        case "up":   verb = .up
        case "down": verb = .down
        case "set":
            guard rest.count == 2, let n = Int(rest[1]) else { usage() }
            verb = .set(n)
        case "get":  verb = .get
        default:     usage()
        }
        let operand = Array(rest.dropFirst())

        /// (level, problem): exactly one of the two is non-nil.
        func external() -> (Int?, String?) {
            guard DDC.isSupported else { return (nil, "DDC not available on this Mac") }
            if case .get = verb { return (DDC.current(), nil) }
            let outcome: DDC.Outcome
            switch verb {
            case .up:         outcome = DDC.nudge(step(operand))
            case .down:       outcome = DDC.nudge(-step(operand))
            case .set(let n): outcome = DDC.set(percent: n)
            case .get:        return (DDC.current(), nil)  // handled above
            }
            switch outcome {
            case .applied(let level): return (level, nil)
            case .noDisplay: return (nil, "no external DDC display connected")
            case .writeFailed(let code):
                let hex = String(format: "0x%08x", UInt32(bitPattern: code))
                return (nil, "DDC write failed (\(hex)), level unchanged")
            }
        }

        func internalPanel() -> (Int?, String?) {
            let offline = "the built-in panel is not online (lid closed?)"
            let gone = "this macOS no longer exposes DisplayServices brightness"
            if case .get = verb {
                guard let level = BuiltIn.current() else {
                    return (nil, BuiltIn.isSupported ? offline : gone)
                }
                return (level, nil)
            }
            let outcome: BuiltIn.Outcome
            switch verb {
            case .up:         outcome = BuiltIn.nudge(step(operand))
            case .down:       outcome = BuiltIn.nudge(-step(operand))
            case .set(let n): outcome = BuiltIn.set(percent: n)
            case .get:        return (nil, offline)  // handled above
            }
            switch outcome {
            case .applied(let level): return (level, nil)
            case .noDisplay: return (nil, offline)
            case .unsupported: return (nil, gone)
            case .failed(let status): return (nil, "DisplayServices refused the write (status \(status))")
            }
        }

        // One line per panel actually driven, external first. A single target keeps the
        // historical `brightness=<n>` shape; `--display all` labels each panel instead.
        var printed: [String] = []
        var problems: [String] = []
        if target.drivesExternal {
            let (level, problem) = external()
            if let level { printed.append(target == .all ? "external=\(level)" : "brightness=\(level)") }
            if let problem { problems.append("external: \(problem)") }
        }
        if target.drivesInternal {
            let (level, problem) = internalPanel()
            if let level { printed.append(target == .all ? "internal=\(level)" : "brightness=\(level)") }
            if let problem { problems.append("internal: \(problem)") }
        }
        for line in printed { print(line) }
        for problem in problems {
            FileHandle.standardError.write(Data("brightness: \(problem)\n".utf8))
        }
        exit(printed.isEmpty ? 1 : 0)
    }

    // MARK: doctor, diagnose the whole setup and print concrete fixes.

    private static func runDoctor() -> Never {
        var failures = 0
        func pass(_ msg: String) { print("  ok   \(msg)") }
        func note(_ msg: String) { print("  --   \(msg)") }
        func warn(_ msg: String, fix: String? = nil) {
            print("  WARN \(msg)")
            if let fix { print("       fix: \(fix)") }
        }
        func fail(_ msg: String, fix: String? = nil) {
            failures += 1
            print("  FAIL \(msg)")
            if let fix { print("       fix: \(fix)") }
        }
        func processRunning(_ name: String) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-x", name]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }

        print("KeyDial doctor")

        print("config:")
        let probe = configDir.appendingPathComponent(".keydial-doctor-probe")
        do {
            try atomicWrite(Data("ok".utf8), to: probe)
            try? FileManager.default.removeItem(at: probe)
            pass("\(configDir.path) writable (atomic write works)")
        } catch {
            fail("cannot write \(configDir.path): \(error.localizedDescription)")
        }
        if !FileManager.default.fileExists(atPath: controlURL.path) {
            note("control.json missing (first run: created when the daemon starts or on `keydial set`)")
        } else if readControl(previous: Control(gain: 100, muted: false)) != nil {
            let raw = (try? Data(contentsOf: controlURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let gain = (raw?["gain"] as? NSNumber).map { clampGain($0.intValue) }
            let muted = raw?["muted"] as? Bool
            if let gain, let muted {
                pass("control.json valid: gain=\(gain) muted=\(muted)")
            } else {
                var bad: [String] = []
                if gain == nil { bad.append("gain") }
                if muted == nil { bad.append("muted") }
                warn("control.json parses, but \(bad.joined(separator: " and ")) missing/mistyped; "
                    + "the daemon keeps its last-good value for those",
                     fix: "keydial set 50   # rewrites the file atomically with both keys")
            }
        } else {
            fail("control.json unreadable or not valid JSON (daemon keeps last good values)",
                 fix: "keydial set 50   # rewrites it atomically")
        }

        print("daemon:")
        // The daemon holds an exclusive flock on daemon.lock for its lifetime;
        // probing the lock is the authoritative liveness check (survives pgrep
        // false positives and stale status files).
        var daemonAlive = false
        let lockFD = open(daemonLockURL.path, O_RDWR)
        if lockFD >= 0 {
            if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
                flock(lockFD, LOCK_UN)
            } else {
                daemonAlive = true
            }
            close(lockFD)
        }
        if daemonAlive {
            pass("daemon running (daemon.lock is held)")
        } else {
            fail("no daemon running: volume changes do nothing",
                 fix: "open the KeyDial app (or, for a build from source, scripts/install-daemon.sh)")
        }
        if let s = readStatus() {
            if daemonAlive, s.running {
                // A stale repo build can win daemon.lock over the app's own daemon.
                if s.version.isEmpty {
                    warn("the running daemon predates version reporting (an old build)",
                         fix: "quit and reopen KeyDial so its bundled daemon takes over")
                } else if s.version != keydialVersion {
                    warn("daemon is \(s.version) at \(s.exe), this CLI is \(keydialVersion)",
                         fix: "quit every other KeyDial copy (LaunchAgent, an older app), then reopen KeyDial")
                } else {
                    pass("daemon \(s.version) at \(s.exe)")
                }
            }
            if daemonAlive {
                if !s.running {
                    warn("daemon.lock held but status.json says running=false: daemon may be mid-start; re-run doctor")
                } else if s.pipeline {
                    pass("audio pipeline live on \"\(s.device)\" (gain=\(s.gain) muted=\(s.muted))")
                } else if s.reason == "render stalled" {
                    warn("the audio pipeline stalled and was torn down: sound plays normally on the direct path, "
                         + "but KeyDial's volume control is inactive until it rebuilds",
                         fix: "switch output device (or restart the daemon) to rebuild now; "
                            + "see ~/.config/keydial/daemon.log")
                } else if s.reason == "no-device" {
                    fail("daemon running but no output device is available",
                         fix: "connect or select an output device (System Settings -> Sound)")
                } else {
                    let detail = s.reason.isEmpty ? "" : " (daemon reports: \(s.reason))"
                    fail("daemon running but NO audio pipeline: likely missing System Audio Recording permission\(detail)",
                         fix: "System Settings > Privacy & Security > Screen & System Audio Recording: turn on "
                            + "KeyDial (or the app that started the daemon); "
                            + "details in ~/.config/keydial/daemon.log")
                }
            } else if s.running {
                warn("stale status.json (claims running, but no daemon holds the lock: a daemon was killed hard)")
            }
        } else if daemonAlive {
            warn("daemon running but status.json missing/unreadable: re-run doctor in a few seconds")
        }

        print("launchd:")
        let plistPath = "\(NSHomeDirectory())/Library/LaunchAgents/com.mockitesting.keydial.plist"
        if FileManager.default.fileExists(atPath: plistPath) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["print", "gui/\(getuid())/com.mockitesting.keydial"]
            // Only terminationStatus is used. Send output to /dev/null: an unread
            // Pipe() would fill (a fully-described job exceeds the pipe buffer) and
            // wedge waitUntilExit forever. Bounded wait guards a launchctl that
            // hangs for any other reason so doctor can't block indefinitely.
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            let deadline = Date().addingTimeInterval(5)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                pass("LaunchAgent installed and loaded")
            } else {
                warn("LaunchAgent plist installed but not loaded",
                     fix: "launchctl bootstrap gui/$(id -u) \(plistPath)")
            }
        } else {
            note("no LaunchAgent (fine when the menu-bar app runs the daemon)")
        }

        print("environment:")
        // Names, problems and fixes all come from Conflicts.swift so the menu-bar app
        // says exactly the same thing about the same app.
        for rival in Conflicts.captureRivals {
            if processRunning(rival) {
                fail(Conflicts.problem(for: rival), fix: Conflicts.fixHint(for: rival))
            } else {
                pass("\(rival) not running")
            }
        }
        for rival in Conflicts.mediaKeyRivals where processRunning(rival) {
            warn(Conflicts.problem(for: rival), fix: Conflicts.fixHint(for: rival))
        }

        print("keys:")
        note("volume-key and brightness-key permissions are not checked here. Open the KeyDial menu: "
             + "it shows a fix row if one is missing.")

        print(failures == 0 ? "\nAll good." : "\n\(failures) problem(s) found.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: daemon mode

    private static func runDaemon(_ args: [String]) {
        var overrideUID: String? = nil
        var argIter = args.makeIterator()
        while let arg = argIter.next() {
            switch arg {
            case "--device":
                guard let v = argIter.next(), !v.isEmpty else { usage() }
                overrideUID = v
            case "-h", "--help":
                print(usageText)
                exit(0)
            default:
                FileHandle.standardError.write(Data("unknown argument: \(arg)\n".utf8))
                usage()
            }
        }

        do {
            try ensureConfigDir()
            // Tighten installs made before the config dir was private (no-op once done).
            chmod(configDir.path, 0o700)
            chmod(daemonLogURL.path, 0o600)
        } catch {
            log("FATAL: cannot create \(configDir.path): \(error.localizedDescription)", .error)
            exit(1)
        }

        // Single-instance guard: two daemons would tap each other and double-
        // apply gain. The kernel drops the flock on ANY death, so this can
        // never wedge (fail-open extends to the lock itself).
        let lockFD = open(daemonLockURL.path, O_CREAT | O_RDWR, 0o600)
        if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            // Someone at a terminal gets an answer straight away. A daemon started by
            // launchd or the app waits instead, before touching any audio, and takes
            // over when the running one exits: no 10 s relaunch loop under KeepAlive.
            guard lockFD >= 0, isatty(STDIN_FILENO) == 0 else {
                log("another keydial-helper daemon is already running, exiting (single-instance; \(keydialVersion) exe=\(executablePath))")
                exit(0)
            }
            log("another keydial-helper daemon is running; waiting to take over (\(keydialVersion) exe=\(executablePath))")
            // Poll rather than block, so a waiter can step aside for a newer build or
            // when its parent died (DECISIONS.md).
            let startStamp = executableStamp(atPath: executablePath)
            let startParent = getppid()
            let giveUpReason = {
                waiterGiveUpReason(startStamp: startStamp, nowStamp: executableStamp(atPath: executablePath),
                                   startParent: startParent, nowParent: getppid())
            }
            while flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else {
                    log("cannot wait for daemon.lock (\(String(cString: strerror(errno)))), exiting", .error)
                    exit(1)
                }
                sleep(1)
                if let why = giveUpReason() {
                    log("stopped waiting for daemon.lock: \(why), exiting")
                    exit(0)
                }
            }
            // The lock can free between the last check and the try that won it.
            if let why = giveUpReason() {
                log("took daemon.lock but \(why), exiting")
                exit(0)
            }
            log("took over daemon.lock")
        }

        sweepStaleTempFiles()
        // No default pre-create. control.json is created lazily and atomically by
        // the first frontend write (or the daemon's own publishGain), all under
        // control.lock. Writing a default here would race a frontend write that
        // lands during startup (clobbering it), so we just read what's there:
        // an absent file yields the {100, unmuted} default via ControlOps.current().

        let initial = ControlOps.current()
        let env = ProcessInfo.processInfo.environment
        let meterEnabled = env["KEYDIAL_METER"] == "1"

        engine = Engine(overrideUID: overrideUID, meter: meterEnabled)
        engine.start(initial: initial)

        watcher = ControlWatcher(initial: initial) { engine.apply($0) }
        watcher.start()

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        for sig in [SIGINT, SIGTERM] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                watcher.stop()
                engine.shutdown()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }

        log("keydial-helper \(keydialVersion) started (ppid \(getppid()) exe=\(executablePath))"
            + (overrideUID == nil ? "" : ", device override set"))
        dispatchMain()
    }

    /// Remove atomic-write temp files orphaned by writers that were killed
    /// between write and rename. Only OUR naming pattern, and only files older
    /// than a minute: younger ones may belong to a write still in flight.
    private static func sweepStaleTempFiles() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: configDir.path) else { return }
        for name in names
        where (name.hasPrefix(".control.json.") || name.hasPrefix(".status.json.")
               || name.hasPrefix(".brightness.json.") || name.hasPrefix(".devices.json."))
            && name.hasSuffix(".tmp") {
            let url = configDir.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  Date().timeIntervalSince(mtime) > 60 else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
