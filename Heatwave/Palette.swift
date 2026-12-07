import AppKit
import HeatwaveCore
import SwiftUI

/// The spec's level colors for the glyph, the thermal value and the problem dots,
/// following the light or dark appearance of the view they are drawn in. The colors
/// come from `HeatwaveGlyph.color(for:dark:)`.
///
/// Text, symbols and separators use the system's semantic styles (`.primary`,
/// `.secondary`, `separatorColor`), so the popover's own material keeps them readable.
enum Palette {
    /// The color of a level; the primary style when normal.
    static func color(for level: Level) -> Color {
        guard level > .normal else { return .primary }
        return Color(nsColor: NSColor(name: nil) { appearance in
            HeatwaveGlyph.color(for: level, dark: appearance.isDark) ?? .labelColor
        })
    }

    /// Divider lines.
    static let separator = Color(nsColor: .separatorColor)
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
