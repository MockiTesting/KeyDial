import AppKit

/// Menu-bar status icons for KeyDial, drawn in code on a 24×24 grid.
/// All icons are pure black with alpha only; set `isTemplate = true` so macOS
/// inverts them automatically for light/dark menu bars. There is no raster asset: the app
/// bundle ships only AppIcon.icns, and the menu header shows that icon itself.
enum MenuBarIcon {
    static let grid: CGFloat = 24
    static let radius: CGFloat = 9

    /// The indicator slot is FIXED at the application icon's pointer angle, so the
    /// menu-bar mark reads as the same brand dial instead of a moving gauge.
    /// AppIcon.svg's pointer runs (581.5,493.4)->(647.2,475.8): ~15° above
    /// horizontal-right, i.e. 75° clockwise from top in this grid's convention.
    /// Live level is conveyed by the status item's percentage text, not the slot.
    static let pointerAngleDegrees: CGFloat = 75

    /// Menu-bar frame for the muted state, or the fixed-angle brand dial.
    static func image(muted: Bool = false, pointSize: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        image.isTemplate = true
        image.lockFocus()
        defer { image.unlockFocus() }

        guard let ctx = NSGraphicsContext.current?.cgContext else { return image }
        let s = pointSize / grid
        // Map SVG top-left origin (0,0) onto AppKit's bottom-left origin.
        ctx.translateBy(x: 0, y: pointSize)
        ctx.scaleBy(x: s, y: -s)

        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 12 - radius, y: 12 - radius,
                                   width: radius * 2, height: radius * 2))

        ctx.setBlendMode(.destinationOut)
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        if muted {
            // Solid cut: one 3.4-wide diagonal, no indicator slot.
            ctx.setLineWidth(3.4)
            ctx.setLineCap(.butt)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 3.2, y: 20.8))
            ctx.addLine(to: CGPoint(x: 20.8, y: 3.2))
            ctx.strokePath()
        } else {
            // Fixed indicator slot at the app icon's pointer angle (see pointerAngleDegrees).
            let angle = pointerAngleDegrees * Double.pi / 180
            let dx = CGFloat(sin(angle))
            let dy = -CGFloat(cos(angle))
            let p = CGPoint(x: 12 + 2.2 * dx, y: 12 + 2.2 * dy)
            let q = CGPoint(x: 12 + 9.8 * dx, y: 12 + 9.8 * dy)
            ctx.setLineWidth(2.2)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: p)
            ctx.addLine(to: q)
            ctx.strokePath()
        }
        return image
    }

    // MARK: the status item as ONE fixed-width image

    /// The status item draws the dial and the level into a single template image whose width
    /// never changes while the volume does. Letting AppKit lay the image and the title out
    /// (imagePosition = .imageLeft) centres the pair inside the item, so every step that
    /// changes the text width ("9%" → "10%" → "100%") slid the dial sideways and reflowed
    /// the whole right side of the menu bar. Here the dial is pinned to the left edge and
    /// the text starts right after it, so neither the dial nor the text's left edge ever
    /// moves; a shorter value only leaves unused space at the item's right end, which is
    /// invisible in a menu bar and never shifts a neighbour.
    static let glyphSize: CGFloat = 16
    /// Dial → text gap. Tight: the two read as one mark.
    static let glyphGap: CGFloat = 3
    /// The image is a little taller than the dial so the text's line box fits.
    static let itemHeight: CGFloat = 18
    /// Monospaced digits: a 1 is as wide as a 0, so 88% → 89% does not even move the text's
    /// left edge, let alone the item.
    static let textFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    private static func textSize(_ text: String) -> NSSize {
        NSAttributedString(string: text, attributes: [.font: textFont]).size()
    }

    /// Width of `text` at the status font, rounded up so the drawn text is never clipped.
    static func textWidth(_ text: String) -> CGFloat { ceil(textSize(text).width) }

    /// The widest text the item shows in normal operation: the level at its widest ("100%")
    /// or the muted label ("已静音"), whichever is wider. The item is sized for this once, so
    /// no volume change ever resizes it.
    static let baseTextWidth: CGFloat = max(textWidth("100%"), textWidth("已静音"))

    /// The status item's width for `text`: the fixed base width, grown only when `text` is
    /// wider than anything normal (the ⚠︎ badge). That extra width appears and disappears
    /// with the badge — a problem worth a visible change — never with the volume.
    static func itemWidth(for text: String) -> CGFloat {
        max(glyphSize + glyphGap + baseTextWidth, glyphSize + glyphGap + textWidth(text))
    }

    /// Dial + `text` as one template image of `itemWidth(for: text)`, the text starting
    /// right after the dial. Template (black + alpha) so macOS tints it for light/dark
    /// menu bars, for the highlighted state while the menu is open, and for
    /// `appearsDisabled`.
    static func statusImage(muted: Bool, text: String) -> NSImage {
        let width = itemWidth(for: text)
        let glyph = image(muted: muted, pointSize: glyphSize)
        let attributed = NSAttributedString(string: text, attributes: [
            .font: textFont,
            .foregroundColor: NSColor.black,
        ])
        let size = attributed.size()
        let image = NSImage(size: NSSize(width: width, height: itemHeight), flipped: false) { rect in
            glyph.draw(in: NSRect(x: 0, y: (rect.height - glyphSize) / 2,
                                  width: glyphSize, height: glyphSize),
                       from: .zero, operation: .sourceOver, fraction: 1)
            attributed.draw(at: NSPoint(x: glyphSize + glyphGap,
                                        y: (rect.height - size.height) / 2))
            return true
        }
        image.isTemplate = true
        return image
    }
}
