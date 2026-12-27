// KeyDialApp.swift: the KeyDial menu-bar app. It grabs the hardware volume keys
// (VolumeKeyTap), shows the live level in the menu bar + a dropdown slider, renders one row
// per app that is producing audio right now, and pops a HUD on every level change
// (HUDWindow). All state comes from the daemon's status.json; all changes go through the
// shared atomic control.json writers in Sources/Shared/ControlFile.swift: the exact code the
// CLI uses.
//
// Build: ./build.sh (bundles the daemon into KeyDial.app).

import AppKit
import ServiceManagement

@main
enum KeyDialMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // menu-bar only, no Dock icon
        let delegate = AppDelegate()
        app.delegate = delegate
        // NSApplication does not retain its delegate; keep it alive explicitly
        // (ARC may release a local after its last use, even mid-run()).
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let step = 6  // % per key press: matches the CLI
    private static let fineStep = 1  // % per key press when Shift is held (small adjust)
    private static let softwareVolumeTip = "100% 表示音量不变；50% 会降低 25 dB；0% 为静音。"
        + "高于 0% 时，每 1 个百分点对应 0.5 dB。"
    private static let volumeSliderTip = "适用于没有独立音量控制的输出设备：" + softwareVolumeTip
        + "\n有独立音量控制的输出设备按设备自身刻度调节。"
        + "\n提示：按住 Shift 再按音量键，可每次只调节 1 个百分点。"
    private static let launchAgentLabel = "com.mockitesting.keydial"

    private var statusItem: NSStatusItem!
    private var slider: NSSlider!
    /// The live level, right of the volume slider next to the glyph. It belongs
    /// to that row, not to the header: a percentage in the header reads as a
    /// global figure for the whole app, and it is the one thing the slider means.
    private var volumeLevelLabel: NSTextField!
    /// Same for the two brightness rows, so all three sliders can share one
    /// column layout (see `levelRow`).
    private var brightnessLevelLabel: NSTextField!
    private var builtInBrightnessLevelLabel: NSTextField!
    private var muteItem: NSMenuItem!
    private var deviceItem: NSMenuItem!
    private var conflictItem: NSMenuItem!
    private var grabKeysItem: NSMenuItem!
    private var fixPermissionItem: NSMenuItem!
    private var accessibilityItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var systemOSDItem: NSMenuItem!
    private var grabBrightnessItem: NSMenuItem!
    private var followMouseItem: NSMenuItem!
    private var inputMonitoringItem: NSMenuItem!
    private var brightnessItem: NSMenuItem!
    private var builtInBrightnessItem: NSMenuItem!

    private let isOutsideApplications: Bool = {
        let url = Bundle.main.bundleURL
        if url.path.contains("/AppTranslocation/") { return true }
        // A mounted disk image is read-only; a copy on a writable external drive is fine.
        return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }()

    private var keyTap: VolumeKeyTap?
    private var statusWatcher: StatusWatcher!
    private var hud: HUDWindow!
    private var axRetryTimer: Timer?
    private var brightnessSlider: NSSlider!
    private var builtInBrightnessSlider: NSSlider!

    /// External-monitor brightness over DDC (no daemon involved).
    private let ddc = DDCBrightness()
    /// The MacBook's own panel, through DisplayServices. Unavailable with the
    /// lid closed or on a Mac without a built-in display.
    private let builtIn = BuiltInBrightness()
    /// Remembered, so turning it off sticks across launches (otherwise the
    /// permission prompt and the warning badge come back every login).
    private var wantsBrightnessGrab = UserDefaults.standard.object(forKey: "grabBrightnessKeys") as? Bool ?? true
    /// MonitorControl's default routing: the brightness keys drive whichever
    /// screen the mouse is on. Off restores the original rule: only ever the external
    /// DDC display, and only while macOS has no built-in panel of its own to drive.
    private var wantsMouseRouting = UserDefaults.standard.object(forKey: "brightnessKeysFollowMouse") as? Bool ?? true
    /// HID route for keyboards whose brightness keys never become NX media-key
    /// events (e.g. Logitech), and for the lid-closed setup where macOS drops
    /// the keys entirely.
    private var brightnessKeys: BrightnessKeyListener?
    /// Brightness HUD coalescing. Every `hud.show(brightnessPercent:)` opens a
    /// fresh OSD XPC connection that lives ~1.5 s, and both a continuous slider
    /// drag and a held key fire far faster than that. Keep the newest value and
    /// flush it at ~20 Hz, so a drag never stacks dozens of live connections and
    /// the final value still lands after the last change.
    private var pendingBrightnessHUD: Int?
    private var pendingBrightnessHUDDisplay: CGDirectDisplayID = 0
    private var brightnessHUDFlush: DispatchWorkItem?

    private var daemon: Process?
    private var daemonRetryTimer: Timer?
    private var lastStatusRunning = false
    private var lastPipelineOK = false
    private var lastShownGain = 100
    private var lastShownMuted = false
    private var isQuitting = false
    /// True while the menu is on screen, so an async update never inserts a
    /// row under the user's pointer mid-click.
    private var isMenuOpen = false
    private var wantsKeyGrab = UserDefaults.standard.object(forKey: "grabVolumeKeys") as? Bool ?? true
    /// Why the pipeline is down, from status.json ("render stalled", "no-device", ...).
    private var lastReason = ""
    /// An app that re-captures system audio is running (Conflicts.captureRivals).
    private var isCaptureRivalRunning = false
    /// The Accessibility repair ran this session; only then offer the Settings pane too.
    private var didAttemptAXFix = false
    /// Last (gain, muted) seen running: HUD fires only when the level moves.
    private var lastLevel: (gain: Int, muted: Bool)?

    /// Control writes happen off the main thread (tap callback + UI must not block on IO).
    private let writeQueue = DispatchQueue(label: "com.mockitesting.keydial.menubar.write", qos: .userInitiated)

    /// The running build's version, straight from Info.plist. Never hardcoded:
    /// troubleshooting a stale permission grant depends on knowing which build
    /// this is. Falls back to 0.0.0 only when run unbundled (no Info.plist).
    private static let appVersion =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    /// The app icon itself, scaled down for the menu header, so the dropdown shows exactly
    /// the icon in the Dock/Launchpad instead of a second, different mark. Falls back to the
    /// drawn dial when the bundle has no icon (running unbundled).
    private static let menuBarLogo: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            image.isTemplate = false
            image.size = NSSize(width: 22, height: 22)
            return image
        }
        let image = MenuBarIcon.image(pointSize: 22)
        return image
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First, before anything starts from this copy: a disk-image copy that spawned the
        // daemon would hold daemon.lock, and the intro below is shown only once.
        if offerMoveToApplications() { return }
        // Fixed width, sized once for the widest normal text ("100%" / "已静音"): a
        // variable-length item reflows the whole menu-bar right side on every step, and
        // even a fixed one jitters when AppKit centres an image+title pair of changing
        // width. MenuBarIcon.statusImage pins the dial and the text's left edge instead.
        statusItem = NSStatusBar.system.statusItem(withLength: MenuBarIcon.itemWidth(for: ""))
        statusItem.menu = buildMenu()
        renderStatusItem()

        hud = HUDWindow()
        showPermissionIntroOnce()
        ensureDaemon()
        // Recover a missing daemon while status shows it down (covers crashes,
        // and spawn races; the daemon's own flock makes a redundant spawn harmless,
        // since it waits to take over rather than run a second engine).
        daemonRetryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.isQuitting, !self.lastStatusRunning else { return }
            self.ensureDaemon()
        }

        statusWatcher = StatusWatcher { [weak self] status in self?.statusChanged(status) }
        statusWatcher.start()

        setupKeyTap(promptIfNeeded: true)
        startKeyTapWatchdog()

        // Displays come and go: re-enumerate the DDC targets and the built-in
        // panel when they do (closing the lid takes the panel offline).
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.ddc.rediscover()
            self?.builtIn.refresh()
        }

        // The brightness keys we reuse are the ones macOS itself binds (symbolic
        // hotkeys 53/54). Re-read them whenever the user may have changed them:
        // that means coming back from System Settings, not a timer.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshBrightnessHotkeys()
        }

        // Brightness keys, HID route. This is the fallback for the lid-closed
        // setup only: while a built-in panel is on screen macOS turns these very
        // keys into NX media-key events, which the event tap already consumes
        // and routes by mouse. Acting here too would apply one press twice, at
        // two different step sizes (6% via DDC/DisplayServices plus macOS's own
        // 1/16), which is what made Fn+F1/F2 look like it jumps instead of
        // stepping. With the lid closed macOS has no panel to drive, drops the
        // keys, and this is the only route left.
        brightnessKeys = BrightnessKeyListener { [weak self] up in
            guard let self, self.wantsBrightnessGrab, self.brightnessTarget() != nil,
                  !Self.builtInDisplayActive() else { return }
            // Shift → fine (1%) adjustment, matching the volume keys. The HID
            // callback carries no modifier, so read the live global state here.
            let step = NSEvent.modifierFlags.contains(.shift) ? Self.fineStep : Self.step
            self.nudgeBrightness(up ? step : -step)
        }
        brightnessKeys?.start()
    }

    /// Which screen a brightness key press should drive, or nil when KeyDial
    /// must leave the key to macOS. This is MonitorControl's routing
    /// (`DisplayManager.getAffectedDisplays`, mouse mode) applied to KeyDial's
    /// two targets; `wantsMouseRouting == false` restores the conservative rule.
    private enum BrightnessTarget { case builtIn, external }

    private func brightnessTarget() -> BrightnessTarget? {
        let externalOK = ddc.isAvailable
        let builtInOK = builtIn.isAvailable
        guard externalOK || builtInOK else { return nil }
        guard wantsMouseRouting else {
            // macOS owns the keys while it has a built-in panel.
            return externalOK && !Self.builtInDisplayActive() ? .external : nil
        }
        if let id = Self.displayIDUnderMouse() {
            if CGDisplayIsBuiltin(id) != 0, builtInOK { return .builtIn }
            if CGDisplayIsBuiltin(id) == 0, externalOK { return .external }
        }
        // The mouse is on a screen we can't drive (or no screen matched):
        // prefer the external display, that is what the keys are for here.
        return externalOK ? .external : .builtIn
    }

    /// The display the mouse pointer is on — `NSEvent.mouseLocation` is in
    /// screen coordinates, the same test MonitorControl uses for its mouse mode.
    private static func displayIDUnderMouse() -> CGDirectDisplayID? {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        guard let screen else { return nil }
        return screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// The screen the brightness HUD should appear on for a target: the display
    /// under the mouse for the external monitors (they move together, so "the
    /// one the user is looking at" is the best guess), the panel itself for the
    /// built-in one.
    private func hudDisplayID(for target: BrightnessTarget) -> CGDirectDisplayID {
        switch target {
        case .builtIn: return builtIn.displayID
        case .external:
            if let id = Self.displayIDUnderMouse(), CGDisplayIsBuiltin(id) == 0 { return id }
            return CGMainDisplayID()
        }
    }

    /// Re-read the system brightness hotkeys into the live event tap. Cheap and
    /// idempotent; safe to call when no tap exists yet.
    private func refreshBrightnessHotkeys() {
        var map: [Int64: (key: VolumeKeyTap.Key, modifiers: UInt64)] = [:]
        let down = SystemHotkeys.brightnessDown
        let up = SystemHotkeys.brightnessUp
        map[down.keyCode] = (.hotkeyBrightnessDown, down.modifiers)
        map[up.keyCode] = (.hotkeyBrightnessUp, up.modifiers)
        keyTap?.brightnessHotkeys = map
    }

    /// True while any built-in panel is on screen. macOS owns the brightness keys
    /// in that case, so KeyDial leaves them alone and only drives external DDC
    /// displays from the menu slider / CLI.
    private static func builtInDisplayActive() -> Bool {
        NSScreen.screens.contains { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) != 0
        }
    }

    /// Offer to move a copy running from a disk image into /Applications, the only place a
    /// login item can point at reliably. True when the move started and this copy is quitting.
    private func offerMoveToApplications() -> Bool {
        guard isOutsideApplications else { return false }
        let alert = NSAlert()
        alert.messageText = "要将 KeyDial 移到“应用程序”文件夹吗？"
        alert.informativeText = "只有在“应用程序”文件夹中，KeyDial 才能在登录时自动启动。"
        alert.addButton(withTitle: "移到应用程序")
        alert.addButton(withTitle: "暂不")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        let target = URL(fileURLWithPath: "/Applications/KeyDial.app")
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            let confirm = NSAlert()
            confirm.messageText = "要替换“应用程序”中现有的 KeyDial 吗？"
            confirm.informativeText = "那里的副本会被移到废纸篓。如果它正在运行，会先退出。"
            confirm.addButton(withTitle: "替换")
            confirm.addButton(withTitle: "取消")
            guard confirm.runModal() == .alertFirstButtonReturn else { return false }
        }
        // Any other running copy keeps daemon.lock, and the moved copy's engine would only
        // wait behind it, so every other copy must be gone before the move.
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        if others.contains(where: { !$0.isTerminated }) {
            return moveFailed("另一个 KeyDial 仍在运行。请从它的菜单中退出，然后重新打开此副本。")
        }
        // Copy next to the target first, so a failed copy never costs the working install.
        let staging = URL(fileURLWithPath: "/Applications/.KeyDial-moving-\(me).app")
        var isStaged = false
        do {
            try fm.copyItem(at: Bundle.main.bundleURL, to: staging)
            isStaged = true
            if fm.fileExists(atPath: target.path) { try fm.trashItem(at: target, resultingItemURL: nil) }
            try fm.moveItem(at: staging, to: target)
        } catch {
            // A half-copied staging bundle is useless; a complete one is kept only when the
            // old copy is already in the Trash, because then it is the only copy left.
            if !isStaged || fm.fileExists(atPath: target.path) { try? fm.removeItem(at: staging) }
            return moveFailed("\(error.localizedDescription) 请手动将 KeyDial 拖入“应用程序”文件夹，再从那里打开。")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: target, configuration: config) { _, error in
            DispatchQueue.main.async {
                // This copy set nothing up, so it quits either way; on a failed launch it says why first.
                if let error {
                    _ = self.moveFailed("KeyDial 已在“应用程序”文件夹中，但未能打开"
                        + "（\(error.localizedDescription)）。请从“应用程序”中打开它。")
                }
                NSApp.terminate(nil)
            }
        }
        return true
    }

    private func moveFailed(_ reason: String) -> Bool {
        let failed = NSAlert()
        failed.messageText = "无法移动 KeyDial"
        failed.informativeText = reason
        failed.runModal()
        return false
    }

    private func showPermissionIntroOnce() {
        guard !UserDefaults.standard.bool(forKey: "shownPermissionIntro"), !AXIsProcessTrusted() else { return }
        UserDefaults.standard.set(true, forKey: "shownPermissionIntro")
        let alert = NSAlert()
        alert.messageText = "KeyDial 需要两项权限"
        alert.informativeText = "“辅助功能”权限让 KeyDial 可以使用你的音量键。"
            + "“系统音频录制”权限让 KeyDial 可以调节声音的音量。"
            + "KeyDial 不会录制或保存任何声音。"
        alert.addButton(withTitle: "继续")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Opening KeyDial again while it runs shows its menu; a windowless app would
    /// otherwise give no sign that it is running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Still nil while a disk-image copy moves itself to Applications.
        guard let item = statusItem else { return false }
        // Deferred so the menu's tracking loop does not run inside the reopen event.
        DispatchQueue.main.async {
            if item.button?.window?.occlusionState.contains(.visible) == true {
                item.button?.performClick(nil)
            } else {
                // The icon is hidden behind the notch or a full menu bar.
                item.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            }
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        keyTap?.stop()
        brightnessKeys?.stop()
        statusWatcher?.stop()  // nil when a disk-image copy quits right after moving itself
        axRetryTimer?.invalidate()
        daemonRetryTimer?.invalidate()
        writeQueue.sync {}  // drain pending control.json writes before we go
        if let d = daemon, d.isRunning { d.terminate() }  // daemon fails open on SIGTERM
    }

    // MARK: menu

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        // Header: knob mark + name + build, nothing else. The level used to sit on
        // the right here; it now lives next to the slider it describes.
        let headerItem = NSMenuItem()
        headerItem.isEnabled = false
        let header = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 34))
        let logoView = NSImageView(frame: NSRect(x: 14, y: 6, width: 22, height: 22))
        if let logo = Self.menuBarLogo?.copy() as? NSImage {
            logo.size = NSSize(width: 22, height: 22)
            logoView.image = logo
        }
        let nameLabel = NSTextField(labelWithString: "KeyDial")
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        // Fit the name so the version can sit right after it, instead of after
        // a fixed 130pt of empty space.
        nameLabel.sizeToFit()
        nameLabel.setFrameOrigin(NSPoint(x: 42, y: 9))
        // Which build is running, dimmed next to the name: it belongs to the
        // app's identity, not to the actions below.
        let versionLabel = NSTextField(labelWithString: "v\(Self.appVersion)")
        versionLabel.font = .systemFont(ofSize: 11)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.sizeToFit()
        versionLabel.setFrameOrigin(NSPoint(x: nameLabel.frame.maxX + 6, y: 10))
        header.addSubview(logoView)
        header.addSubview(nameLabel)
        header.addSubview(versionLabel)
        headerItem.view = header
        menu.addItem(headerItem)

        menu.addItem(.separator())

        // Volume row, built by the same factory as the brightness rows: three
        // identical rows read as one control group, and a caption or value of a
        // different width can never move a track out of line with the others.
        let sliderItem = NSMenuItem()
        sliderItem.view = levelRow(label: "音量", tooltip: Self.volumeSliderTip,
                                   symbol: "speaker.wave.3.fill",
                                   slider: &slider, level: &volumeLevelLabel,
                                   action: #selector(sliderMoved(_:)))
        menu.addItem(sliderItem)

        // Brightness rows: one per panel, labelled so two identical sliders are
        // never ambiguous. Each is hidden when its display can't be driven.
        brightnessItem = NSMenuItem()
        brightnessItem.view = levelRow(label: "外屏", tooltip:
            "外接显示器亮度（DDC）。所有外接屏一起调节。",
            symbol: "sun.max.fill",
            slider: &brightnessSlider, level: &brightnessLevelLabel,
            action: #selector(brightnessSliderMoved(_:)))
        brightnessItem.isHidden = true
        menu.addItem(brightnessItem)

        builtInBrightnessItem = NSMenuItem()
        builtInBrightnessItem.view = levelRow(label: "内屏", tooltip:
            "MacBook 屏幕亮度。合盖后这块屏不在线，此行会自动隐藏。",
            symbol: "sun.max.fill",
            slider: &builtInBrightnessSlider, level: &builtInBrightnessLevelLabel,
            action: #selector(builtInBrightnessSliderMoved(_:)))
        builtInBrightnessItem.isHidden = true
        menu.addItem(builtInBrightnessItem)

        // No key equivalent: ⌘M reads as the system Minimize shortcut, and the
        // hardware mute key already covers this.
        muteItem = NSMenuItem(title: "静音", action: #selector(muteClicked), keyEquivalent: "")
        muteItem.target = self
        muteItem.image = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: nil)
        menu.addItem(muteItem)

        deviceItem = NSMenuItem(title: "音量引擎未运行",
                                action: #selector(openAudioCaptureSettings), keyEquivalent: "")
        deviceItem.target = self
        deviceItem.isEnabled = false  // becomes clickable only in the "fix permission" state
        deviceItem.image = NSImage(systemSymbolName: "hifispeaker.fill", accessibilityDescription: nil)
        menu.addItem(deviceItem)

        // Shown only when a known media-key grabber is running (menuWillOpen).
        // Enabled (full contrast) although it has no action: it is a message to read.
        conflictItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        conflictItem.isEnabled = true
        conflictItem.isHidden = true
        conflictItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                     accessibilityDescription: "警告")
        menu.addItem(conflictItem)

        // Volume-key permission fix, next to the other "something is wrong" rows.
        // One row; the Settings pane is offered only once the repair already ran.
        fixPermissionItem = NSMenuItem(title: "允许使用音量键…",
                                       action: #selector(fixAccessibilityClicked), keyEquivalent: "")
        fixPermissionItem.target = self
        fixPermissionItem.isHidden = true
        fixPermissionItem.image = NSImage(systemSymbolName: "wrench.and.screwdriver.fill",
                                          accessibilityDescription: nil)
        menu.addItem(fixPermissionItem)

        accessibilityItem = NSMenuItem(title: "打开辅助功能设置…",
                                       action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessibilityItem.target = self
        accessibilityItem.isHidden = true
        accessibilityItem.image = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)
        menu.addItem(accessibilityItem)

        menu.addItem(.separator())

        grabKeysItem = NSMenuItem(title: "使用音量键",
                                  action: #selector(toggleGrabKeys), keyEquivalent: "")
        grabKeysItem.target = self
        grabKeysItem.state = wantsKeyGrab ? .on : .off
        grabKeysItem.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
        menu.addItem(grabKeysItem)

        grabBrightnessItem = NSMenuItem(title: "使用亮度键",
                                        action: #selector(toggleGrabBrightness), keyEquivalent: "")
        grabBrightnessItem.target = self
        grabBrightnessItem.state = wantsBrightnessGrab ? .on : .off
        grabBrightnessItem.isHidden = true
        grabBrightnessItem.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: nil)
        grabBrightnessItem.toolTip = "接管键盘亮度键（系统设置里的“显示器亮度”快捷键，默认 F11 / F12）。"
        menu.addItem(grabBrightnessItem)

        followMouseItem = NSMenuItem(title: "亮度键跟随鼠标所在屏",
                                     action: #selector(toggleFollowMouse), keyEquivalent: "")
        followMouseItem.target = self
        followMouseItem.state = wantsMouseRouting ? .on : .off
        followMouseItem.isHidden = true
        followMouseItem.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil)
        followMouseItem.toolTip = "开启：亮度键调节鼠标所在的那块屏（MonitorControl 的做法）。"
            + "关闭：只在合盖、内屏不在线时接管，并只调外接屏。"
        menu.addItem(followMouseItem)

        // Brightness keys on third-party keyboards need Input Monitoring to be
        // captured at the HID layer. Shown only when that's the missing piece.
        inputMonitoringItem = NSMenuItem(title: "启用亮度键（输入监控）…",
                                         action: #selector(enableInputMonitoring), keyEquivalent: "")
        inputMonitoringItem.target = self
        inputMonitoringItem.isHidden = true
        inputMonitoringItem.image = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)
        menu.addItem(inputMonitoringItem)

        menu.addItem(.separator())

        loginItem = NSMenuItem(title: "登录时启动",
                               action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        loginItem.image = NSImage(systemSymbolName: "arrow.right.circle", accessibilityDescription: nil)
        // A login item would point at a disk image that is gone after the next eject.
        loginItem.isEnabled = !isOutsideApplications
        menu.addItem(loginItem)

        systemOSDItem = NSMenuItem(title: "使用系统音量提示",
                                   action: #selector(toggleSystemOSD), keyEquivalent: "")
        systemOSDItem.target = self
        systemOSDItem.state = UserDefaults.standard.bool(forKey: "systemOSD") ? .on : .off
        systemOSDItem.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)
        systemOSDItem.toolTip = "改用 macOS 原生音量 HUD（喇叭 + 16 格方块）。"
        menu.addItem(systemOSDItem)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 KeyDial", action: #selector(quitClicked), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    /// One level row, shared by volume and both brightness rows so the three
    /// sliders are pixel-identical: caption | slider | glyph | value.
    ///
    /// Every column has a fixed width. The caption column is sized for two
    /// characters, the value column for the widest string that can appear in it
    /// ("已静音" / "100%"), right-aligned with monospaced digits — so neither a
    /// longer label nor a shorter value ever shifts a track sideways.
    /// `slider` and `level` are handed back through `inout` so the caller keeps
    /// the controls to update later.
    private func levelRow(label: String, tooltip: String, symbol: String,
                          slider: inout NSSlider!, level: inout NSTextField!,
                          action: Selector) -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        let caption = NSTextField(labelWithString: label)
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        caption.frame = NSRect(x: 14, y: 8, width: 30, height: 14)
        let icon = NSImageView(frame: NSRect(x: 224, y: 8, width: 16, height: 14))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        let value = NSTextField(labelWithString: "100%")
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.alignment = .right
        value.frame = NSRect(x: 246, y: 8, width: 40, height: 14)
        let s = NSSlider(value: 100, minValue: 0, maxValue: 100, target: self, action: action)
        s.isContinuous = true
        s.frame = NSRect(x: 48, y: 3, width: 170, height: 24)
        s.setAccessibilityLabel(label)
        s.toolTip = tooltip
        row.addSubview(caption)
        row.addSubview(s)
        row.addSubview(icon)
        row.addSubview(value)
        slider = s
        level = value
        return row
    }

    /// The first running app known to fight with KeyDial, or nil. Which apps those are,
    /// and what to tell the user about each, lives in Sources/Shared/Conflicts.swift, the
    /// same list `keydial doctor` checks, so the two never give conflicting advice.
    private func runningRival() -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })
        return Conflicts.captureRivals.first { running.contains($0) }
    }

    /// Pids that currently hold an enabled media-key (NX_SYSDEFINED) event tap.
    private func mediaKeyTapPids() -> Set<pid_t> {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var pids = Set<pid_t>()
        for tap in taps.prefix(Int(count)) where tap.enabled && tap.tappingProcess != me {
            guard tap.eventsOfInterest & (UInt64(1) << 14) != 0 else { continue }  // 14 = NX_SYSDEFINED
            pids.insert(tap.tappingProcess)
        }
        return pids
    }

    /// A known media-key rival that actually holds a media-key event tap right now.
    /// Being open is not the same as taking the keys: an app with its key handling
    /// switched off installs no tap at all, and warning about it was wrong. Asking the
    /// system also keeps unrelated tap owners (accessibility services, key visualisers)
    /// from being reported as if they were rivals.
    private func mediaKeyRivalWithTap() -> String? {
        let tappers = mediaKeyTapPids()
        guard !tappers.isEmpty else { return nil }
        for app in NSWorkspace.shared.runningApplications {
            guard tappers.contains(app.processIdentifier),
                  let name = app.localizedName, Conflicts.mediaKeyRivals.contains(name) else { continue }
            return name
        }
        return nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        refreshPermissionUI()
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let anyBrightness = ddc.isAvailable || builtIn.isAvailable
        brightnessItem.isHidden = !ddc.isAvailable
        builtInBrightnessItem.isHidden = !builtIn.isAvailable
        grabBrightnessItem.isHidden = !anyBrightness
        followMouseItem.isHidden = !anyBrightness
        // Offer the Input Monitoring fix only when brightness is wanted but the
        // HID capture can't run for lack of it.
        inputMonitoringItem.isHidden = !(ddc.isAvailable && wantsBrightnessGrab
                                         && !BrightnessKeyListener.accessGranted)
        if ddc.isAvailable {
            // Show the tracked level at once, then correct it from the outside world: a
            // `keydial brightness` (or any hotkey tool driving the CLI) changes the monitor
            // without telling this app, and the stale slider was reporting the old value.
            brightnessSlider.doubleValue = Double(ddc.percent)
            brightnessLevelLabel.stringValue = "\(ddc.percent)%"
            ddc.refresh { [weak self] in
                guard let self, self.ddc.isAvailable else { return }
                self.brightnessSlider.doubleValue = Double(self.ddc.percent)
                self.brightnessLevelLabel.stringValue = "\(self.ddc.percent)%"
            }
        }
        // The panel's real level, not the last one we wrote: macOS adjusts it on
        // its own (auto-brightness, the Displays pane), and the menu is the only
        // place the user would notice a stale slider.
        builtIn.refresh { [weak self] in
            guard let self, self.builtIn.isAvailable else { return }
            self.builtInBrightnessSlider.doubleValue = Double(self.builtIn.percent)
            self.builtInBrightnessLevelLabel.stringValue = "\(self.builtIn.percent)%"
        }
        refreshBrightnessHotkeys()
        // A capture rival doubles the audio whenever it runs, so its name is the
        // signal. A media-key rival only matters while it really holds a media-key
        // event tap; ask the system for the live tap list instead of the process name.
        if let rival = runningRival() ?? mediaKeyRivalWithTap() {
            conflictItem.title = Conflicts.problem(for: rival)
            // The fix is visible on the row itself, not hidden in a hover tooltip.
            conflictItem.subtitle = Conflicts.fixHint(for: rival)
            conflictItem.isHidden = false
        } else {
            conflictItem.isHidden = true
        }
    }

    // MARK: status.json -> UI (the visual layer; reacts to changes from ANY frontend)

    // Compute the "Output: …" menu row's (title, enabled, tooltip) from plain values in one
    // exhaustive switch: no force-unwraps, one assignment site instead of a 4-way if/else.
    private func updateDeviceItem(running: Bool, pipelineOK: Bool, reason: String, device: String,
                                  daemonVersion: String) {
        let title: String, enabled: Bool, toolTip: String?
        switch (running, pipelineOK) {
        case (false, _):
            title = "音量引擎未运行"; enabled = false
            toolTip = "KeyDial 每几秒会尝试启动它。"
        case (true, false) where reason == "no-device":
            title = "无输出设备"; enabled = false; toolTip = nil
        case (true, false) where reason == "render stalled":
            // Not a permission problem: the daemon tore its audio path down and rebuilds
            // it by itself. Nothing to click, and the same advice `keydial doctor` gives.
            title = "音量控制正在重启"; enabled = false
            toolTip = "KeyDial 暂时失去了对声音的控制，会自动重试。最多可能需要 5 分钟。"
                + "在此之前，声音会绕过 KeyDial 的音量调节直接播放。"
        case (true, false):
            // Permission is the most likely cause, but the daemon can't distinguish it
            // from other capture failures, so the row hedges and still opens the fix.
            title = "音量控制已关闭。请检查权限…"; enabled = true
            toolTip = "KeyDial 很可能需要“系统音频录制”权限。点击打开系统设置，然后启用 KeyDial。"
                + (reason.isEmpty ? "" : " 详情：\(reason)")
        case (true, true):
            title = "输出：\(device.isEmpty ? "默认设备" : device)"; enabled = false
            // Another KeyDial copy (LaunchAgent, an older build) can own the audio engine.
            // An empty version is a daemon too old to report one.
            toolTip = daemonVersion.isEmpty || daemonVersion == keydialVersion ? nil
                : "音频引擎来自构建 \(daemonVersion)，本 App 为 \(keydialVersion)。"
                + "请退出其他 KeyDial 副本（LaunchAgent、旧版本），然后重新打开 KeyDial。"
        }
        deviceItem.title = title
        deviceItem.isEnabled = enabled
        deviceItem.toolTip = toolTip
    }

    private func statusChanged(_ status: Status?) {
        guard !isQuitting else { return }
        let running = status?.running ?? false
        lastStatusRunning = running
        // While the daemon is down, show what control.json will apply when it's back.
        let control = ControlOps.current()
        let gain = running ? (status?.gain ?? control.gain) : control.gain
        let muted = running ? (status?.muted ?? control.muted) : control.muted

        lastPipelineOK = status?.pipeline ?? false
        lastReason = status?.reason ?? ""
        lastShownGain = gain
        lastShownMuted = muted
        renderStatusItem()
        // Don't fight the user's hand: skip the echo while the knob is being dragged.
        if !(slider.cell?.isHighlighted ?? false) {
            slider.doubleValue = Double(gain)
        }
        volumeLevelLabel.stringValue = !running ? "关闭" : muted ? "已静音" : "\(gain)%"
        // A slider move while KeyDial has no control is only saved for later; say so.
        slider.toolTip = running && lastPipelineOK ? Self.volumeSliderTip
            : "KeyDial 现在无法调节音量。你的选择会在恢复后生效。"
        muteItem.state = muted ? .on : .off
        updateDeviceItem(running: running, pipelineOK: lastPipelineOK,
                         reason: status?.reason ?? "", device: status?.device ?? "",
                         daemonVersion: status?.version ?? "")

        guard running else {
            lastLevel = nil
            return
        }
        // HUD only when the level actually moved AND audio is actually being
        // rendered: never fake feedback for a dead pipeline.
        if lastPipelineOK, let last = lastLevel, last != (gain, muted) {
            hud.show(gain: gain, muted: muted)
        }
        lastLevel = (gain, muted)
    }

    /// Renders the knob mark (its indicator follows the level, a slash means muted), the
    /// level text, a distress badge (⚠︎ when something needs the user) and the tooltip from
    /// the stored state. Called from statusChanged and the key-tap watchdog so problems
    /// surface without opening the menu.
    private func renderStatusItem() {
        guard let button = statusItem.button else { return }
        let healthy = lastStatusRunning && lastPipelineOK
        let keysDead = wantsKeyGrab && keyTap?.isRunning != true
        // A render stall rebuilds by itself, so it is not something the user must fix.
        let needsFix = lastStatusRunning && !lastPipelineOK && lastReason != "render stalled"
        let badge = keysDead || needsFix || isCaptureRivalRunning ? " ⚠︎" : ""
        // The knob mark: a fixed-angle brand dial (pointer matches the app icon); a
        // muted state is the same dial cut by a diagonal. Live level is the % text.
        let levelText = lastShownMuted ? "已静音" : "\(lastShownGain)%"
        // Dial + text as ONE fixed-width template image (see MenuBarIcon.statusImage):
        // the dial never moves and the item never resizes while the volume changes.
        button.image = MenuBarIcon.statusImage(muted: lastShownMuted,
                                               text: levelText + badge)
        button.imagePosition = .imageOnly
        button.title = ""
        // Only the ⚠︎ badge can need more than the base width; grow for it, shrink back after.
        let width = MenuBarIcon.itemWidth(for: levelText + badge)
        if abs(statusItem.length - width) > 0.5 { statusItem.length = width }
        button.appearsDisabled = !healthy
        button.setAccessibilityTitle("KeyDial \(levelText)")
        if !lastStatusRunning {
            button.toolTip = "KeyDial：音量引擎未运行。KeyDial 每几秒会尝试启动它。"
        } else if !lastPipelineOK {
            button.toolTip = "KeyDial：音量控制已关闭。打开菜单查看原因。"
        } else if isCaptureRivalRunning {
            button.toolTip = "KeyDial：另一个声音 App 正在运行。打开菜单查看是哪个。"
        } else if keysDead {
            button.toolTip = "KeyDial：音量键需要权限。打开菜单进行修复。"
        } else {
            button.toolTip = "KeyDial：\(lastShownMuted ? "已静音" : "\(lastShownGain)%")"
        }
    }

    // MARK: user actions -> control.json (shared atomic writers)

    private func writeControlChange(_ op: @escaping () throws -> Control) {
        writeQueue.async {
            do { _ = try op() }
            catch { NSLog("KeyDial: control.json write failed: %@", error.localizedDescription) }
        }
    }

    @objc private func sliderMoved(_ sender: NSSlider) {
        let gain = Int(sender.doubleValue.rounded())
        // Instant feedback, but only when it is real: otherwise keep "Off" and friends.
        if lastStatusRunning && lastPipelineOK { volumeLevelLabel.stringValue = "\(gain)%" }
        writeControlChange { try ControlOps.set(gain: gain) }
    }

    @objc private func muteClicked() {
        writeControlChange { try ControlOps.toggleMute() }
    }

    private func handleVolumeKey(_ key: VolumeKeyTap.Key, fine: Bool) {
        let step = fine ? Self.fineStep : Self.step
        switch key {
        case .up:
            // Feedback at the ceiling: nudging past 100% leaves the gain unchanged,
            // so the status round-trip never fires the HUD and the key feels dead.
            // Show "100%" once here so the user knows it is at max, not ignored.
            // Uses the last status-reported level, NOT a control.json read: this runs
            // inside the CGEventTap callback on the main run loop, which must not do IO.
            if lastStatusRunning, lastPipelineOK, (lastLevel?.gain ?? 0) >= 100 {
                hud.show(gain: 100, muted: false)
                lastLevel = (100, false)
            }
            writeControlChange { try ControlOps.nudge(step) }
        case .down: writeControlChange { try ControlOps.nudge(-step) }
        case .mute: writeControlChange { try ControlOps.toggleMute() }
        case .brightnessUp: nudgeBrightness(step)
        case .brightnessDown: nudgeBrightness(-step)
        case .hotkeyBrightnessUp: nudgeBrightness(step)
        case .hotkeyBrightnessDown: nudgeBrightness(-step)
        }
    }

    /// Step the brightness of whichever screen the routing picked. Both targets
    /// report back the level they actually applied, so the slider and the HUD
    /// never show a value the hardware didn't take.
    private func nudgeBrightness(_ delta: Int) {
        switch brightnessTarget() {
        case .builtIn:
            builtIn.nudge(delta) { [weak self] percent in
                guard let self, !self.isQuitting else { return }
                self.builtInBrightnessSlider.doubleValue = Double(percent)
                self.builtInBrightnessLevelLabel.stringValue = "\(percent)%"
                self.showBrightnessHUD(percent, displayID: self.builtIn.displayID)
            }
        case .external:
            ddc.nudge(delta) { [weak self] percent in
                guard let self, !self.isQuitting else { return }
                self.brightnessSlider.doubleValue = Double(percent)
                self.brightnessLevelLabel.stringValue = "\(percent)%"
                self.showBrightnessHUD(percent, displayID: self.hudDisplayID(for: .external))
            }
        case nil:
            break  // nothing we may drive: the key stays with macOS
        }
    }

    /// Coalesced brightness HUD. Trailing-only: the first call schedules a flush
    /// 50 ms out, everything in that window just overwrites the pending value,
    /// and the flush re-arms itself. ~20 Hz at most, and the last value always
    /// gets shown — which a plain "skip if too soon" throttle would drop.
    private func showBrightnessHUD(_ percent: Int, displayID: CGDirectDisplayID) {
        pendingBrightnessHUD = percent
        pendingBrightnessHUDDisplay = displayID
        guard brightnessHUDFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.brightnessHUDFlush = nil
            guard let value = self.pendingBrightnessHUD else { return }
            self.pendingBrightnessHUD = nil
            self.hud.show(brightnessPercent: value, displayID: self.pendingBrightnessHUDDisplay)
        }
        brightnessHUDFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    @objc private func brightnessSliderMoved(_ sender: NSSlider) {
        let value = Int(sender.doubleValue.rounded())
        // Show the HUD here, not in `ddc.set`'s callback: scheduleApply cancels
        // superseded writes, so only the last one ever calls back and a drag
        // would stay silent until release. The slider value is what the user
        // sees, so it is the right thing to show while the DDC bus catches up.
        showBrightnessHUD(value, displayID: hudDisplayID(for: .external))
        brightnessLevelLabel.stringValue = "\(value)%"
        ddc.set(value) { _ in }
    }

    @objc private func builtInBrightnessSliderMoved(_ sender: NSSlider) {
        let value = Int(sender.doubleValue.rounded())
        showBrightnessHUD(value, displayID: builtIn.displayID)
        builtInBrightnessLevelLabel.stringValue = "\(value)%"
        builtIn.set(value) { _ in }
    }

    @objc private func toggleFollowMouse() {
        wantsMouseRouting.toggle()
        UserDefaults.standard.set(wantsMouseRouting, forKey: "brightnessKeysFollowMouse")
        followMouseItem.state = wantsMouseRouting ? .on : .off
    }

    @objc private func toggleGrabBrightness() {
        wantsBrightnessGrab.toggle()
        UserDefaults.standard.set(wantsBrightnessGrab, forKey: "grabBrightnessKeys")
        grabBrightnessItem.state = wantsBrightnessGrab ? .on : .off
        if wantsBrightnessGrab {
            brightnessKeys?.start()
            setupKeyTap(promptIfNeeded: false)  // the hotkey route rides on the same tap
        } else {
            brightnessKeys?.stop()
            if !wantsKeyGrab { keyTap?.stop(); keyTap = nil }
        }
    }

    /// Register the app for Input Monitoring (adds it to the list + prompts),
    /// then open that settings pane so the user can flip the toggle.
    @objc private func enableInputMonitoring() {
        BrightnessKeyListener.requestAccess()  // the one place that prompts; it also lists us
        brightnessKeys?.start()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: volume-key tap + Accessibility permission

    private func setupKeyTap(promptIfNeeded: Bool) {
        // The tap carries both the volume keys and the brightness hotkeys, so it
        // has to exist while either feature is wanted.
        guard wantsKeyGrab || wantsBrightnessGrab, keyTap?.isRunning != true else { return }

        let trusted: Bool
        if promptIfNeeded {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            trusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        } else {
            trusted = AXIsProcessTrusted()
        }

        if trusted {
            UserDefaults.standard.set(true, forKey: "wasEverAXTrusted")
            let tap = VolumeKeyTap { [weak self] key, fine in self?.handleVolumeKey(key, fine: fine) }
            // Only own the keys while audio is actually under our control;
            // otherwise pass them to macOS so its native (crossed-out) HUD
            // gives an honest "this does nothing" signal. Both closures run
            // on the main run loop: no race.
            tap.shouldConsume = { [weak self] in
                guard let self else { return false }
                return self.wantsKeyGrab && self.lastStatusRunning && self.lastPipelineOK
            }
            // The NX media brightness keys (Apple keyboards' Fn+F1/F2, and any
            // keyboard that emits Consumer brightness usages): own them whenever
            // there is a screen we may drive, so macOS doesn't also step the
            // built-in panel for the same press. Same gate as the hotkey route.
            tap.shouldConsumeBrightness = { [weak self] in
                guard let self else { return false }
                return self.wantsBrightnessGrab && self.brightnessTarget() != nil
            }
            // The system brightness hotkeys: own them only while there is a
            // screen we are allowed to drive, so a Mac with nothing to control
            // keeps macOS's own behaviour.
            tap.shouldConsumeHotkeyBrightness = { [weak self] in
                guard let self else { return false }
                return self.wantsBrightnessGrab && self.brightnessTarget() != nil
            }
            if tap.start() {
                keyTap = tap
                refreshBrightnessHotkeys()
            } else {
                NSLog("KeyDial: event tap creation failed despite Accessibility trust, watchdog will retry")
            }
        }
        // If not trusted: degrade gracefully (menu + slider keep working);
        // the watchdog below picks the keys up the moment trust appears.
        refreshPermissionUI()
    }

    /// 3 s watchdog: heals a revoked grant, a macOS-disabled tap, or a failed
    /// creation, and keeps the permission UI + distress badge current.
    private func startKeyTapWatchdog() {
        axRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, !self.isQuitting else { return }
            let trusted = AXIsProcessTrusted()
            if trusted { UserDefaults.standard.set(true, forKey: "wasEverAXTrusted") }
            let wantsTap = self.wantsKeyGrab || self.wantsBrightnessGrab
            if wantsTap, let tap = self.keyTap, !trusted || !tap.isEnabled {
                NSLog("KeyDial: key tap lost (trusted=%d, enabled=%d), rebuilding",
                      trusted ? 1 : 0, tap.isEnabled ? 1 : 0)
                tap.stop()
                self.keyTap = nil
            }
            if wantsTap, self.keyTap == nil, trusted {
                self.setupKeyTap(promptIfNeeded: false)
            }
            // Picks the brightness keys up once Input Monitoring is granted,
            // without needing a relaunch. No-op while it's already running.
            if self.wantsBrightnessGrab { self.brightnessKeys?.start() }
            self.isCaptureRivalRunning = self.runningRival() != nil
            self.refreshPermissionUI()
            self.renderStatusItem()
        }
    }

    private func refreshPermissionUI() {
        let trusted = AXIsProcessTrusted()
        // The event tap serves the volume keys and the brightness hotkeys alike,
        // so a missing grant breaks both: offer the fix when either is wanted.
        let needsFix = !trusted && (wantsKeyGrab || wantsBrightnessGrab)
        fixPermissionItem.isHidden = !needsFix
        accessibilityItem.isHidden = !(needsFix && didAttemptAXFix)
        // A grant that stopped working (macOS revoked it, or a rebuild changed the app's
        // identity) reads differently from a never-granted install.
        if UserDefaults.standard.bool(forKey: "wasEverAXTrusted") {
            fixPermissionItem.title = "修复音量键…"
            fixPermissionItem.toolTip = "音量键失效了。点击可重置该权限，然后在列表中重新启用 KeyDial。"
        } else {
            fixPermissionItem.title = "允许使用音量键…"
            fixPermissionItem.toolTip = "macOS 会请求“辅助功能”权限。请在列表中启用 KeyDial。"
        }
        grabKeysItem.title = trusted || !wantsKeyGrab
            ? "使用音量键"
            : "使用音量键（需要授权）"
        grabKeysItem.state = wantsKeyGrab ? .on : .off
    }

    @objc private func toggleGrabKeys() {
        wantsKeyGrab.toggle()
        UserDefaults.standard.set(wantsKeyGrab, forKey: "grabVolumeKeys")
        if wantsKeyGrab {
            setupKeyTap(promptIfNeeded: true)
        } else if !wantsBrightnessGrab {
            // The tap also carries the brightness hotkeys: only tear it down
            // when neither feature wants it any more.
            keyTap?.stop()
            keyTap = nil
        }
        refreshPermissionUI()
        renderStatusItem()
    }

    @objc private func toggleSystemOSD() {
        let on = !UserDefaults.standard.bool(forKey: "systemOSD")
        UserDefaults.standard.set(on, forKey: "systemOSD")
        systemOSDItem.state = on ? .on : .off
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openAudioCaptureSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
        NSWorkspace.shared.open(url)
    }

    /// Repairs the "Settings shows the toggle ON but macOS denies us" state
    /// that ad-hoc re-signing causes: wipe our own TCC Accessibility entry,
    /// then ask again so a fresh prompt appears.
    @objc private func fixAccessibilityClicked() {
        didAttemptAXFix = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", "Accessibility",
                           Bundle.main.bundleIdentifier ?? "com.mockitesting.keydial"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            // Bounded: even if tccutil wedges, the timeout fires and the key-tap
            // rebuild below still runs instead of being stranded behind waitUntilExit.
            _ = Self.runBounded(p)
            DispatchQueue.main.async {
                guard let self, !self.isQuitting else { return }
                self.keyTap?.stop()
                self.keyTap = nil
                self.setupKeyTap(promptIfNeeded: true)
            }
        }
    }

    @objc private func toggleLoginItem() {
        guard !isOutsideApplications else { return }
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("KeyDial: could not change login item: %@", error.localizedDescription)
            // Usually the item was switched off in System Settings, which must allow it again.
            SMAppService.openSystemSettingsLoginItems()
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        loginItem.state = service.status == .enabled ? .on : .off
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }

    // MARK: daemon ownership

    private func ensureDaemon() {
        if let d = daemon, d.isRunning { return }
        let plistPath = "\(NSHomeDirectory())/Library/LaunchAgents/\(Self.launchAgentLabel).plist"
        let hasAgent = FileManager.default.fileExists(atPath: plistPath)
        // launchctl blocks on waitUntilExit, so keep it off the main
        // thread (the event-tap callback lives there). The daemon's flock
        // makes any race here harmless: a redundant instance waits its turn.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if Self.isDaemonAlive() { return }
            if hasAgent {
                // The user installed the LaunchAgent: revive it rather than
                // spawning our own: kickstart restarts a loaded job, bootstrap
                // covers "plist present but never loaded".
                if Self.runLaunchctl(["kickstart", "gui/\(getuid())/\(Self.launchAgentLabel)"]) != 0 {
                    _ = Self.runLaunchctl(["bootstrap", "gui/\(getuid())", plistPath])
                }
                // A plist pointing at a moved/deleted binary makes both calls
                // useless (or "succeed" into a job that can never run). Probe
                // once after a grace period and fall back to our bundled
                // daemon: the flock arbitrates if the agent comes up too.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                    guard !Self.isDaemonAlive() else { return }
                    NSLog("KeyDial: LaunchAgent did not produce a daemon, falling back to the bundled one")
                    DispatchQueue.main.async {
                        guard let self, !self.isQuitting else { return }
                        if let d = self.daemon, d.isRunning { return }
                        self.spawnDaemon()
                    }
                }
                return
            }
            DispatchQueue.main.async {
                guard let self, !self.isQuitting else { return }
                if let d = self.daemon, d.isRunning { return }
                self.spawnDaemon()
            }
        }
    }

    /// Run a Process with a wall-clock deadline: terminate it if it outlives the
    /// timeout, so a wedged utility can't strand this background worker thread in
    /// waitUntilExit forever. Output goes to /dev/null (callers use only the exit
    /// status), so an unread pipe can't fill and block either. Returns the exit
    /// status, or nil if it never started or had to be killed.
    private static func runBounded(_ p: Process, timeout: TimeInterval = 5) -> Int32? {
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func runLaunchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return runBounded(p) ?? -1
    }

    /// True when a daemon holds daemon.lock, the same liveness test doctor uses. pgrep
    /// would also match a short-lived CLI run. The probe takes a shared lock and drops it
    /// at once, so it only fails while a daemon holds the exclusive one.
    private static func isDaemonAlive() -> Bool {
        let fd = open(daemonLockURL.path, O_RDONLY)
        guard fd >= 0 else { return false }   // no daemon has ever run here
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private func spawnDaemon() {
        // The daemon ships inside the bundle, next to our own executable.
        guard let ownExe = Bundle.main.executableURL else {
            NSLog("KeyDial: cannot resolve our own executable path; not spawning the daemon")
            return
        }
        let url = ownExe.deletingLastPathComponent().appendingPathComponent("keydial-helper")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            NSLog("KeyDial: bundled daemon missing at %@, run ./build.sh", url.path)
            return
        }
        let p = Process()
        p.executableURL = url
        if let log = daemonLogHandle() {
            p.standardOutput = log
            p.standardError = log
        }
        // No immediate respawn on exit: the 5 s daemonRetryTimer recovers it,
        // which doubles as backoff if the daemon dies instantly every time.
        p.terminationHandler = { [weak self] proc in
            // The daemon cannot log its own crash, so record it here. Exit 0 is the
            // routine lost-the-lock exit and stays quiet.
            if proc.terminationReason == .uncaughtSignal || proc.terminationStatus != 0 {
                let how = proc.terminationReason == .uncaughtSignal ? "signal" : "exit"
                NSLog("KeyDial: daemon pid %d exited (%@ %d)", proc.processIdentifier, how, proc.terminationStatus)
            }
            DispatchQueue.main.async { self?.daemon = nil }
        }
        do {
            try p.run()
            daemon = p
            NSLog("KeyDial: spawned daemon pid %d", p.processIdentifier)
        } catch {
            NSLog("KeyDial: cannot start daemon: %@", error.localizedDescription)
        }
    }

    private func daemonLogHandle() -> FileHandle? {
        let url = daemonLogURL
        try? ensureConfigDir()
        // Rotate here, before the open: a daemon already holds its log open, so it
        // cannot rotate its own file. One old generation is kept. Copy then truncate,
        // not rename: other daemons (launchd's, a waiting one) keep their O_APPEND
        // handle, and a rename would leave them writing into daemon.log.1.
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > 1_000_000 {
            let old = configDir.appendingPathComponent("daemon.log.1")
            try? FileManager.default.removeItem(at: old)
            if (try? FileManager.default.copyItem(at: url, to: old)) != nil { truncate(url.path, 0) }
        }
        // O_APPEND so every write atomically lands at EOF. launchd opens this same
        // daemon.log O_APPEND for its agent daemon; a fixed-offset FileHandle
        // (seekToEndOfFile) would let the two clobber each other during a handoff.
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else {
            NSLog("KeyDial: cannot open daemon.log (%@), daemon output will be lost", String(cString: strerror(errno)))
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
