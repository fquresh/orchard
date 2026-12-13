// The card mode of the fleet: full cards for the agents that need the user or work,
// and one collapsed row each for "Idle Today" and "Dormant".
import OrchCore
import SwiftUI

/// The card mode.
///
/// Guarantees:
/// - The body reads no observable state, so a change of the fleet never runs it. The grid observes the store.
struct FleetCardsView: View {
    let store: FleetStore
    @Environment(\.cardActions) private var actions

    /// Makes the card mode.
    init(store: FleetStore) {
        self.store = store
    }

    /// The count of card columns for a width of the grid: min(6, floor((width + 12) / 312)). The arrow keys use it.
    nonisolated static func columnCount(width: CGFloat) -> Int {
        let count = Int((width + Tokens.Space.s4) / (Tokens.Size.card.minWidth + Tokens.Space.s4))
        return min(Tokens.Size.maxColumns, max(1, count))
    }

    /// The SwiftUI grid columns of the cards for the launch skeleton: one adaptive item of 300 to 420 pt.
    ///
    /// The count of columns comes from the width of the container, with the rule of `GridMetrics`.
    /// So the shapes have the size of the cards of the AppKit grid, up to 6 columns.
    /// Reason: a saved count must never set the width; 6 columns of 300 pt made the window 2,120 pt wide.
    static let skeletonColumns = [
        GridItem(
            .adaptive(minimum: Tokens.Size.card.minWidth, maximum: Tokens.Size.card.maxWidth), spacing: Tokens.Space.s4,
            alignment: .top)
    ]

    /// Rule L5: Active shows this count of cards before "Show N More".
    static let activeLimit = GridPlan.activeLimit

    var body: some View {
        let _ = FleetTrace.body("FleetCardsView")
        FleetGrid(store: store, actions: actions)
            .background(Tokens.Palette.bgWindow.color)
    }
}

/// The frame of a collapsed section: one row in a box. A click expands the section.
struct SummaryRowFrame<Content: View>: View {
    let spoken: String
    let action: () -> Void
    @ViewBuilder let content: Content

    /// The height of a collapsed section row.
    static var height: CGFloat { 36 }

    var body: some View {
        Button(action: action) {
            // No trailing spacer: a row with its own spacer ("Review" of Dormant) then puts its trailing part at the
            // trailing edge. With 2 spacers the free room split in 2, and "Review" sat in the middle (fault 2).
            HStack(spacing: Tokens.Space.s3) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Tokens.Space.s4)
            .frame(height: SummaryRowFrame.height)
            .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay {
                RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityHint("Expands the section")
    }
}

/// The collapsed row of "Idle Today": the names of the agents with their ages, in one line.
struct IdleSummaryRow: View {
    let agents: [AgentModel]
    let clock: FleetClock
    let expand: () -> Void

    /// The largest count of names in the row. Reason: more names do not fit the narrowest content width of 700 pt.
    static let maxNames = 6

    var body: some View {
        let shown = agents.prefix(IdleSummaryRow.maxNames)
        let rest = agents.count - shown.count
        SummaryRowFrame(spoken: spoken, action: expand) {
            StateGlyph(state: .idle, size: Tokens.Size.glyphRow)
            HStack(spacing: Tokens.Space.s5) {
                ForEach(shown) { agent in
                    HStack(spacing: Tokens.Space.s2) {
                        Text(agent.title)
                            .font(Typeface.body)
                            .foregroundStyle(Tokens.Palette.textPrimary.color)
                            .lineLimit(1)
                        Text(Format.age(sinceMs: agent.card.sinceMs, nowMs: clock.ageNowMs(since: agent.card.sinceMs)) ?? "")
                            .font(Typeface.subDigits)
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                            .fixedSize()
                    }
                    .opacity(agent.isStale ? Tokens.staleOpacity : 1)
                }
                if rest > 0 {
                    Text("+\(rest) more")
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .fixedSize()
                }
            }
        }
    }

    private var spoken: String {
        let names = agents.prefix(IdleSummaryRow.maxNames).map { agent in
            let age = agent.card.sinceMs.map { ", idle for \(Format.spokenAge(milliseconds: clock.ageNowMs(since: $0) - $0))" } ?? ""
            return agent.title + age
        }
        return "Idle today: " + names.joined(separator: "; ")
    }
}

/// The collapsed row of "Dormant": one summary line.
struct DormantSummaryRow: View {
    let layout: FleetLayout
    /// The sum of the context tokens of "Dormant", from `FleetStore.dormantContextTokens`.
    let contextTokens: Int64
    let clock: FleetClock
    let expand: () -> Void

    var body: some View {
        // A dormant state is days old: the 10 s clock is exact enough.
        let text = DormantSummaryRow.text(layout: layout, contextTokens: contextTokens, nowMs: clock.coarseMs)
        SummaryRowFrame(spoken: "Dormant: \(text)", action: expand) {
            StateGlyph(state: .ended, size: Tokens.Size.glyphRow)
            Text(text)
                .font(Typeface.body)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
            Spacer(minLength: Tokens.Space.s3)
            // Rule L6: the row reads as a "Review" action. The whole row is the button.
            Text("Review")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.accentSelection.color)
                .fixedSize()
        }
    }

    /// "4 agents. The oldest state is 6d old. They hold 130k context tokens."
    static func text(layout: FleetLayout, contextTokens: Int64, nowMs: Int64) -> String {
        let count = layout.dormant.count
        var text = count == 1 ? "1 agent." : "\(count) agents."
        if let oldest = layout.dormantOldestSinceMs {
            text += " The oldest state is \(Format.age(milliseconds: nowMs - oldest)) old."
        }
        if contextTokens > 0 {
            text += " \(count == 1 ? "It holds" : "They hold") \(Format.tokens(contextTokens)) context tokens."
        }
        return text
    }
}

/// The cards of each agent of a store in one row, with no window chrome. The picture tool uses it to show cards
/// at their real size, so a reader can check each row of the card spec.
public struct CardGalleryView: View {
    let store: FleetStore

    /// The width of each card in the gallery. Reason: the ideal width between the 300 and 420 pt limits.
    public nonisolated static let cardWidth: CGFloat = 340

    /// Creates the view.
    public init(store: FleetStore) {
        self.store = store
    }

    /// The size of the picture of `count` cards.
    public nonisolated static func size(count: Int) -> CGSize {
        let gaps = CGFloat(max(0, count - 1)) * Tokens.Space.s4
        return CGSize(
            width: CGFloat(count) * cardWidth + gaps + 2 * Tokens.Space.s6,
            height: Tokens.Size.card.height + 2 * Tokens.Space.s6)
    }

    public var body: some View {
        HStack(spacing: Tokens.Space.s4) {
            ForEach(store.layout.ordered.compactMap { store.agent($0) }) { agent in
                AgentCard(agent: agent, clock: store.clock, showsDevice: false) {}
                    .frame(width: CardGalleryView.cardWidth)
            }
        }
        .padding(Tokens.Space.s6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Tokens.Palette.bgWindow.color)
    }
}
