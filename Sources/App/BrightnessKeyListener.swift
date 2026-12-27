// BrightnessKeyListener.swift: HID-level brightness keys.
//
// macOS only turns the brightness keys into NX media-key events when it has a
// display whose brightness it can drive itself. With the lid closed on an
// external DDC monitor it has none, so it drops them and no event tap can ever
// see them. This listener reads the keyboard's raw HID reports instead, which
// arrive regardless.
//
// Apple keyboards do not report brightness as such: F1/F2 come in as plain
// keyboard usages (0x07/0x3A, 0x3B) and macOS remaps them host-side. Other
// keyboards emit real Consumer brightness usages. We handle both. Listening
// (not consuming) is fine: on these setups nothing else reacts to the keys.
//
// The caller gates this route on "no built-in panel on screen" (see
// KeyDialApp): while macOS has its own panel to drive, it turns these same
// keys into NX media-key events that the event tap already takes, so acting
// here as well would apply one press twice — at two different step sizes,
// which reads as the brightness jumping. HID only matters for the lid-closed
// setup, where macOS drops the keys and nothing else can see them.
// Needs the Input Monitoring permission. Only the menu's Enable Brightness Keys row asks
// for it (requestAccess), so a Mac without an external monitor never sees that dialog.

import Foundation
import IOKit.hid

final class BrightnessKeyListener {
    private var manager: IOHIDManager?
    private let onKey: (_ up: Bool) -> Void
    /// Apple keyboards report Fn as its own bit, separate from the key itself.
    private var isFnHeld = false

    /// `onKey` is called on the main run loop for every brightness press (true = up).
    init(onKey: @escaping (_ up: Bool) -> Void) {
        self.onKey = onKey
    }

    /// Whether Input Monitoring is granted (drives the menu affordance).
    static var accessGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    /// Triggers the Input Monitoring prompt and registers the app in the list.
    @discardableResult
    static func requestAccess() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    var isRunning: Bool { manager != nil }

    /// Safe to call repeatedly: it's a no-op once open, and silently waits while the
    /// Input Monitoring permission is still missing (the open would fail anyway).
    func start() {
        guard manager == nil, Self.accessGranted else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Keyboards only. Matching every device tries to open the mic, Stream
        // Deck, etc., and some are held exclusively by other apps, which fails the
        // whole open. The brightness keys are on a keyboard regardless.
        IOHIDManagerSetDeviceMatching(m, [
            kIOHIDDeviceUsagePageKey: 0x01,  // Generic Desktop
            kIOHIDDeviceUsageKey: 0x06,      // Keyboard
        ] as CFDictionary)
        // Match the six elements we actually act on, not their whole usage pages.
        // A page-level match on 0x07 (258 usages on the built-in keyboard) made
        // every key press and release on the machine enter our main-thread
        // callback just to be discarded; an element-level match keeps ordinary
        // typing out of here entirely.
        //   0x07/0x3A,0x3B  F1, F2 — Apple keyboards report brightness as plain keys
        //   0x0C/0x6F,0x70  Display Brightness Increment / Decrement — other keyboards
        //   0xFF/0x03       Fn bit, TopCase (older Apple keyboards)
        //   0xFF01/0x03     Fn bit, AppleVendorKeyboard (2021+ Globe keyboards)
        IOHIDManagerSetInputValueMatchingMultiple(m, [
            [kIOHIDElementUsagePageKey: 0x07, kIOHIDElementUsageKey: 0x3A],
            [kIOHIDElementUsagePageKey: 0x07, kIOHIDElementUsageKey: 0x3B],
            [kIOHIDElementUsagePageKey: 0x0C, kIOHIDElementUsageKey: 0x6F],
            [kIOHIDElementUsagePageKey: 0x0C, kIOHIDElementUsageKey: 0x70],
            [kIOHIDElementUsagePageKey: 0xFF, kIOHIDElementUsageKey: 0x03],
            [kIOHIDElementUsagePageKey: 0xFF01, kIOHIDElementUsageKey: 0x03],
        ] as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            guard let ctx else { return }
            Unmanaged<BrightnessKeyListener>.fromOpaque(ctx).takeUnretainedValue().handle(value)
        }, ctx)
        // commonModes, not defaultMode: defaultMode stops delivering while a
        // menu is open.
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        // Without Input Monitoring the open fails. Drop the manager rather than
        // storing a dead one, or the guard above would block every later retry.
        // Exclusive-access means some other keyboard-like device is held by
        // another app; the ones that did open still deliver, so keep going.
        let opened = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess || opened == kIOReturnExclusiveAccess else {
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(),
                                              CFRunLoopMode.commonModes.rawValue)
            NSLog("KeyDial: HID listener open failed (0x%x, Input Monitoring granted=%d): watchdog will retry",
                  UInt32(bitPattern: opened), Self.accessGranted ? 1 : 0)
            return
        }
        manager = m
    }

    func stop() {
        guard let m = manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
    }

    deinit { stop() }

    /// F1/F2 mean brightness only when Fn matches macOS's own rule: with "use
    /// F1, F2 as standard function keys" off (the default), bare F1 is
    /// brightness and Fn+F1 is a real F1. With it on, it's the other way round.
    private var isBrightnessIntent: Bool {
        isFnHeld == UserDefaults.standard.bool(forKey: "com.apple.keyboard.fnState")
    }

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let isPressed = IOHIDValueGetIntegerValue(value) == 1

        if usage == 0x03, page == 0xFF || page == 0xFF01 {  // Apple Fn key (TopCase / Globe)
            isFnHeld = isPressed
            return
        }
        guard isPressed else { return }  // press only, not release

        switch (page, usage) {
        case (0x07, 0x3A): if isBrightnessIntent { onKey(false) }  // F1, down
        case (0x07, 0x3B): if isBrightnessIntent { onKey(true) }   // F2, up
        case (0x0C, 0x70): onKey(false)  // Display Brightness Decrement
        case (0x0C, 0x6F): onKey(true)   // Display Brightness Increment
        default: break
        }
    }
}
