// BuiltIn.swift: the MacBook panel's brightness, for the CLI (keydial-helper).
//
// The external monitors go through DDC (DDC.swift); the built-in panel has no DDC, so it
// is driven through Apple's private DisplayServices framework — the same two entry points
// the menu-bar app uses (Sources/App/BuiltInBrightness.swift). The symbols are resolved
// with dlopen/dlsym at runtime, so a macOS release that drops them turns the feature off
// instead of breaking the launch. No permission is needed, which is the whole point: bind
// `keydial brightness up --display internal` to any hotkey tool and it just works.
//
// PRIVATE API, unsupported: it can change or stop working across macOS releases. The panel
// is only driven while it is actually online (lid open); a closed-lid setup reports
// .noDisplay and the CLI says so instead of pretending it worked.

import CoreGraphics
import Foundation

enum BuiltIn {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetFn.self) }

    /// False when this macOS no longer exposes the DisplayServices entry points.
    static var isSupported: Bool { getFn != nil && setFn != nil }

    /// What a set or nudge did, so the CLI can tell the truth instead of printing a
    /// level the panel never took.
    enum Outcome {
        case applied(Int)
        case noDisplay     // lid closed, or a Mac without a built-in panel
        case unsupported   // the private symbols are gone on this macOS
        case failed(Int32) // DisplayServices refused the write
    }

    /// The online built-in panel, or nil with the lid closed / on a Mac without one.
    static func displayID() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// The panel's real level 0-100, or nil when it cannot be read (no panel, or the
    /// framework refuses). macOS owns this value: auto-brightness and the Displays pane
    /// move it behind our back, so it is always re-read rather than cached.
    static func current() -> Int? {
        guard let getFn, let id = displayID() else { return nil }
        var value: Float = -1
        guard getFn(id, &value) == 0, value >= 0, value.isFinite else { return nil }
        return clampGain(Int((Double(value) * 100).rounded()))
    }

    /// Set 0-100 on the built-in panel.
    static func set(percent: Int) -> Outcome {
        guard let setFn else { return .unsupported }
        guard let id = displayID() else { return .noDisplay }
        let p = clampGain(percent)
        let status = setFn(id, Float(p) / 100)
        guard status == 0 else { return .failed(status) }
        return .applied(p)
    }

    /// percent += delta from the panel's own current level (reads are reliable here,
    /// unlike DDC, so no cache is involved). The whole read-modify-write runs under the
    /// NON-blocking brightness lock: a held key spawns one process per repeat, and
    /// skipping a redundant step is correct because the lock holder is already moving
    /// brightness the same way. Returns the level it actually applied.
    static func nudge(_ delta: Int) -> Outcome {
        guard isSupported else { return .unsupported }
        guard let id = displayID() else { return .noDisplay }
        let stepped = tryWithBrightnessLock { () -> Outcome in
            guard let getFn, let setFn else { return .unsupported }
            var value: Float = -1
            let base = (getFn(id, &value) == 0 && value >= 0 && value.isFinite)
                ? Int((Double(value) * 100).rounded()) : 50
            let p = clampGain(base + min(100, max(-100, delta)))
            let status = setFn(id, Float(p) / 100)
            guard status == 0 else { return .failed(status) }
            return .applied(p)
        }
        // Another invocation holds the lock: report the level as it stands now.
        return stepped ?? (current().map { .applied($0) } ?? .noDisplay)
    }
}
