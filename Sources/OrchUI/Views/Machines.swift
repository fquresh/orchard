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
    let projects: Int
    let highContext: Int
    let degradedAdapters: [String]
    let sharedTrees: Int
    let overlappingFiles: Int

    init(device: DaemonModel, agents: [AgentModel]) {
        self.device = device
        let live = device.link.isLive ? agents.filter { $0.daemon.id == device.id } : []
        working = live.filter { $0.record.state == .working }.count
        attention = live.filter { StateStyle($0.record.state).isSalient }.count
        projects = Set(live.compactMap { $0.worktree?.repoRoot ?? $0.record.cwd }.filter { !$0.isEmpty }).count
        highContext = live.count { agent in
            let pressure = agent.record.progress?.context?.pressure
            return pressure == .high || pressure == .critical
        }
        let adapters = device.link.isLive ? (device.machine?.adapters ?? []) : []
        degradedAdapters = adapters.filter { $0.health == .degraded || $0.health == .down }.map(\.name).sorted()
        providers = Dictionary(grouping: live, by: { $0.digest.harness.name }).map { name, models in
            (name: name, states: models.map { $0.record.state })
        }.sorted { $0.name < $1.name }
        let collisions = CollisionDetector.collisions(records: live.map { ($0.key.id, $0.record, $0.worktree) })
        overlappingFiles = collisions.count { $0.severity == .overlappingFiles }
        sharedTrees = collisions.count { $0.severity != .sameBranch }
    }
}

public struct MachinesView: View {
    let store: FleetStore
    private enum Tab { case machines, briefing, changes }
    @State private var tab: Tab
    @Environment(\.dismiss) private var dismiss

    public init(store: FleetStore) {
        self.store = store
        _tab = State(initialValue: store.hasUnreadBriefing ? .briefing : .machines)
    }

