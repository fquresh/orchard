import SwiftUI
import Synchronization

public nonisolated enum OrchardTheme: String, CaseIterable, Sendable {
    case orchard = "Orchard"
    case light = "Light"
    case dark = "Dark"

    public static let key = "orchard.appearance"
    // AppKit resolves dynamic colors outside SwiftUI's environment, including on drawing threads.
    private static let current = Mutex<OrchardTheme>(.dark)
    public func activate() { Self.current.withLock { $0 = self } }
    static var evergreen: Bool { current.withLock { $0 == .orchard } }

    static let highContrastColors: [String: UInt32] = [
        "bg.window": 0x031F1E, "bg.raised": 0x0C3330, "bg.sunken": 0x021918, "bg.hover": 0x16443C,
        "border.subtle": 0x5A8F85, "border.strong": 0x6CA398,
        "text.primary": 0xFFF9E8, "text.secondary": 0xFFF9E8, "text.tertiary": 0xB4CFC0,
        "accent.selection": 0xE6EE9C, "status.needs": 0xFFE07D, "status.failed": 0xFF947D,
        "status.suspect": 0xF7B8D3, "status.working": 0x99DFBE, "status.ready": 0xE6EE9C,
        "status.idle": 0xBDD6CA, "fill.warning": 0xFFE07D,
    ]

    static let colors: [String: UInt32] = [
        "bg.window": 0x052B2A, "bg.raised": 0x103B37, "bg.sunken": 0x032321, "bg.hover": 0x194840,
        "border.subtle": 0x27554D, "border.strong": 0x457269,
        "text.primary": 0xFFF3D5, "text.secondary": 0xB4CFC0, "text.tertiary": 0x789F91,
        "accent.selection": 0xD3DC87, "status.needs": 0xFFD276, "status.failed": 0xFF8369,
        "status.suspect": 0xF2ACCA, "status.working": 0x89CFAD, "status.ready": 0xD3DC87,
        "status.idle": 0x90B4A5, "fill.warning": 0xFFD276,
    ]
}

struct ThemePicker: View {
    @AppStorage(OrchardTheme.key) var theme = OrchardTheme.orchard
    var body: some View {
        Picker("Theme", selection: Binding(get: { theme }, set: { value in
            value.activate()
            theme = value
        })) {
            ForEach(OrchardTheme.allCases, id: \.self) { value in
                Text(value.rawValue).tag(value)
            }
        }
    }
}
