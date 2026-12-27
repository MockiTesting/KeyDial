// DDC.swift: external-monitor brightness over DDC/CI (Apple Silicon), for the
// CLI. Pure IOKit + Foundation (no AppKit), so it links into keydial-helper.
//
// DDC writes need NO permission (unlike key capture), which is the whole point:
// bind your brightness keys to `keydial brightness up/down` from any hotkey tool
// and it just works. Talks to every external DCPAVServiceProxy via IOAVService,
// writing VCP 0x10 (luminance). All external displays move together.
//
// ~/.config/keydial/brightness.json + brightness.lock are the shared contract: the menu-bar
// app writes the same file under the same lock on every apply, so both step from one value.

import Foundation
import IOKit

enum DDC {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias TransferFn = @convention(c)
        (CFTypeRef?, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static func sym(_ name: String) -> UnsafeMutableRawPointer? {
        for path in ["/System/Library/Frameworks/IOKit.framework/IOKit",
                     "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"] {
            if let handle = dlopen(path, RTLD_NOW), let s = dlsym(handle, name) { return s }
        }
        return nil
    }
    private static let create = sym("IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateFn.self) }
    private static let writeI2C = sym("IOAVServiceWriteI2C").map { unsafeBitCast($0, to: TransferFn.self) }
    private static let readI2C = sym("IOAVServiceReadI2C").map { unsafeBitCast($0, to: TransferFn.self) }

    /// Last percent we set, so relative up/down survive a monitor that won't
    /// answer DDC reads. Same ~/.config/keydial home as the audio contract
    /// (brightness.json, read/written through ControlFile.swift).

    static var isSupported: Bool { create != nil && writeI2C != nil }
    /// What a set or nudge did. writeFailed carries the last IOReturn when no
    /// display accepted the write, so the CLI can say so instead of claiming success.
    enum Outcome {
        case applied(Int)
        case noDisplay
        case writeFailed(IOReturn)
    }

    /// All external displays' AV services (empty on Intel / no external / no API).
    private static func services() -> [CFTypeRef] {
        guard let create else { return [] }
        var iter = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("DCPAVServiceProxy"),
                                           &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [CFTypeRef] = []
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            let location = IORegistryEntryCreateCFProperty(svc, "Location" as CFString,
                                                           kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External",
                  let av = create(kCFAllocatorDefault, svc)?.takeRetainedValue() else { continue }
            out.append(av)
        }
        return out
    }

    /// Hold an exclusive cross-process lock for a brightness read-modify-write,
    /// so overlapping `keydial brightness` invocations (a held/autorepeated key,
    /// the marketed hotkey path) don't collapse steps or drive concurrent I2C to
    /// the same chip. The shared bounded wait (ControlFile.swift) means a stopped
    /// holder cannot block this forever. Fail-open: proceed unlocked on timeout.
    private static func withLock<T>(_ body: () -> T) -> T {
        withBrightnessLock(body)
    }

    /// Cached last-set percent, or nil if none yet. Shared with the menu-bar app:
    /// readBrightnessPercent/writeBrightnessPercent live in ControlFile.swift.
    private static func cachedPercent() -> Int? { readBrightnessPercent() }

    /// Current brightness 0-100: the monitor's own value if it answers a read,
    /// else the cached last-set value, else 50.
    static func current() -> Int { withLock { currentUnlocked() } }
    private static func currentUnlocked() -> Int {
        if let av = services().first, let (cur, max) = readLuminance(av), max > 0 {
            return clampGain(Int((Double(cur) / Double(max) * 100).rounded()))
        }
        return cachedPercent() ?? 50
    }

    /// Set 0-100 on every external display.
    static func set(percent: Int) -> Outcome { withLock { applyUnlocked(percent) } }
    private static func applyUnlocked(_ percent: Int) -> Outcome {
        let svcs = services()
        guard !svcs.isEmpty else { return .noDisplay }
        let pct = clampGain(percent)
        var accepted = false
        var lastError = IOReturn(KERN_SUCCESS)
        // 0-100 maps onto the monitor's own 0..max (usually 100).
        for av in svcs {
            var max = readLuminance(av)?.1 ?? 100
            if max <= 0 { max = 100 }  // a monitor replying max=0 would pin brightness to 0
            let r = writeLuminance(av, value: Int((Double(pct) / 100 * Double(max)).rounded()))
            if r == KERN_SUCCESS { accepted = true } else { lastError = r }
            usleep(20_000)
        }
        // Keep the cache on the last level a monitor actually took, so later steps don't jump.
        guard accepted else { return .writeFailed(lastError) }
        // Publish the level so a menu open reflects it instantly. writeBrightnessPercent
        // (ControlFile.swift) creates ~/.config/keydial if the CLI runs first on a fresh
        // machine and writes via a swept temp name + rename: the shared path every other
        // ~/.config/keydial writer uses.
        writeBrightnessPercent(pct)
        return .applied(pct)
    }

    static func nudge(_ delta: Int) -> Outcome {
        // Whole read-modify-write under one NON-blocking lock (tryWithBrightnessLock).
        // Base the step on the cached last-set value (consistent under a held key),
        // reading the monitor only when there's no cache yet. If another invocation
        // already holds the lock, skip rather than queue a blocked process: return the
        // cached level so the caller still prints a sane value.
        if let outcome = tryWithBrightnessLock({ applyUnlocked((cachedPercent() ?? currentUnlocked()) + delta) }) {
            return outcome
        }
        return cachedPercent().map { .applied($0) } ?? .noDisplay
    }

    // MARK: DDC/CI over I2C (chip 0x37, register 0x51)

    private static func readLuminance(_ av: CFTypeRef) -> (Int, Int)? {
        guard let writeI2C, let readI2C else { return nil }
        var request: [UInt8] = [0x82, 0x01, 0x10, 0]
        request[3] = 0x6E ^ 0x51 ^ request[0] ^ request[1] ^ request[2]
        for _ in 0..<3 {
            let wrote = request.withUnsafeMutableBytes { writeI2C(av, 0x37, 0x51, $0.baseAddress!, 4) }
            usleep(40_000)
            var reply = [UInt8](repeating: 0, count: 12)
            let read = reply.withUnsafeMutableBytes { readI2C(av, 0x37, 0x51, $0.baseAddress!, 12) }
            if wrote == KERN_SUCCESS, read == KERN_SUCCESS, reply[2] == 0x02, reply[4] == 0x10 {
                return (Int(reply[8]) << 8 | Int(reply[9]), Int(reply[6]) << 8 | Int(reply[7]))
            }
            usleep(50_000)
        }
        return nil
    }

    private static func writeLuminance(_ av: CFTypeRef, value: Int) -> IOReturn {
        guard let writeI2C else { return IOReturn(KERN_FAILURE) }
        let v = UInt16(clamping: value)
        var data: [UInt8] = [0x84, 0x03, 0x10, UInt8(v >> 8), UInt8(v & 0xFF), 0]
        data[5] = 0x6E ^ 0x51 ^ data[0] ^ data[1] ^ data[2] ^ data[3] ^ data[4]
        return data.withUnsafeMutableBytes { writeI2C(av, 0x37, 0x51, $0.baseAddress!, 6) }
    }
}
