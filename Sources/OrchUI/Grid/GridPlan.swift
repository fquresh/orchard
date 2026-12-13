// The plan of the card grid: its sections and their items, as plain values.
// The collection view shows a plan. A new plan is made only when the order, a section or an expansion changes,
// so the text changes of an agent never touch the plan.
import CoreGraphics
import OrchCore

/// The name of one section of the grid. The grid puts each header, each card block and each row block in its
/// own section, so each section has one layout kind.
nonisolated enum GridSectionID: Hashable, Sendable {
    /// The header row of a fleet section.
    case header(FleetSection)
    /// The cards of Needs Attention or Active.
    case cards(FleetSection)
    /// The "Show N More" button of Active (rule L5).
    case showMore
    /// The collapsed row, or the box of rows, of Idle Today or Dormant.
    case rows(FleetSection)

    /// `true` for a section of cards.
    var isCards: Bool {
        if case .cards = self { return true }
        return false
    }
}

/// The name of one item of the grid. A card keeps its name when it moves to another section.
nonisolated enum GridItemID: Hashable, Sendable {
    /// The header of a fleet section.
    case header(FleetSection)
    /// The card of an agent.
    case card(AgentKey)
    /// The "Show N More" button.
    case showMore
    /// The collapsed row of Idle Today or Dormant.
    case summary(FleetSection)
    /// The box with one row for each agent of an expanded Idle Today or Dormant.
    case rowBox(FleetSection)
}

/// The sections and items of the grid for one layout.
///
/// Guarantees:
///   Needs Attention, Active (12 cards, then "Show N More"), Idle Today, Dormant.
/// - An empty fleet section has no header and no items (rule L4).
/// - Each item name occurs once in a plan.
nonisolated struct GridPlan: Equatable, Sendable {
    /// One section: its name, its items, and the gap above it.
    struct Section: Equatable, Sendable {
        var id: GridSectionID
        var items: [GridItemID]
        /// The gap above the section, in points.
        var topGap: CGFloat = 0
        /// The count of rows in a row box, 0 for each other section. The height of the box depends on it.
        var rowCount = 0
    }

    var sections: [Section] = []

    /// Rule L5: Active shows this count of cards before "Show N More".
    static let activeLimit = 12

    /// Makes the plan of a layout.
    /// - Parameters:
    ///   - showsAllActive: `true` after "Show N More", so Active shows each card.
    ///   - isIdleExpanded: `true` when Idle Today shows its rows.
    ///   - isDormantExpanded: `true` when Dormant shows its rows.
    static func make(
        layout: FleetLayout, showsAllActive: Bool, isIdleExpanded: Bool, isDormantExpanded: Bool
    ) -> GridPlan {
        var plan = GridPlan()
        let sectionGap = Tokens.Space.s4
        if !layout.needsAttention.isEmpty {
            plan.sections.append(Section(id: .header(.needsAttention), items: [.header(.needsAttention)]))
            plan.sections.append(Section(id: .cards(.needsAttention), items: layout.needsAttention.map(GridItemID.card)))
        }
        if !layout.active.isEmpty {
            let gap = layout.needsAttention.isEmpty ? 0 : sectionGap
            plan.sections.append(Section(id: .header(.active), items: [.header(.active)], topGap: gap))
            let hidden = layout.active.count - activeLimit
            if hidden > 0, !showsAllActive {
                plan.sections.append(Section(id: .cards(.active), items: layout.active.prefix(activeLimit).map(GridItemID.card)))
                plan.sections.append(Section(id: .showMore, items: [.showMore], topGap: Tokens.Space.s3))
            } else {
                plan.sections.append(Section(id: .cards(.active), items: layout.active.map(GridItemID.card)))
            }
        }
        for (section, keys, isExpanded) in [
            (FleetSection.idleToday, layout.idleToday, isIdleExpanded), (.dormant, layout.dormant, isDormantExpanded),
        ] where !keys.isEmpty {
            plan.sections.append(Section(id: .header(section), items: [.header(section)], topGap: sectionGap))
            if isExpanded {
                plan.sections.append(Section(id: .rows(section), items: [.rowBox(section)], rowCount: keys.count))
            } else {
                plan.sections.append(Section(id: .rows(section), items: [.summary(section)]))
            }
        }
        return plan
    }

    /// The section and the index of an item, or `nil` when the plan does not hold it.
    func indexPath(of item: GridItemID) -> (section: Int, item: Int)? {
        for (sectionIndex, section) in sections.enumerated() {
            if let itemIndex = section.items.firstIndex(of: item) { return (sectionIndex, itemIndex) }
        }
        return nil
    }

    /// The item that shows an agent: its card, or the row box that holds its row.
    func item(showing key: AgentKey, in layout: FleetLayout) -> GridItemID? {
        if indexPath(of: .card(key)) != nil { return .card(key) }
        for section in [FleetSection.idleToday, .dormant] where indexPath(of: .rowBox(section)) != nil {
            let keys = section == .idleToday ? layout.idleToday : layout.dormant
            if keys.contains(key) { return .rowBox(section) }
        }
        return nil
    }
}
