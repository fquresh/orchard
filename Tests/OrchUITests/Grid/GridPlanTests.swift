// The plan, the sizes, the scroll math and the keys of the AppKit card grid.
import AppKit
import CoreGraphics
import OrchCore
import Testing

@testable import OrchUI

private func keys(_ prefix: String, _ count: Int) -> [AgentKey] {
    (0..<count).map { AgentKey(machine: "m-test", id: "\(prefix)\($0)") }
}

private func layout(attention: Int = 0, active: Int = 0, idle: Int = 0, dormant: Int = 0) -> FleetLayout {
    var layout = FleetLayout()
    layout.needsAttention = keys("n", attention)
    layout.active = keys("a", active)
    layout.idleToday = keys("i", idle)
    layout.dormant = keys("d", dormant)
    return layout
}

@Suite struct GridPlanTests {
    @Test func emptyFleetHasNoSections() {
        let plan = GridPlan.make(layout: FleetLayout(), showsAllActive: false, isIdleExpanded: false, isDormantExpanded: false)
        #expect(plan.sections.isEmpty)
    }

    @Test func sectionsComeInTheOrderOfTheDesign() {
        let plan = GridPlan.make(
            layout: layout(attention: 2, active: 3, idle: 1, dormant: 1), showsAllActive: false, isIdleExpanded: false,
            isDormantExpanded: false)
        #expect(
            plan.sections.map(\.id) == [
                .header(.needsAttention), .cards(.needsAttention), .header(.active), .cards(.active),
                .header(.idleToday), .rows(.idleToday), .header(.dormant), .rows(.dormant),
            ])
        #expect(plan.sections[1].items == keys("n", 2).map(GridItemID.card))
        #expect(plan.sections[5].items == [.summary(.idleToday)])
    }

    @Test func activeHeaderHasNoGapWithoutNeedsAttention() {
        let alone = GridPlan.make(layout: layout(active: 1), showsAllActive: false, isIdleExpanded: false, isDormantExpanded: false)
        #expect(alone.sections.first?.topGap == 0)
        let below = GridPlan.make(
            layout: layout(attention: 1, active: 1), showsAllActive: false, isIdleExpanded: false, isDormantExpanded: false)
        #expect(below.sections[2].topGap == Tokens.Space.s4)
    }

    @Test func activeShowsTwelveCardsAndThenShowMore() {
        let fleet = layout(active: 15)
        let short = GridPlan.make(layout: fleet, showsAllActive: false, isIdleExpanded: false, isDormantExpanded: false)
        #expect(short.sections.map(\.id) == [.header(.active), .cards(.active), .showMore])
        #expect(short.sections[1].items.count == GridPlan.activeLimit)
        let all = GridPlan.make(layout: fleet, showsAllActive: true, isIdleExpanded: false, isDormantExpanded: false)
        #expect(all.sections.map(\.id) == [.header(.active), .cards(.active)])
        #expect(all.sections[1].items.count == 15)
    }

    @Test func expandedSectionIsOneBoxOfRows() {
        let fleet = layout(idle: 3, dormant: 2)
        let plan = GridPlan.make(layout: fleet, showsAllActive: false, isIdleExpanded: true, isDormantExpanded: false)
        #expect(plan.sections[1].items == [.rowBox(.idleToday)])
        #expect(plan.sections[1].rowCount == 3)
        #expect(plan.sections[3].items == [.summary(.dormant)])
        #expect(plan.item(showing: fleet.idleToday[2], in: fleet) == .rowBox(.idleToday))
        #expect(plan.item(showing: fleet.dormant[0], in: fleet) == nil)
    }

    @Test func eachItemOccursOnce() {
        let plan = GridPlan.make(
            layout: layout(attention: 4, active: 20, idle: 5, dormant: 5), showsAllActive: true, isIdleExpanded: true,
            isDormantExpanded: true)
        let items = plan.sections.flatMap(\.items)
        #expect(Set(items).count == items.count)
        #expect(plan.indexPath(of: .card(keys("a", 20)[13]))?.item == 13)
    }
}

@Suite struct GridMetricsTests {
    @Test func columnCountFollowsTheDesign() {
        // 2 * 300 + 12 is the smallest content for 2 columns.
        #expect(GridMetrics(width: 612 + 2 * GridMetrics.margin).columns == 2)
        #expect(GridMetrics(width: 611 + 2 * GridMetrics.margin).columns == 1)
        #expect(GridMetrics(width: 5000).columns == Tokens.Size.maxColumns)
    }

    @Test func columnWidthStaysBetweenTheLimits() {
        #expect(GridMetrics(width: 200).columnWidth == Tokens.Size.card.minWidth)
        #expect(GridMetrics(width: 5000).columnWidth == Tokens.Size.card.maxWidth)
    }

    /// A content width of 1027 pt gives 3 columns of 334.33 pt. The SwiftUI grid snapped each edge to a pixel,
    /// so at 2x the cards were 669, 668 and 669 pixels wide.
    /// The Dormant row and the headers end where the row of cards ends.
    /// At 678 pt the cards stop at their max width, so the row of cards is narrower than the content.
    @Test func rowWidthEndsAtTheLastCard() {
        for width in stride(from: CGFloat(419), through: 2400, by: 7) {
            let metrics = GridMetrics(width: width)
            let row = metrics.rowWidth(scale: 2)
            #expect(row <= metrics.contentWidth + 0.001, "width \(width)")
            #expect(row == metrics.cardFrames(scale: 2).last?.maxX, "width \(width)")
        }
        let wide = GridMetrics(width: 5000)
        #expect(wide.rowWidth(scale: 2) < wide.contentWidth)
        // Below the 2 margins the row width is not positive. The grid then keeps the plain margins.
        #expect(GridMetrics(width: 20).rowWidth(scale: 2) <= 0)
    }

