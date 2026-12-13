import OrchCore
import SwiftUI

/// Retain only local references and state changes. Names are resolved at display time.
struct RecentChange: Identifiable {
    let id = UUID()
    let key: AgentKey
    let before: AgentState
    let after: AgentState
    let time: Int64
}

extension FleetStore {
    func showMachine(_ id: DaemonID) {
        clearNarrowing()
        scope = .device(id)
    }

    func noteTransition(_ model: AgentModel, to next: AgentState) {
        let previous = model.record.state
        guard previous != next, model.daemon.link.isLive else { return }
        if recentChanges.count >= 100 { recentChanges.removeFirst() }
        recentChanges.append(RecentChange(key: model.key, before: previous, after: next, time: clock.nowMs))
    }
}

struct MachineSummary {
    let device: DaemonModel
    let providers: [(name: String, states: [AgentState])]
    let working: Int
    let attention: Int
    let sharedTrees: Int

    init(device: DaemonModel, agents: [AgentModel]) {
        self.device = device
        let live = device.link.isLive ? agents.filter { $0.daemon.id == device.id } : []
        working = live.filter { $0.record.state == .working }.count
        attention = live.filter { StateStyle($0.record.state).isSalient }.count
        providers = Dictionary(grouping: live, by: { $0.digest.harness.name }).map { name, models in
            (name: name, states: models.map { $0.record.state })
        }.sorted { $0.name < $1.name }
        let active = live.filter { $0.record.state == .working }.compactMap { agent in
            agent.worktree == nil ? nil : agent.record.worktree
        }.filter { !$0.isEmpty }
        sharedTrees = Dictionary(grouping: active, by: { $0 }).values.filter { $0.count > 1 }.count
    }
}

public struct MachinesView: View {
    let store: FleetStore
    @State private var changes = false
    @Environment(\.dismiss) private var dismiss

    public init(store: FleetStore) { self.store = store }

    public var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Overview", selection: $changes) {
                    Text("Machines").tag(false)
                    Text("Changes").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                Button { store.retryNow() } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.plain).help("Refresh all machines").accessibilityLabel("Refresh all machines")
            }
            ScrollView {
                VStack(spacing: 10) {
                    if changes {
                        history
                    } else {
                        let groups = Dictionary(grouping: store.agents, by: { $0.daemon.id })
                        ForEach(store.fleetDevices, id: \.id) { device in
                            machine(MachineSummary(device: device, agents: groups[device.id, default: []]))
                        }
                        if store.fleetDevices.count <= 1 {
                            Text("Have a second Mac? Connect both to Tailscale and allow this Mac on the other one.")
                                .font(.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
                            Link("Set up a second Mac ↗", destination: URL(string: "https://github.com/fquresh/orchard/blob/main/docs/setup.md#connect-a-second-mac-with-tailscale")!)
                        }
                    }
                }
            }
            HStack {
                Button("All Agents") {
                    store.clearNarrowing()
                    store.scope = .all
                    dismiss()
                }
                Spacer()
                if changes && !store.recentChanges.isEmpty {
                    Button("Mark Reviewed") { store.recentChanges.removeAll() }
                } else {
                    SettingsLink { Label("Settings", systemImage: "gearshape") }
                }
            }.buttonStyle(.plain).font(.callout)
        }
        .foregroundStyle(Tokens.Palette.textPrimary.color)
        .padding(16).frame(width: 384, height: 418)
        .background(Tokens.Palette.bgWindow.color)
    }

    private func machine(_ summary: MachineSummary) -> some View {
        let device = summary.device
        let live = device.link.isLive
        return Button {
            store.showMachine(device.id)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: device.isRemote ? "desktopcomputer" : "laptopcomputer")
                    Text(device.name).font(.headline).lineLimit(1)
                    Spacer()
                    Text(live ? "Online" : device.link.label)
                        .foregroundStyle(live ? Tokens.Palette.statusReady.color : Tokens.Palette.textSecondary.color)
                    Image(systemName: "chevron.right").font(.caption)
                }
                if live {
                    HStack {
                        Text("\(summary.working) working")
                        Text("·")
                        Text(summary.attention == 1 ? "1 needs attention" : "\(summary.attention) need attention")
                            .foregroundStyle(summary.attention > 0 ? Tokens.Palette.statusNeeds.color : Tokens.Palette.textSecondary.color)
                    }
                    Divider()
                    ForEach(summary.providers, id: \.name) { provider in
                        HStack {
                            Text(provider.name).lineLimit(1)
                            Spacer()
                            Text(breakdown(provider.states)).multilineTextAlignment(.trailing)
                                .foregroundStyle(Tokens.Palette.textSecondary.color)
                        }
                    }
                    if summary.sharedTrees > 0 {
                        Label("Multiple agents working in the same worktree", systemImage: "arrow.triangle.branch")
                            .foregroundStyle(Tokens.Palette.statusNeeds.color)
                    }
                    if device.undecodableCount > 0 { Text("Some records couldn’t be read") }
                } else if let age = Format.age(sinceMs: device.dataAsOfMs, nowMs: store.clock.coarseMs) {
                    Text("Last update \(age) ago").foregroundStyle(Tokens.Palette.textSecondary.color)
                } else {
                    Text("Waiting for the first update")
                }
            }
            .font(.callout).monospacedDigit()
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("Show agents on \(device.name)")
    }

    private func breakdown(_ states: [AgentState]) -> String {
        let counts = Dictionary(grouping: states, by: { StateStyle($0).label })
        return counts.keys.sorted().map { label in
            let name = label == "Needs you" ? "waiting" : label.lowercased()
            return "\(counts[label]?.count ?? 0) \(name)"
        }.joined(separator: " · ")
    }

    @ViewBuilder private var history: some View {
        Text("Up to 100 observed changes since launch or your last review. Times are local.")
            .font(.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
        if store.recentChanges.isEmpty {
            Text("No new state changes").padding()
        }
        ForEach(store.recentChanges.reversed()) { change in
            let model = store.agent(change.key)
            let style = StateStyle(change.after)
            Button {
                guard let model else { return }
                store.showMachine(model.daemon.id)
                store.isDormantExpanded = true
                store.selection = model.key
                store.openInspector()
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(model?.title ?? "Session no longer listed").lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(change.time) / 1000), style: .time)
                    }
                    HStack {
                        Text(StateStyle(change.before).label + " → " + style.label)
                            .foregroundStyle(ColorToken.status(style.hue).color)
                        Spacer()
                        Text(model?.daemon.name ?? "").lineLimit(1)
                    }.font(.caption)
                }.padding(10).background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).disabled(model == nil)
        }
    }
}
