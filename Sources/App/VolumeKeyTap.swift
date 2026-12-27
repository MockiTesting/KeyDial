// VolumeKeyTap.swift: grabs the hardware volume keys with a session CGEventTap.
//
// Media keys arrive as NX_SYSDEFINED (CGEventType 14) system events. We consume
// volume up/down/mute (return nil from the callback) so macOS never shows its
// crossed-out "no volume" HUD, and forward presses to a handler. Requires
// Accessibility trust (AXIsProcessTrusted) or tap creation fails.

import AppKit

// From <IOKit/hidsystem/ev_keymap.h>: not exposed to Swift.
private let NX_KEYTYPE_SOUND_UP: Int64 = 0
private let NX_KEYTYPE_SOUND_DOWN: Int64 = 1
private let NX_KEYTYPE_BRIGHTNESS_UP: Int64 = 2
private let NX_KEYTYPE_BRIGHTNESS_DOWN: Int64 = 3
private let NX_KEYTYPE_MUTE: Int64 = 7
private let NX_SYSDEFINED: UInt32 = 14
private let NX_KEYDOWN: UInt32 = 10
private let NX_SUBTYPE_AUX_CONTROL_BUTTONS: Int16 = 8

final class VolumeKeyTap {
    enum Key {
        case up, down, mute, brightnessUp, brightnessDown
        /// Brightness from an ordinary keyDown — the keys macOS itself binds to
        /// "decrease / increase display brightness" (see SystemHotkeys).
        case hotkeyBrightnessUp, hotkeyBrightnessDown
    }

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// `fine` is true when Shift is held: a request for a small, 1-per-press
    /// adjustment instead of the coarse default step.
    private let handler: (_ key: Key, _ fine: Bool) -> Void

    /// Consulted per event, on the main run loop. When false, volume keys pass
    /// through to macOS untouched: KeyDial only owns them while its daemon is
    /// actually controlling audio.
    var shouldConsume: () -> Bool = { true }

    /// Same idea for the NX media brightness keys: KeyDial owns them whenever it
    /// has a screen to drive, so macOS never steps the built-in panel for a press
    /// we are already routing ourselves.
    var shouldConsumeBrightness: () -> Bool = { false }

    /// Key codes (from the system brightness hotkeys) that mean "dimmer" /
    /// "brighter" when they arrive as a plain keyDown, with the ⌘⌃⌥⇧ bits the
    /// binding requires. Main-thread only, set before/at start; an empty map
    /// makes the keyDown path a pass-through.
    var brightnessHotkeys: [Int64: (key: Key, modifiers: UInt64)] = [:]

    /// Consulted per keyDown, on the main run loop. False leaves F11/F12 (or
    /// whatever the user bound) to macOS, so the system keeps driving the
    /// built-in panel exactly as before.
    var shouldConsumeHotkeyBrightness: () -> Bool = { false }

    /// `handler` is called on the main run loop (where the tap lives); it must
    /// not block: hand real work to another queue.
    init(handler: @escaping (_ key: Key, _ fine: Bool) -> Void) {
        self.handler = handler
    }

    deinit {
        // The callback holds `self` unretained: never let a live tap outlive us.
        stop()
    }

    var isRunning: Bool { tap != nil }

    /// False when the tap is missing OR macOS has disabled it behind our back.
    var isEnabled: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    /// Returns false when the tap can't be created (no Accessibility trust).
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let callback: CGEventTapCallBack = { _, type, cgEvent, refcon in
            let me = Unmanaged<VolumeKeyTap>.fromOpaque(refcon!).takeUnretainedValue()
            return me.handle(type: type, cgEvent: cgEvent)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: CGEventMask(1 << NX_SYSDEFINED) | CGEventMask(1 << NX_KEYDOWN),
                                           callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        tap = port
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        return true
    }

    func stop() {
        guard let port = tap else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        CFMachPortInvalidate(port)
        tap = nil
        runLoopSource = nil
    }

    private func handle(type: CGEventType, cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        // macOS disables a tap it thinks is stalling; re-enable and move on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = tap { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(cgEvent)
        }
        if type.rawValue == NX_KEYDOWN { return handleKeyDown(cgEvent) }
        guard type.rawValue == NX_SYSDEFINED,
              let ev = NSEvent(cgEvent: cgEvent),
              ev.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS
        else { return Unmanaged.passUnretained(cgEvent) }

        // data1 layout: high 16 bits = key code, low 16 = flags;
        // flags bits 8-15 = 0x0A on key-down (repeats included), 0x0B on key-up.
        let data1 = Int64(ev.data1)
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        let isKeyDown = ((data1 & 0xFF00) >> 8) == 0x0A

        let key: Key
        switch keyCode {
        case NX_KEYTYPE_SOUND_UP: key = .up
        case NX_KEYTYPE_SOUND_DOWN: key = .down
        case NX_KEYTYPE_MUTE: key = .mute
        case NX_KEYTYPE_BRIGHTNESS_UP: key = .brightnessUp
        case NX_KEYTYPE_BRIGHTNESS_DOWN: key = .brightnessDown
        default: return Unmanaged.passUnretained(cgEvent)
        }

        let isBrightness = key == .brightnessUp || key == .brightnessDown
        let willConsume = isBrightness ? shouldConsumeBrightness() : shouldConsume()
        guard willConsume else {
            return Unmanaged.passUnretained(cgEvent)
        }
        // Shift → fine (1-per-press) adjustment. Read from the live CGEvent
        // flags, which carry the current modifier state for the media key.
        if isKeyDown { handler(key, cgEvent.flags.contains(.maskShift)) }
        return nil  // consume down AND up so macOS never reacts to the key
    }

    /// The system brightness hotkeys arrive here as ordinary keyDown events.
    /// We take them before macOS's own symbolic hotkey handling can run (this is
    /// a head-insert session tap), so the system never also drives the built-in
    /// panel for the same press.
    private func handleKeyDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        guard !brightnessHotkeys.isEmpty else { return Unmanaged.passUnretained(cgEvent) }
        let code = cgEvent.getIntegerValueField(.keyboardEventKeycode)
        guard let binding = brightnessHotkeys[code] else { return Unmanaged.passUnretained(cgEvent) }
        // Exactly the chord the binding asks for, and nothing else. The same
        // F11/F12 with a different chord belongs to another system hotkey
        // (55/56 are option+F11/F12 on this Mac), so it passes through untouched.
        let flags = cgEvent.flags
        guard flags.rawValue & SystemHotkeys.chordMask == binding.modifiers else {
            return Unmanaged.passUnretained(cgEvent)
        }
        guard shouldConsumeHotkeyBrightness() else { return Unmanaged.passUnretained(cgEvent) }
        // Repeats arrive as keyDown too: a held key ramps, and the target
        // coalescing on the brightness side keeps that smooth.
        handler(binding.key, flags.contains(.maskShift))
        return nil
    }
}
