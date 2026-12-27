// SystemOSD.swift: show the macOS-native volume HUD (speaker + 16 chiclets) by
// talking to Apple's private OSD service, the same mechanism MonitorControl uses.
// This is a PRIVATE, unsupported API: it can change or stop working across macOS
// releases. KeyDial keeps its own self-drawn HUD as the default and only calls
// this when the user opts in, so a failure here degrades gracefully to nothing.

import AppKit

enum SystemOSD {
    /// The private image IDs Apple's OSD service understands.
    /// 1 = brightness sun, 3 = speaker with chiclets, 4 = muted speaker.
    private static let brightness: Int64 = 1
    private static let audioSpeaker: Int64 = 3
    private static let audioSpeakerMuted: Int64 = 4

    /// 16 chiclets, the native HUD's own count (MonitorControl's `chicletCount`).
    private static let chicletCount = 16

    /// Whether the private service is expected to be reachable.
    /// NSXPCConnection has no synchronous liveness probe, and creating a
    /// connection succeeds even for a service that is not there (the proxy call
    /// then just fails silently). The mach service is registered by launchd on
    /// every macOS that ships the OSD, so guard on the OS floor instead of
    /// pretending to probe: on anything older the call is a no-op anyway.
    static var isAvailable: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
    }

    /// Show the native volume HUD on the main display. `gain` is 0-100, `muted`
    /// switches to the muted glyph. Best-effort: a private service that's gone
    /// (newer/older macOS, sandbox) simply does nothing.
    static func showVolume(gain: Int, muted: Bool) {
        let image = muted ? audioSpeakerMuted : audioSpeaker
        let filled = UInt32(max(0, min(100, gain)) * chicletCount / 100)
        showImage(image, filledChiclets: filled, totalChiclets: UInt32(chicletCount))
    }

    /// Show the native brightness HUD (sun + chiclets), the same one MonitorControl
    /// pops when it drives an external display. `percent` is 0-100. MonitorControl
    /// rounds to the nearest chiclet for brightness, so we do too: a half-filled
    /// chiclet would otherwise read as an off-by-one level.
    /// `displayID` picks the screen the HUD appears on — with a built-in and an
    /// external panel both attached, the OSD has to land on the one being changed.
    static func showBrightness(percent: Int, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        let clamped = max(0, min(100, percent))
        let filled = UInt32((Double(clamped) / 100.0 * Double(chicletCount)).rounded())
        showImage(brightness, filledChiclets: filled, totalChiclets: UInt32(chicletCount),
                  displayID: displayID)
    }

    private static func showImage(_ image: Int64, filledChiclets: UInt32, totalChiclets: UInt32,
                                  displayID: CGDirectDisplayID = CGMainDisplayID()) {
        let connection = NSXPCConnection(machServiceName: "com.apple.OSDUIHelper", options: [])

        let interface = NSXPCInterface(with: OSDUIHelperProtocol.self)
        connection.remoteObjectInterface = interface
        connection.interruptionHandler = { connection.invalidate() }
        connection.invalidationHandler = { connection.invalidate() }
        connection.resume()

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            connection.invalidate()
        }) as? OSDUIHelperProtocol else {
            connection.invalidate()
            return
        }

        // 0x1F4 = 500 priority, the value MonitorControl uses; 1000 ms until fade.
        proxy.showImage(image, onDisplayID: displayID, priority: 0x1F4,
                        msecUntilFade: 1000, filledChiclets: filledChiclets,
                        totalChiclets: totalChiclets, locked: false)
        // Keep the connection alive long enough for the async message to deliver.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            connection.invalidate()
        }
    }
}

/// The subset of Apple's private `com.apple.OSDUIHelper` protocol we call. Defined
/// locally (like MonitorControl's Bridging-Header) because it's not in any public SDK.
@objc private protocol OSDUIHelperProtocol {
    @objc func showImage(_ arg1: Int64, onDisplayID arg2: UInt32, priority arg3: UInt32,
                         msecUntilFade arg4: UInt32, filledChiclets arg5: UInt32,
                         totalChiclets arg6: UInt32, locked arg7: Bool)
}
