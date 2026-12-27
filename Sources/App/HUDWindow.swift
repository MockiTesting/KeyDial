// HUDWindow.swift: transient on-screen volume overlay, in the spirit of the
// native macOS HUD we suppress: borderless, click-through, never steals focus,
// fades out ~1 s after the last change. Driven off status.json changes, so it
// reacts to EVERY frontend (keys, CLI, slider).
//
// Visual language: the same knob mark as the menu-bar icon (Sources/MenuBarIcon.swift), drawn
// large in white — the indicator slot sweeps -135°…+135° with the level, and muted is the
// same dial cut by a diagonal.

import AppKit

/// The knob mark, drawn in code on the same 24×24 grid as MenuBarIcon. Unlike the menu-bar
/// dial (whose slot is fixed), the HUD's slot sweeps with the level: it is a live gauge.
final class DialGlyphView: NSView {
    var level: Double = 1 { didSet { needsDisplay = true } }
    var muted: Bool = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let grid: CGFloat = 24
        let radius: CGFloat = 9
        let s = bounds.width / grid
        ctx.saveGState()
        // Map the SVG's top-left origin onto AppKit's bottom-left one.
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: s, y: -s)

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 12 - radius, y: 12 - radius, width: radius * 2, height: radius * 2))

        ctx.setBlendMode(.destinationOut)
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        if muted {
            ctx.setLineWidth(3.4)
            ctx.setLineCap(.butt)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 3.2, y: 20.8))
            ctx.addLine(to: CGPoint(x: 20.8, y: 3.2))
            ctx.strokePath()
        } else {
            let l = min(max(level, 0), 1)
            // -135° at 0%, +135° at 100% (clockwise from top).
            let angle = (-135 + 270 * l) * Double.pi / 180
            let dx = CGFloat(sin(angle))
            let dy = -CGFloat(cos(angle))
            ctx.setLineWidth(2.2)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 12 + 2.2 * dx, y: 12 + 2.2 * dy))
            ctx.addLine(to: CGPoint(x: 12 + 9.8 * dx, y: 12 + 9.8 * dy))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

/// 自绘音量条：填充为纯白高亮、轨道为半透明白，任何背景都清晰可见。
/// 替代 NSProgressIndicator（其 .bar 样式填充与轨道都是灰色系、对比太弱）。
final class VolumeBarView: NSView {
    var value: Double = 0 { didSet { needsDisplay = true } }
    var dimmed: Bool = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0, dy: 0)
        let radius = r.height / 2
        // 轨道：半透明白
        let track = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.white.withAlphaComponent(0.35).setFill()
        track.fill()
        // 填充：纯白（静音时变暗）
        let fillWidth = r.width * CGFloat(max(0, min(100, value)) / 100)
        if fillWidth > 0 {
            let fillRect = NSRect(x: r.minX, y: r.minY, width: fillWidth, height: r.height)
            let fill = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
            (dimmed ? NSColor.white.withAlphaComponent(0.45) : NSColor.white).setFill()
            fill.fill()
        }
    }
}

final class HUDWindow {
    private let panel: NSPanel
    private let dial = DialGlyphView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let bar = VolumeBarView()
    private var hideWork: DispatchWorkItem?
    private var announceWork: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 64),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        // 用纯 CALayer 半透明深色背景替代 NSVisualEffectView：
        // .hudWindow 材质在本机渲染会自带一圈浅色描边，且无 mask 时边缘外露。
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 64))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        content.layer?.cornerRadius = 14
        content.layer?.masksToBounds = true
        panel.contentView = content

        dial.frame = NSRect(x: 16, y: 17, width: 30, height: 30)
        content.addSubview(dial)

        icon.frame = NSRect(x: 16, y: 20, width: 30, height: 24)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = .white
        icon.isHidden = true
        content.addSubview(icon)

        label.frame = NSRect(x: 56, y: 34, width: 168, height: 18)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        content.addSubview(label)

        bar.frame = NSRect(x: 58, y: 16, width: 164, height: 6)
        content.addSubview(bar)
    }

    /// Show (or refresh) the HUD; it fades out ~1 s after the last call.
    /// When the user opts into the system-native HUD, route to Apple's private
    /// OSD service instead of the self-drawn panel. If that service is gone
    /// (older/newer macOS), fall back to the self-drawn HUD.
    func show(gain: Int, muted: Bool) {
        if UserDefaults.standard.bool(forKey: "systemOSD"), SystemOSD.isAvailable {
            SystemOSD.showVolume(gain: gain, muted: muted)
            return
        }
        dial.isHidden = false
        icon.isHidden = true
        dial.level = Double(gain) / 100
        dial.muted = muted
        present(text: muted ? "已静音" : "音量 \(gain)%", value: gain, dimmedBar: muted, displayID: nil)
    }

    /// Brightness variant, built-in panel or external DDC displays.
    /// Always prefers Apple's native brightness HUD (sun + 16 chiclets), the same
    /// one MonitorControl pops — brightness has no self-drawn opt-out because the
    /// native one is the whole point. Falls back to the self-drawn panel only when
    /// the private OSD service can't be reached, so a key press never feels dead.
    /// `displayID` is the screen being changed: with two panels attached the HUD
    /// must land on the right one.
    func show(brightnessPercent: Int, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        if SystemOSD.isAvailable {
            SystemOSD.showBrightness(percent: brightnessPercent, displayID: displayID)
            return
        }
        dial.isHidden = true
        icon.isHidden = false
        icon.image = NSImage(systemSymbolName: brightnessPercent <= 33 ? "sun.min.fill" : "sun.max.fill",
                             accessibilityDescription: "亮度")
        present(text: "亮度 \(brightnessPercent)%", value: brightnessPercent, dimmedBar: false,
                displayID: displayID)
    }

    private func present(text: String, value: Int, dimmedBar: Bool, displayID: CGDirectDisplayID?) {
        announce(text)
        label.stringValue = text
        bar.value = Double(value)
        bar.dimmed = dimmedBar

        // The screen that owns `displayID` when we know it, else the main one.
        let screen = displayID.flatMap { id in
            NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id
            }
        } ?? NSScreen.main
        if let screen {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.minY + 120))
        }
        // Retarget any in-flight fade back to fully visible, instantly.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        panel.animator().alphaValue = 1
        NSAnimationContext.endGrouping()
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// VoiceOver gets no macOS feedback while KeyDial owns the keys, so speak the level.
    /// Debounced: a held key announces only where it stops, not every step.
    private func announce(_ text: String) {
        announceWork?.cancel()
        let work = DispatchWorkItem {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        announceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func fadeOut() {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.panel.alphaValue == 0 else { return }
            self.panel.orderOut(nil)
        })
    }
}