    @Test func cardEdgesSnapToPixelsLikeTheSwiftUIGrid() {
        let frames = GridMetrics(width: 1027 + 2 * GridMetrics.margin).cardFrames(scale: 2)
        #expect(frames.map { $0.width * 2 } == [669, 668, 669])
        #expect(frames.map { $0.minX * 2 } == [0, 693, 1385])
        #expect(frames.allSatisfy { $0.height == GridMetrics.cardHeight })
    }

    @Test func rowBoxHeightCountsRowsGapsAndPadding() {
        #expect(GridMetrics.rowBoxHeight(count: 1) == 2 * GridMetrics.rowBoxPadding + GridMetrics.rowHeight)
        #expect(GridMetrics.rowBoxHeight(count: 3) == GridMetrics.rowTop(index: 3) - GridMetrics.rowGap + GridMetrics.rowBoxPadding)
    }
}

@Suite struct GridScrollTests {
    private let visible = CGRect(x: 0, y: 100, width: 500, height: 300)

    @Test func rectInFullViewDoesNotScroll() {
        #expect(GridScroll.target(for: CGRect(x: 0, y: 150, width: 300, height: 136), visible: visible, contentHeight: 2000) == 100)
    }

    @Test func rectAboveScrollsToItsTop() {
        #expect(GridScroll.target(for: CGRect(x: 0, y: 40, width: 300, height: 136), visible: visible, contentHeight: 2000) == 40)
    }

    @Test func rectBelowScrollsTheLeastDistance() {
        #expect(GridScroll.target(for: CGRect(x: 0, y: 350, width: 300, height: 136), visible: visible, contentHeight: 2000) == 186)
    }

    @Test func targetStaysInTheContent() {
        #expect(GridScroll.target(for: CGRect(x: 0, y: 1950, width: 300, height: 136), visible: visible, contentHeight: 2000) == 1700)
        #expect(GridScroll.target(for: CGRect(x: 0, y: 50, width: 300, height: 136), visible: visible, contentHeight: 200) == 0)
    }
}

@Suite struct GridKeyTests {
    @Test func keysOfTheGrid() {
        let plain: NSEvent.ModifierFlags = [.numericPad, .function]
        #expect(GridKey(keyCode: 123, modifiers: plain) == .move(.left))
        #expect(GridKey(keyCode: 124, modifiers: plain) == .move(.right))
        #expect(GridKey(keyCode: 125, modifiers: plain) == .move(.down))
        #expect(GridKey(keyCode: 126, modifiers: plain) == .move(.up))
        #expect(GridKey(keyCode: 36, modifiers: []) == .open)
        #expect(GridKey(keyCode: 49, modifiers: []) == .toggleInspector)
        #expect(GridKey(keyCode: 53, modifiers: []) == .close)
        #expect(GridKey(keyCode: 0, modifiers: []) == nil)
    }

    @Test func modifiedKeysGoToTheMenus() {
        #expect(GridKey(keyCode: 125, modifiers: [.command]) == nil)
        #expect(GridKey(keyCode: 36, modifiers: [.shift]) == nil)
    }
}

@Suite struct CardButtonStateTests {
    @Test func openActsOnALiveCard() {
        #expect(CardButtonState.make(.open, isStale: false, canRun: nil).isEnabled)
        #expect(!CardButtonState.make(.open, isStale: true, canRun: true).isEnabled)
    }

    @Test func otherButtonsNeedARunner() {
        let none = CardButtonState.make(.approve, isStale: false, canRun: nil)
        #expect(!none.isEnabled)
        #expect(none.help.contains("command path"))
        #expect(CardButtonState.make(.approve, isStale: false, canRun: true).isEnabled)
        #expect(!CardButtonState.make(.deny, isStale: false, canRun: false).isEnabled)
    }
}

@MainActor
@Suite struct GridMenuTests {
    private let key = AgentKey(machine: "m-test", id: "cc:0b5e-41")

    @Test func menuHasTheItemsOfTheDesign() {
        let items = GridMenuItem.items(for: key, isStale: false, runner: nil)
        #expect(
            items.map(\.title) == [
                "Open", "Open in Terminal", "Send Prompt", "Interrupt", "Snooze", "Mute", "Pin", "Mark Seen",
                "Copy Session ID", "End Session",
            ])
        #expect(items.filter(\.isEnabled).map(\.title) == ["Open", "Copy Session ID"])
        #expect(items.first { $0.title == "Copy Session ID" }?.command == .copy("0b5e-41"))
    }

    @Test func sessionIDIsTheWholeIdWithoutAPrefix() {
        #expect(GridMenuItem.sessionID(of: AgentKey(machine: "m", id: "plain")) == "plain")
        #expect(GridMenuItem.sessionID(of: AgentKey(machine: "m", id: "cc:")) == "cc:")
    }
}