    public var body: some View {
        VStack(spacing: Tokens.Space.s4) {
            HStack(spacing: Tokens.Space.s3) {
                Picker("Overview", selection: $tab) {
                    Text("Machines").tag(Tab.machines)
                    Text("Briefing").tag(Tab.briefing)
                    Text("Changes").tag(Tab.changes)
                }.labelsHidden().pickerStyle(.segmented)
                Button { store.retryNow() } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.plain).help("Refresh all machines").accessibilityLabel("Refresh all machines")
            }
            ScrollView {
                VStack(spacing: Tokens.Space.s3) {
                    if tab == .briefing {
                        BriefingView(store: store)
                    } else if tab == .changes {
                        history
                    } else {
                        let groups = Dictionary(grouping: store.agents, by: { $0.daemon.id })
                        ForEach(store.fleetDevices, id: \.id) { device in
                            machine(MachineSummary(device: device, agents: groups[device.id, default: []]))
                        }
                        if store.fleetDevices.count <= 1 {
                            Text("Have a second Mac? Connect both to Tailscale and allow this Mac on the other one.")
                                .font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
                            Button("Connect a second Mac…") {
                                dismiss()
                                store.isTailscaleSetupPresented = true
                            }
                        }
                    }
                }
            }
            HStack(spacing: Tokens.Space.s3) {
                Button("All Agents") {
                    store.clearNarrowing()
                    store.scope = .all
                    dismiss()
                }
                Spacer()
                if tab != .machines && (!store.changeHistory.events.isEmpty || store.awaySinceMs != nil) {
                    Button("Mark Reviewed") { store.markChangesReviewed() }
                } else {
                    SettingsLink { Label("Settings", systemImage: "gearshape") }
                }
            }.buttonStyle(.plain).font(Typeface.callout)
        }
        .foregroundStyle(Tokens.Palette.textPrimary.color)
        .font(Typeface.body)
        .padding(Tokens.Space.s5)
        .frame(width: Tokens.Size.machines.width, height: Tokens.Size.machines.height)
        .background(Tokens.Palette.bgWindow.color)
    }

    private func machine(_ summary: MachineSummary) -> some View {
        let device = summary.device
        let live = device.link.isLive
        return Button {
            store.showMachine(device.id)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: Tokens.Space.row) {
                HStack(spacing: Tokens.Space.s3) {
                    Image(systemName: device.isRemote ? "desktopcomputer" : "laptopcomputer")
                    Text(device.name).font(Typeface.headline).lineLimit(1)
                    Spacer()
                    Text(live ? "Online" : device.link.label)
                        .foregroundStyle(live ? Tokens.Palette.statusReady.color : Tokens.Palette.textSecondary.color)
                    Image(systemName: "chevron.right").font(Typeface.sub)
                }
                if live {
                    HStack(spacing: Tokens.Space.s3) {
                        Text("\(summary.working) working")
                        Text("·")
                        Text(summary.attention == 1 ? "1 needs attention" : "\(summary.attention) need attention")
                            .foregroundStyle(summary.attention > 0 ? Tokens.Palette.statusNeeds.color : Tokens.Palette.textSecondary.color)
                        Text("·")
                        Text(summary.projects == 1 ? "1 project" : "\(summary.projects) projects")
                    }
                    if summary.highContext > 0 {
                        let count = summary.highContext
                        Label(count == 1 ? "1 agent near its context limit" : "\(count) agents near their context limits",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Tokens.Palette.statusNeeds.color)
                    }
                    if !summary.degradedAdapters.isEmpty {
                        Text("Degraded or down: \(summary.degradedAdapters.joined(separator: ", "))")
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                    }
                    Divider().overlay(Tokens.Palette.borderSubtle.color)
                    ForEach(summary.providers, id: \.name) { provider in
                        HStack(spacing: Tokens.Space.s3) {
                            Text(provider.name).lineLimit(1)
                            Spacer()
                            Text(breakdown(provider.states)).multilineTextAlignment(.trailing)
                                .foregroundStyle(Tokens.Palette.textSecondary.color)
                        }
                    }
                    if summary.overlappingFiles > 0 {
                        let count = summary.overlappingFiles
                        Label(count == 1 ? "Overlapping edits on 1 workspace" : "Overlapping edits on \(count) workspaces",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Tokens.Palette.statusFailed.color)
                    } else if summary.sharedTrees > 0 {
                        Label("Multiple agents working in the same workspace", systemImage: "arrow.triangle.branch")
                            .foregroundStyle(Tokens.Palette.statusNeeds.color)
                    }
                    if device.undecodableCount > 0 { Text("Some records couldn’t be read") }
                } else if let age = Format.age(sinceMs: device.dataAsOfMs, nowMs: store.clock.coarseMs) {
                    Text("Last update \(age) ago").foregroundStyle(Tokens.Palette.textSecondary.color)
                } else {
                    Text("Waiting for the first update")
                }
            }
            .font(Typeface.calloutDigits)
            .padding(Tokens.Space.s4).frame(maxWidth: .infinity, alignment: .leading)
            .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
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

    private func description(of change: ChangeEvent) -> String {
        let state = StateStyle(change.after).label
        switch change.kind {
        case .stateTransition: return change.before.map { StateStyle($0).label + " → " + state } ?? state
        case .sessionArrived: return "Session arrived · " + state
        case .sessionEnded: return "Session ended"
        case .checkPassed: return "Check passed"
        case .checkFailed: return "Check failed"
        case .contextPressure: return change.pressure == .critical ? "Critical context use" : "High context use"
        }
    }

    @ViewBuilder private var history: some View {
        Text("Up to 200 changes since your last review. Times are local.")
            .font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
        if store.changeHistory.events.isEmpty {
            Text("No new changes").padding(Tokens.Space.s5)
        }
        ForEach(store.changeHistory.events.reversed().sorted { $0.atMs > $1.atMs }) { change in
            let model = store.agent(change.agentKey)
            let style = StateStyle(change.after)
            Button {
                guard let model else { return }
                store.showMachine(model.daemon.id)
                store.isDormantExpanded = true
                store.selection = model.key
                store.openInspector()
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: Tokens.Space.s2) {
                    HStack(spacing: Tokens.Space.s3) {
                        Text(model?.title ?? "Session no longer listed").lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: Double(change.atMs) / 1000), style: .time)
                    }
                    HStack(spacing: Tokens.Space.s3) {
                        Text(description(of: change))
                            .foregroundStyle(ColorToken.status(style.hue).color)
                        Spacer()
                        Text(model?.daemon.name ?? "").lineLimit(1)
                    }.font(Typeface.sub)
                }.padding(Tokens.Space.s4).background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            }.buttonStyle(.plain).disabled(model == nil)
        }
    }
}
