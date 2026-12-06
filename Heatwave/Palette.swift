import AppKit
import HeatwaveCore
import SwiftUI

/// The spec's palette as colors that follow the light or dark appearance of the view
/// they are drawn in. The level colors come from `HeatwaveGlyph.color(for:dark:)`.
///
/// Plain colors, not the vibrant `.primary` / `.secondary` styles: on the popover's
/// glass those blend with whatever window is behind it.
enum Palette {
    /// Primary text: the mockup's `#1C1C1E` light. `labelColor` came out mid-grey
    /// (#474645) on the real popover.
    static let primary = dynamic(light: NSColor(srgb: 0x1C, 0x1C, 0x1E), dark: NSColor(srgb: 0xF5, 0xF5, 0xF7))

    /// Secondary text: `#6E6E73` light, `#A1A1A6` dark.
    static let secondary = dynamic(light: NSColor(srgb: 0x6E, 0x6E, 0x73), dark: NSColor(srgb: 0xA1, 0xA1, 0xA6))

    /// The popover's background: the mockup's `rgba(244,242,238,0.94)` in light.
    static let background = dynamic(
        light: NSColor(srgb: 0xF4, 0xF2, 0xEE, alpha: 0.94), dark: NSColor(srgb: 0x26, 0x26, 0x28, alpha: 0.94)
    )

    /// The color of a level; the primary color when normal.
    static func color(for level: Level) -> Color {
        guard level > .normal else { return primary }
        return Color(nsColor: NSColor(name: nil) { appearance in
            HeatwaveGlyph.color(for: level, dark: appearance.isDark) ?? .labelColor
        })
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.isDark ? dark : light })
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension NSColor {
    /// A color from 8-bit sRGB components, as the spec writes them (`#B86E00`).
    convenience init(srgb red: Int, _ green: Int, _ blue: Int, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: alpha)
    }
}
