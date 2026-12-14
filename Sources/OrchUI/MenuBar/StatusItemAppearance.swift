// What the menu bar item shows: the count of "Needs you", and a red dot for a failure.
import AppKit

/// The look of the status item for one set of counts. It is a pure value, so a test reads each case.
public nonisolated struct StatusItemAppearance: Sendable, Equatable {
    /// The count text next to the symbol, or `nil` when no agent needs the user.
    public let title: String?
    /// `true` when a failure exists. The symbol then carries a red dot.
    public let showsFailedDot: Bool
    /// The SF Symbol name. The filled hand shows when the user must act.
    public let symbolName: String
    /// The VoiceOver label of the item.
    public let accessibilityLabel: String

    /// The largest count that the title shows as a number. Reason: the menu bar item must stay narrow.
    public static let maxShownCount = 99

    /// The look for a set of counts.
    public init(_ tally: AttentionTally) {
        if tally.needsYou > 0 {
            title = tally.needsYou > Self.maxShownCount ? "\(Self.maxShownCount)+" : "\(tally.needsYou)"
            symbolName = "hand.raised.fill"
        } else {
            title = nil
            symbolName = "square.stack"
        }
        showsFailedDot = tally.failed > 0
        var parts: [String] = []
        if tally.needsYou > 0 { parts.append(tally.needsYou == 1 ? "1 agent needs you" : "\(tally.needsYou) agents need you") }
        if tally.failed > 0 { parts.append(tally.failed == 1 ? "1 failed" : "\(tally.failed) failed") }
        if tally.suspect > 0 { parts.append(tally.suspect == 1 ? "1 suspect" : "\(tally.suspect) suspect") }
        accessibilityLabel = parts.isEmpty ? "Agent fleet, all clear" : "Agent fleet, " + parts.joined(separator: ", ")
    }
}

/// Draws the image of the status item.
enum StatusItemImage {
    /// The size of the image in points. Reason: standard macOS menu bar items are 18 pt tall, and the bundled
    /// AppIcon squircle includes standard macOS icon padding so an 18×18 frame aligns optically with system items.
    static let size = NSSize(width: 18, height: 18)
    /// The diameter of the red failure dot in points.
    static let dotDiameter: CGFloat = 6.5
    /// Width of the transparent halo punched around the failure dot so it separates cleanly from the app icon.
    static let dotHalo: CGFloat = 1

    /// Loads the bundled app icon once from `Orchard.app/Contents/Resources/AppIcon.icns`.
    /// Returns `nil` when running unbundled (such as in unit tests), where `make` falls back to SF Symbols.
    @MainActor
    static let bundledAppIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }()

    /// The image for an appearance. Uses the Orchard app icon when available, falling back to an SF Symbol when
    /// running unbundled; a failure adds a red dot in the top-right corner.
    @MainActor
    static func make(_ appearance: StatusItemAppearance, appIcon: NSImage? = nil) -> NSImage {
        let icon = appIcon ?? bundledAppIcon
        let symbol: NSImage?
        if icon == nil {
            let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                .applying(.init(paletteColors: [.labelColor]))
            symbol = NSImage(systemSymbolName: appearance.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
        } else {
            symbol = nil
        }
        let showsDot = appearance.showsFailedDot
        let image = NSImage(size: size, flipped: false) { rect in
            if let icon {
                NSGraphicsContext.current?.imageInterpolation = .high
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else if let symbol {
                let origin = NSPoint(
                    x: (rect.width - symbol.size.width) / 2, y: (rect.height - symbol.size.height) / 2)
                symbol.draw(in: NSRect(origin: origin, size: symbol.size))
            }
            if showsDot {
                let dot = NSRect(
                    x: rect.maxX - dotDiameter, y: rect.maxY - dotDiameter, width: dotDiameter, height: dotDiameter)
                if icon != nil, let context = NSGraphicsContext.current {
                    context.saveGraphicsState()
                    context.compositingOperation = .copy
                    NSColor.clear.setFill()
                    NSBezierPath(ovalIn: dot.insetBy(dx: -dotHalo, dy: -dotHalo)).fill()
                    context.restoreGraphicsState()
                }
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = appearance.accessibilityLabel
        return image
    }
}
