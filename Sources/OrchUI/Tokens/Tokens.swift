// The visual language of the app as one file: colors for dark and light, spacing, type sizes, sizes and radii.
// A view never writes a color, a font size or a radius as a literal. It reads a token from this file.
import AppKit
import SwiftUI

/// One color of the visual language, with a value for the dark and for the light appearance.
///
/// Orchard supplies its own palette in the standard dark appearance.
/// With "Increase Contrast" on, the token gives its high contrast value when it has one.
public nonisolated struct ColorToken: Sendable, Hashable {
    /// The name of the token in, for example `status.needs`.
    public let name: String
    /// The color in the dark appearance, as `0xRRGGBB`.
    public let dark: UInt32
    /// The color in the light appearance, as `0xRRGGBB`.
    public let light: UInt32
    /// The color in the dark appearance with "Increase Contrast" on.
    public let darkHighContrast: UInt32
    /// The color in the light appearance with "Increase Contrast" on.
    public let lightHighContrast: UInt32

    /// Creates a token. A high contrast value that is absent equals the normal value.
    public init(_ name: String, dark: UInt32, light: UInt32, darkHighContrast: UInt32? = nil, lightHighContrast: UInt32? = nil) {
        self.name = name
        self.dark = dark
        self.light = light
        self.darkHighContrast = darkHighContrast ?? dark
        self.lightHighContrast = lightHighContrast ?? light
    }

    /// The color for AppKit views. It resolves again when the appearance changes.
    public var nsColor: NSColor {
        let token = self
        let evergreen = OrchardTheme.evergreen
        let contrastShade = evergreen
            ? (OrchardTheme.highContrastColors[name] ?? OrchardTheme.colors[name] ?? token.darkHighContrast)
            : token.darkHighContrast
        let shade = evergreen ? OrchardTheme.colors[name] ?? dark : dark
        return NSColor(name: NSColor.Name(evergreen ? "evergreen." + name : name)) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ])
            switch match {
            case .some(.darkAqua): return ColorToken.makeColor(shade)
            case .some(.accessibilityHighContrastDarkAqua): return ColorToken.makeColor(contrastShade)
            case .some(.accessibilityHighContrastAqua): return ColorToken.makeColor(token.lightHighContrast)
            default: return ColorToken.makeColor(token.light)
            }
        }
    }

    /// The color for SwiftUI views.
    public var color: Color { Color(nsColor: nsColor) }

    /// The red, green and blue parts of a `0xRRGGBB` value, each from 0 to 1.
    public static func components(_ hex: UInt32) -> (red: Double, green: Double, blue: Double) {
        (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }

    private static func makeColor(_ hex: UInt32) -> NSColor {
        let parts = components(hex)
        return NSColor(srgbRed: parts.red, green: parts.green, blue: parts.blue, alpha: 1)
    }

    /// The contrast ratio of two `0xRRGGBB` colors by the WCAG 2 formula, from 1 to 21.
    public static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ value: Double) -> Double {
                value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let parts = components(hex)
            return 0.2126 * channel(parts.red) + 0.7152 * channel(parts.green) + 0.0722 * channel(parts.blue)
        }
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The color that results when `top` lies over `base` with an opacity from 0 to 1.
    public static func blend(_ top: UInt32, over base: UInt32, opacity: Double) -> UInt32 {
        let t = components(top), b = components(base)
        func mix(_ x: Double, _ y: Double) -> UInt32 { UInt32((255 * (x * opacity + y * (1 - opacity))).rounded()) }
        return mix(t.red, b.red) << 16 | mix(t.green, b.green) << 8 | mix(t.blue, b.blue)
    }
}

