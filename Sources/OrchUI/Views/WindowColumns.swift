// The widths of the 3 columns of the fleet window: the sidebar, the fleet content and the inspector.
// The window used `NavigationSplitView` before. At 1,280 pt with the inspector open, its columns did not fit:
// the sidebar shrank to about 80 pt and the inspector content ran past the window edge.
// The split view sizes its columns from the ideal sizes of their content, and a test cannot see that layout off
// screen. This plan is a pure function of the window width, so each width has one known result.
import CoreGraphics

/// The widths of the window columns for one window width.
///
/// Guarantees:
/// - `sidebar + content + inspector + dividers == width` for each width of at least `Tokens.Size.windowMin.width`.
/// - The content is at least `WindowColumns.contentMin` wide. The inspector, when open, is at least its min width.
/// - The sidebar is either collapsed (`sidebar == nil`) or at least its min width. It never shrinks below it.
/// - The sidebar collapses when the inspector is open and the window is narrower than `sidebarWithInspectorWidth`,
///   or when the 3 columns do not fit at their min widths (as Xcode and Mail do).
nonisolated struct WindowColumns: Equatable, Sendable {
    /// The width of the sidebar, or `nil` when the sidebar is collapsed.
    var sidebar: CGFloat?
    /// The width of the fleet content.
    var content: CGFloat
    /// The width of the inspector, or `nil` when the inspector is closed.
    var inspector: CGFloat?

    /// The width of one divider between 2 columns: one hairline.
    static let divider: CGFloat = 1
    /// The smallest width of the fleet content: the room that the smallest window leaves next to the smallest
    /// inspector (760 - 340 - 1). It holds one card column of 300 pt with its 2 margins of 16 pt, and the compact
    /// count strip.
    static let contentMin: CGFloat = Tokens.Size.windowMin.width - Tokens.Size.inspector.min - divider
    /// Below this window width an open inspector collapses the sidebar.
    static let sidebarWithInspectorWidth: CGFloat = 1000

    /// The sidebar: min, ideal, max.
    static let sidebarRange = Tokens.Size.sidebar
    /// The inspector: min, ideal, max.
    static let inspectorRange = Tokens.Size.inspector

    /// `true` when the sidebar has room in a window of `width`.
    static func sidebarFits(width: CGFloat, inspectorOpen: Bool) -> Bool {
        var needed = sidebarRange.min + divider + contentMin
        if inspectorOpen {
            guard width >= sidebarWithInspectorWidth else { return false }
            needed += inspectorRange.min + divider
        }
        return width >= needed
    }

    /// The plan for one window.
    /// - Parameters:
    ///   - width: the width of the window content.
    ///   - showsSidebar: `false` when the user hid the sidebar.
    ///   - inspectorOpen: `true` when the inspector shows.
    ///   - sidebarWidth: the width that the user chose for the sidebar, or its ideal width.
    ///   - inspectorWidth: the width that the user chose for the inspector, or its ideal width.
    static func plan(
        width: CGFloat, showsSidebar: Bool, inspectorOpen: Bool,
        sidebarWidth: CGFloat = Tokens.Size.sidebar.ideal, inspectorWidth: CGFloat = Tokens.Size.inspector.ideal
    ) -> WindowColumns {
        let width = max(0, width)
        let inspector = inspectorOpen ? clamp(inspectorWidth, inspectorRange) : nil
        let sidebar = showsSidebar && sidebarFits(width: width, inspectorOpen: inspectorOpen)
            ? clamp(sidebarWidth, sidebarRange) : nil
        // The content keeps its min width. The other columns give way: the sidebar first, then the inspector.
        // Reason: the sidebar holds short scope names, and the inspector holds the text that the user reads.
        let dividers = CGFloat((sidebar == nil ? 0 : 1) + (inspector == nil ? 0 : 1)) * divider
        var excess = (sidebar ?? 0) + (inspector ?? 0) + dividers + contentMin - width
        var planned = WindowColumns(sidebar: sidebar, content: 0, inspector: inspector)
        if excess > 0, let side = sidebar {
            let cut = min(excess, side - sidebarRange.min)
            planned.sidebar = side - cut
            excess -= cut
        }
        if excess > 0, let side = inspector {
            planned.inspector = side - min(excess, side - inspectorRange.min)
        }
        planned.content = max(0, width - (planned.sidebar ?? 0) - (planned.inspector ?? 0) - dividers)
        return planned
    }

    /// The width of a column, within its min and max.
    static func clamp(_ value: CGFloat, _ range: (min: CGFloat, ideal: CGFloat, max: CGFloat)) -> CGFloat {
        guard value.isFinite else { return range.ideal }
        return min(range.max, max(range.min, value))
    }
}
