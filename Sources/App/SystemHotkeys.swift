// SystemHotkeys.swift: the key codes macOS itself binds to "decrease / increase
// display brightness" (symbolic hotkeys 53 and 54), read live from the system's
// own preferences.
//
// Why read them instead of hardcoding F11/F12: those two hotkeys are the only
// brightness keys this Mac has when the keyboard has no brightness layer of its
// own (a 75% board like the NUT75 has no F13-F15, which is what MonitorControl
// falls back to). Reading the binding means KeyDial follows whatever the user set
// in System Settings > Keyboard > Shortcuts, exactly like the system would.
//
// The modifiers stored there use the same bit layout as CGEventFlags, so the
// ⌘⌃⌥⇧ bits can be compared directly. The Fn bit (0x800000) is deliberately
// dropped: macOS records it for every F-key binding, but whether a third-party
// keyboard actually sets it on the keyDown event varies, so matching it would
// make the key look unbound on some boards.

import AppKit

enum SystemHotkeys {
    /// One hotkey's key code plus the ⌘⌃⌥⇧ bits it requires.
    struct Binding {
        let keyCode: Int64
        /// Only ⌘ ⌃ ⌥ ⇧ — the Fn bit and everything else are masked out.
        let modifiers: UInt64
    }

    /// ⌘ ⌃ ⌥ ⇧ in CGEventFlags terms.
    static let chordMask: UInt64 =
        CGEventFlags.maskCommand.rawValue | CGEventFlags.maskControl.rawValue
        | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue

    /// "Decrease display brightness" (symbolic hotkey 53). Falls back to F11 when
    /// the preferences can't be read, so the feature still works on a Mac where
    /// cfprefsd refuses the copy.
    static var brightnessDown: Binding {
        binding(53) ?? Binding(keyCode: 103, modifiers: 0)
    }

    /// "Increase display brightness" (symbolic hotkey 54). Falls back to F12.
    static var brightnessUp: Binding {
        binding(54) ?? Binding(keyCode: 111, modifiers: 0)
    }

    private static func binding(_ id: Int) -> Binding? {
        guard let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                                   "com.apple.symbolichotkeys" as CFString) as? [String: Any],
              let entry = all[String(id)] as? [String: Any],
              let value = entry["value"] as? [String: Any],
              let params = value["parameters"] as? [Any], params.count >= 3,
              let keyCode = (params[1] as? NSNumber)?.int64Value, keyCode >= 0,
              let modifiers = (params[2] as? NSNumber)?.uint64Value
        else { return nil }
        return Binding(keyCode: keyCode, modifiers: modifiers & chordMask)
    }
}