/// The tokens of the visual language.
public nonisolated enum Tokens {
    /// The color tokens.
    public enum Palette {
        /// The content area behind cards and tables.
        public static let bgWindow = ColorToken("bg.window", dark: 0x1E1E1E, light: 0xFFFFFF)
        /// Cards and banners.
        public static let bgRaised = ColorToken("bg.raised", dark: 0x2A2A2C, light: 0xF5F5F7)
        /// The timeline and other streams.
        public static let bgSunken = ColorToken("bg.sunken", dark: 0x171717, light: 0xFAFAFA)
        /// Hover and selection fill on cards and rows.
        public static let bgHover = ColorToken("bg.hover", dark: 0x323234, light: 0xEDEDF0)
        /// Card border and dividers. With "Increase Contrast" on it equals `borderStrong`.
        public static let borderSubtle = ColorToken(
            "border.subtle", dark: 0x3A3A3C, light: 0xE5E5EA, darkHighContrast: 0x48484A, lightHighContrast: 0xC7C7CC)
        /// Input border.
        public static let borderStrong = ColorToken("border.strong", dark: 0x48484A, light: 0xC7C7CC)
        /// Main text.
        public static let textPrimary = ColorToken("text.primary", dark: 0xEBEBF0, light: 0x1D1D1F)
        /// Metadata and idle names. With "Increase Contrast" on it equals `textPrimary`.
        public static let textSecondary = ColorToken(
            "text.secondary", dark: 0xA1A1A6, light: 0x636366, darkHighContrast: 0xEBEBF0, lightHighContrast: 0x1D1D1F)
        /// Placeholder text, disabled text, and marks that repeat a signal (a separator dot, a chevron next to its
        /// label, the symbol of an empty state) only. It fails 4.5:1, so no data uses it: a count, an age, a time
        /// or a label uses `textSecondary`.
        public static let textTertiary = ColorToken("text.tertiary", dark: 0x6E6E73, light: 0x86868B)
        /// The outline of the selected card, and the emphasized selection background.
        public static let accentSelection = ColorToken("accent.selection", dark: 0x0059D1, light: 0x0064E1)

        /// The state `needs_input`. The light value fails 3:1 on the doubled tint of "Increase Contrast",
        /// so that mode uses a darker amber: 4.15:1 on that tint, 4.5:1 or more on each light surface.
        public static let statusNeeds = ColorToken(
            "status.needs", dark: 0xFFD60A, light: 0xB27D00, lightHighContrast: 0x8F6400)
        /// The state `failed`.
        public static let statusFailed = ColorToken("status.failed", dark: 0xFF4245, light: 0xB91C1C)
        /// The state `suspect`.
        public static let statusSuspect = ColorToken("status.suspect", dark: 0xFF9BD2, light: 0xB5179E)
        /// The state `working`.
        public static let statusWorking = ColorToken("status.working", dark: 0x2F8CFF, light: 0x0088FF)
        /// The state `ready`.
        public static let statusReady = ColorToken("status.ready", dark: 0x3DD68C, light: 0x087F5B)
        /// The states `idle`, `ended` and `unknown`.
        public static let statusIdle = ColorToken("status.idle", dark: 0x8E8E93, light: 0x86868B)

        /// The fill of a context meter near its limit. The light amber of `status.needs` gives only 2.1:1 on the
        /// track, so the fill uses a darker amber: 3.1:1 on `border.strong`, and 3.7:1 on the `text.tertiary` track
        /// of "Increase Contrast" (WCAG 1.4.11 asks 3:1).
        public static let fillWarning = ColorToken(
            "fill.warning", dark: 0xFFD60A, light: 0x8F6400, lightHighContrast: 0x3D2B00)

        /// Each surface token. A text token and a status token must stay readable on each one.
        public static let surfaces = [bgWindow, bgRaised, bgSunken, bgHover]
        /// Each status token, in rank order.
        public static let statuses = [statusNeeds, statusFailed, statusSuspect, statusWorking, statusReady, statusIdle]
        /// Each token of the palette.
        public static let all =
            surfaces + [borderSubtle, borderStrong, textPrimary, textSecondary, textTertiary, accentSelection, fillWarning]
            + statuses
    }

    /// The opacity of the status tint of an attention card over `bgRaised`.
    /// Reason for the values: the architect review of mockup 01 found 8% too strong in dark mode. The leading bar
    /// and the glyph carry the state; the tint only groups the card with its section.
    public enum Tint {
        /// Dark appearance.
        public static let dark = 0.05
        /// Light appearance.
        public static let light = 0.04
        /// The factor with "Increase Contrast" on (rule 8).
        public static let highContrastFactor = 2.0
    }

    /// The opacity of a card whose device link is not live.
    public static let staleOpacity = 0.5

    /// The spacing steps.
    public enum Space {
        /// Between a glyph and its number.
        public static let s1: CGFloat = 2
        /// Between lines in a card. Between an icon and a label.
        public static let s2: CGFloat = 4
        /// Between chips. Inner padding of chips and inputs.
        public static let s3: CGFloat = 8
        /// The gap between the rows of a card.
        public static let row: CGFloat = 6
        /// Card padding. Grid gap.
        public static let s4: CGFloat = 12
        /// Content margins.
        public static let s5: CGFloat = 16
        /// Between sections.
        public static let s6: CGFloat = 24
        /// Empty-state padding.
        public static let s7: CGFloat = 32
    }

    /// The corner radii.
    public enum Radius {
        /// Small buttons, key hints and table row highlights.
        public static let chip: CGFloat = 6
        /// The harness chip.
        public static let harnessChip: CGFloat = 4
        /// Inputs and banners.
        public static let input: CGFloat = 8
        /// Cards.
        public static let card: CGFloat = 10
        /// The leading bar of an attention card.
        public static let bar: CGFloat = 1.5
    }

    /// The fixed sizes of the layout.
    public enum Size {
        static let machines = CGSize(width: 420, height: 460)
        static let onboarding = CGSize(width: 500, height: 440)
        static let tailscaleSetup = CGSize(width: 480, height: 380)

        /// The smallest window.
        public static let windowMin = CGSize(width: 760, height: 520)
        /// The default window.
        public static let windowDefault = CGSize(width: 1280, height: 800)
        /// The sidebar: minimum, ideal, maximum.
        public static let sidebar: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (200, 220, 260)
        /// The inspector: minimum, ideal, maximum.
        public static let inspector: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (340, 380, 560)
        /// The count strip on one line, fixed above the scroll view.
        public static let countStripHeight: CGFloat = 40
        /// A section header, and a collapsed section row.
        public static let sectionHeaderHeight: CGFloat = 28
        /// The card: smallest and largest width, and the fixed height.
        /// Reason for the height: 5 rows (16, 18, 16, 16, 22) with 4 gaps of 6 and a padding of 12 on each side.
        public static let card: (minWidth: CGFloat, maxWidth: CGFloat, height: CGFloat) = (300, 420, 136)
        /// The largest count of card columns.
        public static let maxColumns = 6
        /// The plan bar on a card. Reason for the height: the architect review of mockup 01 found 4 pt hard to read
        public static let planBar = CGSize(width: 64, height: 5)
        /// The context meter in the inspector.
        public static let contextMeter = CGSize(width: 48, height: 4)
        /// The harness chip: height. The width follows the label.
        public static let chipHeight: CGFloat = 16
        /// The unread mark after a title.
        public static let unreadDot: CGFloat = 6
        /// A row of a card, and the action row of an attention card.
        public static let cardRow: CGFloat = 16
        /// The title row of a card.
        public static let cardTitleRow: CGFloat = 18
        /// A small button of an attention card.
        public static let cardButton: CGFloat = 22
        /// The width of the leading bar of an attention card.
        public static let attentionBarWidth: CGFloat = 3
        /// The state glyph on a card.
        public static let glyphCard: CGFloat = 16
        /// The state glyph in a table row, in the count strip and in the sidebar.
        public static let glyphRow: CGFloat = 14
        /// A table row.
        public static let tableRowHeight: CGFloat = 28
        /// A timeline row. Fixed, with no line wrap, so the layout cost does not depend on the line count.
        public static let timelineRowHeight: CGFloat = 20
        /// The smallest click target.
        public static let clickTarget: CGFloat = 24
        /// The width of the selection outline of a card.
        public static let selectionOutline: CGFloat = 2
    }

    /// The type scale. The sizes are the macOS text styles.
    public enum TypeSize {
        /// View titles and the title of the inspector.
        public static let title: CGFloat = 15
        /// The agent name on cards and rows, and body text.
        public static let body: CGFloat = 13
        /// The activity line.
        public static let callout: CGFloat = 12
        /// State label, repo, branch, device, age, chips and section headers.
        public static let sub: CGFloat = 11
        /// Key hints only. The smallest size of text to read.
        public static let micro: CGFloat = 10
        /// The harness chip only: a glyph-like label, not text to read.
        public static let chip: CGFloat = 9
    }
}

