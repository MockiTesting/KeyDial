// BuiltInBrightness.swift: the built-in panel's brightness.
//
// The external monitors go through DDC (DDCBrightness.swift); the MacBook's own
// panel has no DDC, so it is driven through Apple's private DisplayServices
// framework — the same two entry points MonitorControl declares in its
// Bridging-Header.h. The symbols are resolved with dlopen/dlsym at runtime, so
// a macOS release that drops them turns the feature off instead of breaking the
// launch.
//
// PRIVATE API, unsupported: it can change or stop working across macOS releases.
// KeyDial only reaches it when the built-in panel is actually online (lid open),
// so a closed-lid setup never depends on it.

import AppKit

final class BuiltInBrightness {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let getFn: GetFn?
    private let setFn: SetFn?

    /// Serialized: DisplayServices is not documented as thread-safe and a held
    /// key can fire faster than a write round-trips.
    private let queue = DispatchQueue(label: "com.mockitesting.keydial.menubar.builtin", qos: .userInitiated)

    /// Main-thread mirrors for the UI (menu row visibility, slider position).
    private(set) var isAvailable = false
    private(set) var percent = 50
    /// The built-in panel's display ID, 0 when it is not online (lid closed).
    private(set) var displayID: CGDirectDisplayID = 0

    /// The absolute level we are driving toward, coalesced on the main thread:
    /// nudge accumulates onto it, set replaces it, and one cancellable work item
    /// applies the newest target. Mirrors DDCBrightness so a held key ramps
    /// smoothly instead of queueing one write per repeat.
    private var targetPercent = 50
    /// Bumped by every user nudge/set, so a concurrent refresh (screen change,
    /// menu open) cannot reseed the target over a change the user just made.
    private var targetGeneration = 0
    private var pendingSet: DispatchWorkItem?

    init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                            RTLD_NOW)
        getFn = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
            .map { unsafeBitCast($0, to: GetFn.self) }
        setFn = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
            .map { unsafeBitCast($0, to: SetFn.self) }
        refresh()
    }

    /// The online built-in panel, or nil with the lid closed / on a Mac without one.
    static func builtInDisplayID() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// Re-read the panel's real level; call on screen-parameter changes and when
    /// the menu opens (macOS adjusts it on its own too). `done` runs on the main queue.
    func refresh(done: (() -> Void)? = nil) {
        let genAtStart = targetGeneration  // main thread
        queue.async {
            let id = Self.builtInDisplayID()
            var available = false
            var level = self.targetPercent
            if let id, let getFn = self.getFn {
                var value: Float = -1
                if getFn(id, &value) == 0, value >= 0, value.isFinite {
                    available = true
                    level = clampGain(Int((Double(value) * 100).rounded()))
                }
            }
            DispatchQueue.main.async {
                self.isAvailable = available
                self.displayID = id ?? 0
                self.percent = level
                if self.targetGeneration == genAtStart { self.targetPercent = level }
                done?()
            }
        }
    }

    /// percent += delta (clamped 0-100).
    func nudge(_ delta: Int, done: @escaping (Int) -> Void) {
        targetPercent = clampGain(targetPercent + min(100, max(-100, delta)))
        targetGeneration += 1
        scheduleApply(done: done)
    }

    /// percent = value (clamped 0-100). Rapid calls (slider drag) coalesce.
    func set(_ value: Int, done: @escaping (Int) -> Void) {
        targetPercent = clampGain(value)
        targetGeneration += 1
        scheduleApply(done: done)
    }

    private func scheduleApply(done: @escaping (Int) -> Void) {
        pendingSet?.cancel()
        let target = targetPercent
        let work = DispatchWorkItem { self.applyLocked(target, done: done) }
        pendingSet = work
        queue.async(execute: work)
    }

    /// On `queue` only.
    private func applyLocked(_ newPercent: Int, done: @escaping (Int) -> Void) {
        let p = clampGain(newPercent)
        guard let setFn, displayID != 0 else { return }
        let status = setFn(displayID, Float(p) / 100)
        guard status == 0 else {
            NSLog("KeyDial: built-in brightness write failed (status %d)", status)
            return
        }
        DispatchQueue.main.async {
            self.percent = p
            done(p)
        }
    }
}
