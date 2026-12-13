// The 16 ANSI colors of the terminal for the dark and the light appearance.
// The dark set is the xterm set, tuned for the dark background token. The light set uses darker colors, so that
// "bright yellow" and "white" text stay readable on the light background token.
import SwiftTerm

/// The ANSI palettes of the terminal pane.
nonisolated enum TerminalPalette {
    /// The colors of the dark appearance, as `0xRRGGBB`: black, red, green, yellow, blue, magenta, cyan, white,
    /// then the same eight in the bright form.
    static let dark: [UInt32] = [
        0x2E3436, 0xEF5B5B, 0x4CC38A, 0xE5C07B, 0x5AA9FF, 0xC678DD, 0x4FC1D0, 0xD0D0D4,
        0x6E6E73, 0xFF7B7B, 0x6EE7A8, 0xF2D58F, 0x82C0FF, 0xD99BEA, 0x7FD8E3, 0xFFFFFF,
    ]
    /// The colors of the light appearance, in the same order.
    static let light: [UInt32] = [
        0x1D1D1F, 0xB91C1C, 0x087F5B, 0x8A5A00, 0x0050B3, 0x8E24AA, 0x00707F, 0x5A5A5F,
        0x6E6E73, 0xD32F2F, 0x0B8F68, 0xA66B00, 0x0064E1, 0xA33EBF, 0x00828F, 0x2B2B2E,
    ]

    /// The palette as SwiftTerm colors.
    static func colors(dark isDark: Bool) -> [SwiftTerm.Color] {
        (isDark ? dark : light).map { hex in
            SwiftTerm.Color(
                red8: UInt16((hex >> 16) & 0xFF), green8: UInt16((hex >> 8) & 0xFF), blue8: UInt16(hex & 0xFF))
        }
    }
}
