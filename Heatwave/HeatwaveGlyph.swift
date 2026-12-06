import AppKit

/// Severity shown by the menu bar item.
enum Level: CaseIterable, Sendable {
    case normal, warning, critical
}

/// The Heatwave glyph (three heat-haze waves) drawn in code.
///
/// Source: the approved mockup's SVG (`design/Main.dc.html`), viewBox 24,
/// stroke 2.2, round caps; each wave is `M4 y c2.5-2.5 5 2.5 8 0 s5.5 2.5 8 0`.
enum HeatwaveGlyph {
    static let viewBox: CGFloat = 24
    static let strokeWidth: CGFloat = 2.2
    static let waveOffsets: [CGFloat] = [7, 12, 17]

    /// Palette from the spec: (light menu bar, dark menu bar).
    static func color(for level: Level, dark: Bool) -> NSColor? {
        switch level {
        case .normal: nil
        case .warning: dark ? srgb(0xFF, 0xB3, 0x40) : srgb(0xB8, 0x6E, 0x00)
        case .critical: dark ? srgb(0xFF, 0x5A, 0x4E) : srgb(0xD9, 0x2D, 0x20)
        }
    }

    /// An image of the glyph. With `color == nil` it is a template image (the
    /// system tints it); otherwise it is drawn in that color and is not a template.
    static func image(size: CGFloat = 18, color: NSColor?) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let scale = rect.width / viewBox
            let path = NSBezierPath()
            for y in waveOffsets {
                path.move(to: point(4, y, scale))
                path.curve(to: point(12, y, scale), controlPoint1: point(6.5, y - 2.5, scale), controlPoint2: point(9, y + 2.5, scale))
                // `s` reflects the previous second control point (9, y+2.5) about (12, y).
                path.curve(to: point(20, y, scale), controlPoint1: point(15, y - 2.5, scale), controlPoint2: point(17.5, y + 2.5, scale))
            }
            path.lineWidth = strokeWidth * scale
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            (color ?? .black).setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = color == nil
        image.accessibilityDescription = "Heatwave"
        return image
    }

    private static func point(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) -> NSPoint {
        NSPoint(x: x * scale, y: y * scale)
    }

    private static func srgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
