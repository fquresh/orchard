// The table mode of the fleet: one row for each agent, in the same sections and the same rank sort as the cards.
import OrchCore
import SwiftUI

/// The table mode. The widths of the columns come.
struct FleetTableView: View {
    @Bindable var store: FleetStore

    /// The column widths in points.
    enum Width {
        static let state: CGFloat = 28
        static let agent: CGFloat = 140
        /// The limits of the "Agent" column. Reason: the column "Activity" must take the free width.
        static let agentMin: CGFloat = 100
        static let agentMax: CGFloat = 220
        static let repo: CGFloat = 180
        static let repoMax: CGFloat = 260
        static let device: CGFloat = 72
        static let age: CGFloat = 64
        /// Reason: fits the plan bar of 64 pt and "12/12" at 11 pt.
        static let plan: CGFloat = 104
        static let context: CGFloat = 48
    }

    var body: some View {
        let _ = FleetTrace.body("FleetTableView")
        let layout = store.layout
        Table(of: AgentModel.self, selection: $store.selection) {
            TableColumn("") { agent in
                StateCell(agent: agent)
            }
            .width(Width.state)
            TableColumn("Agent") { agent in
                TitleCell(agent: agent)
            }
            .width(min: Width.agentMin, ideal: Width.agent, max: Width.agentMax)
            TableColumn("Now") { agent in
                ActivityCell(agent: agent)
            }
            TableColumn("Repo / Branch") { agent in
                PlaceCell(agent: agent)
            }
            .width(min: Width.agent, ideal: Width.repo, max: Width.repoMax)
            TableColumn("Device") { agent in
                DeviceCell(agent: agent)
            }
            .width(Width.device)
            TableColumn("Age") { agent in
                AgeCell(agent: agent, clock: store.clock)
            }
            .width(Width.age)
            .alignment(.trailing)
            TableColumn("Plan") { agent in
                PlanCell(agent: agent)
            }
            .width(Width.plan)
            TableColumn("Ctx") { agent in
                NumberCell(text: agent.card.context.map { String($0.dropFirst(4)) } ?? "", spoken: "context", agent: agent)
            }
            .width(Width.context)
            .alignment(.trailing)
        } rows: {
            ForEach(FleetSection.allCases, id: \.self) { section in
                let agents = layout[section].compactMap { store.agent($0) }
                if !agents.isEmpty {
                    Section("\(section.title)  \(agents.count)") {
                        ForEach(agents) { agent in
                            TableRow(agent)
                        }
                    }
                }
            }
        }
        .contextMenu(forSelectionType: AgentKey.self) { _ in
        } primaryAction: { keys in
            // A double click or Return on a row.
            if let key = keys.first { store.selection = key }
            store.openInspector()
        }
        .alternatingRowBackgrounds(.disabled)
        .environment(\.defaultMinListRowHeight, Tokens.Size.tableRowHeight)
        .scrollContentBackground(.hidden)
        .background(Tokens.Palette.bgWindow.color)
        .accessibilityLabel("Fleet table")
    }

    private struct StateCell: View {
        let agent: AgentModel

        var body: some View {
            let content = agent.card
            StateGlyph(state: content.state, size: Tokens.Size.glyphRow)
                .opacity(content.isStale ? Tokens.staleOpacity : 1)
                .help(content.substate.map { "\(content.stateLabel) - \($0)" } ?? content.stateLabel)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(content.substate.map { "\(content.stateLabel), \($0)" } ?? content.stateLabel)
        }
    }

    private struct TitleCell: View {
        let agent: AgentModel

        var body: some View {
            Text(agent.title)
                .font(Typeface.body)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(1)
                .opacity(agent.isStale ? Tokens.staleOpacity : 1)
        }
    }

    private struct ActivityCell: View {
        let agent: AgentModel

        var body: some View {
            let content = agent.card
            HStack(spacing: Tokens.Space.s3) {
                Text(content.substate.map { "\(content.stateLabel) - \($0)" } ?? content.stateLabel)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .fixedSize()
                Text(content.detail.text)
                    .font(content.detail.isCommand ? Typeface.monoSmall : Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .opacity(content.isStale ? Tokens.staleOpacity : 1)
            .help(content.detail.text)
        }
    }

    private struct PlaceCell: View {
        let agent: AgentModel

        var body: some View {
            let place = agent.card.placeText
            Text(place)
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .opacity(agent.isStale ? Tokens.staleOpacity : 1)
                .help(place)
        }
    }

    private struct DeviceCell: View {
        let agent: AgentModel

        var body: some View {
            Text(agent.card.device)
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .opacity(agent.isStale ? Tokens.staleOpacity : 1)
        }
    }

    private struct AgeCell: View {
        let agent: AgentModel
        let clock: FleetClock

        var body: some View {
            if agent.isStale {
                HStack(spacing: Tokens.Space.s1) {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(agent.daemon.dataAsOfMs.map { Format.clock(ms: $0, timeZone: clock.timeZone) } ?? "old")
                        .font(Typeface.subDigits)
                }
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("old data, \(StaleMark.text(asOfMs: agent.daemon.dataAsOfMs, timeZone: clock.timeZone))")
            } else {
                AgeText(sinceMs: agent.card.sinceMs, clock: clock)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private struct PlanCell: View {
        let agent: AgentModel

        var body: some View {
            let content = agent.card
            Group {
                if case .plan(let done, let total) = content.progress {
                    PlanBar(done: done, total: total)
                } else {
                    Text("")
                        .accessibilityLabel("no plan")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(content.isStale ? Tokens.staleOpacity : 1)
        }
    }

    private struct NumberCell: View {
        let text: String
        let spoken: String
        let agent: AgentModel

        var body: some View {
            Text(text)
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .opacity(agent.isStale ? Tokens.staleOpacity : 1)
                .accessibilityLabel(text.isEmpty ? "no \(spoken)" : "\(text) \(spoken)")
        }
    }
}