/// The fonts of the type scale.
public nonisolated enum Typeface {
    /// `type.title`: 15 semibold.
    public static let title = Font.system(size: Tokens.TypeSize.title, weight: .semibold)
    /// `type.headline`: 13 semibold.
    public static let headline = Font.system(size: Tokens.TypeSize.body, weight: .semibold)
    /// `type.body`: 13 regular.
    public static let body = Font.system(size: Tokens.TypeSize.body)
    /// `type.callout`: 12 regular.
    public static let callout = Font.system(size: Tokens.TypeSize.callout)
    /// `type.sub`: 11 regular.
    public static let sub = Font.system(size: Tokens.TypeSize.sub)
    /// `type.sub`: 11 semibold.
    public static let subStrong = Font.system(size: Tokens.TypeSize.sub, weight: .semibold)
    /// `type.micro`: 10 regular.
    public static let micro = Font.system(size: Tokens.TypeSize.micro)
    /// `type.chip`: SF Mono 9 semibold, for the harness chip only.
    public static let chip = Font.system(size: Tokens.TypeSize.chip, weight: .semibold, design: .monospaced)
    /// `type.callout` with monospaced digits, for a step age and the counts line.
    public static let calloutDigits = Font.system(size: Tokens.TypeSize.callout).monospacedDigit()
    /// `type.mono`: 12 monospaced.
    public static let mono = Font.system(size: Tokens.TypeSize.callout, design: .monospaced)
    /// `type.mono.small`: 11 monospaced.
    public static let monoSmall = Font.system(size: Tokens.TypeSize.sub, design: .monospaced)
    /// The number of a counter: 13 semibold with monospaced digits.
    public static let counter = Font.system(size: Tokens.TypeSize.body, weight: .semibold).monospacedDigit()
    /// A number that changes at size 11: monospaced digits, so the text does not shift.
    public static let subDigits = Font.system(size: Tokens.TypeSize.sub).monospacedDigit()
}

nonisolated extension ColorToken {
    /// The status color of a state.
    public static func status(_ state: StateStyle.Hue) -> ColorToken {
        switch state {
        case .needs: return Tokens.Palette.statusNeeds
        case .failed: return Tokens.Palette.statusFailed
        case .suspect: return Tokens.Palette.statusSuspect
        case .working: return Tokens.Palette.statusWorking
        case .ready: return Tokens.Palette.statusReady
        case .idle: return Tokens.Palette.statusIdle
        }
    }
}
