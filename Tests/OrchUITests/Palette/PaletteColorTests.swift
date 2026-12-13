// Contrast of the new color pairs of the palette and the diff view.
// Each text pair must pass 4.5:1 and each glyph pair 3:1, in dark and light.
import Testing

@testable import OrchUI

@Suite("Palette and diff colors")
struct PaletteColorTests {
    struct Mode: Sendable {
        let name: String
        let sunken: UInt32
        let raised: UInt32
        let primary: UInt32
        let secondary: UInt32
        let ready: UInt32
        let failed: UInt32
        let accent: UInt32
    }

    static let modes = [
        Mode(
            name: "dark", sunken: Tokens.Palette.bgSunken.dark, raised: Tokens.Palette.bgRaised.dark,
            primary: Tokens.Palette.textPrimary.dark, secondary: Tokens.Palette.textSecondary.dark,
            ready: Tokens.Palette.statusReady.dark, failed: Tokens.Palette.statusFailed.dark,
            accent: Tokens.Palette.accentSelection.dark),
        Mode(
            name: "light", sunken: Tokens.Palette.bgSunken.light, raised: Tokens.Palette.bgRaised.light,
            primary: Tokens.Palette.textPrimary.light, secondary: Tokens.Palette.textSecondary.light,
            ready: Tokens.Palette.statusReady.light, failed: Tokens.Palette.statusFailed.light,
            accent: Tokens.Palette.accentSelection.light),
    ]

    @Test("code text on an added or a deleted row passes 4.5:1", arguments: modes)
    func codeText(mode: Mode) {
        for status in [mode.ready, mode.failed] {
            let row = ColorToken.blend(status, over: mode.sunken, opacity: Double(DiffMetrics.tintOpacity))
            #expect(ColorToken.contrast(mode.primary, row) >= 4.5, "\(mode.name) code text on tint \(String(row, radix: 16))")
        }
    }

    @Test("line numbers pass 4.5:1: text.primary on a changed gutter, text.secondary on a plain one", arguments: modes)
    func gutterNumbers(mode: Mode) {
        for status in [mode.ready, mode.failed] {
            let gutter = ColorToken.blend(status, over: mode.sunken, opacity: Double(DiffMetrics.gutterTintOpacity))
            #expect(
                ColorToken.contrast(mode.primary, gutter) >= 4.5, "\(mode.name) gutter number on \(String(gutter, radix: 16))")
        }
        #expect(ColorToken.contrast(mode.secondary, mode.sunken) >= 4.5)
    }

    @Test("the signs of the counts pass 3:1 and the digits pass 4.5:1 on bg.raised", arguments: modes)
    func counts(mode: Mode) {
        #expect(ColorToken.contrast(mode.ready, mode.raised) >= 3)
        #expect(ColorToken.contrast(mode.failed, mode.raised) >= 3)
        #expect(ColorToken.contrast(mode.primary, mode.raised) >= 4.5)
    }

    @Test("white text on the selected row passes 4.5:1", arguments: modes)
    func selectedRow(mode: Mode) {
        #expect(ColorToken.contrast(0xFFFFFF, mode.accent) >= 4.5)
    }

    @Test("each state glyph passes 3:1 and the state word passes 4.5:1 on the plain panel", arguments: modes)
    func stateWords(mode: Mode) {
        let isDark = mode.name == "dark"
        for state in PaletteState.allCases {
            let color = isDark ? state.color.dark : state.color.light
            #expect(ColorToken.contrast(color, mode.raised) >= 3, "\(mode.name) glyph \(state.label)")
        }
        #expect(ColorToken.contrast(mode.secondary, mode.raised) >= 4.5)
    }
}
