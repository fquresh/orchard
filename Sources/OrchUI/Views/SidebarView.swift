// The sidebar: Needs Attention, All Agents, then Repos with their branches, Harnesses and Devices.
import OrchCore
import SwiftUI

/// The sidebar of the main window. A row selects the scope of the fleet content. A harness row sets the harness filter.
struct SidebarView: View {
    @Bindable var store: FleetStore
    /// The repos that the user opened or closed. A repo with no entry follows rule S2.
    @State private var openRepos: [String: Bool] = [:]
    @State private var showsAllRepos = false
    @State private var showsAllHarnesses = false

    /// The count of repos before "N More" (rule S2).
    static let repoLimit = 6
    /// The count of harnesses before "N More" (rule S4).
    static let harnessLimit = 3

    var body: some View {
        let _ = FleetTrace.body("SidebarView")
        let layout = store.layout
        List(selection: scopeSelection) {
            Section {
                SidebarRow(
                    symbol: "exclamationmark.circle", title: "Needs Attention", count: layout.counts.attention,
                    isEmphasized: layout.counts.attention > 0
                )
                .tag(FleetFilter.Scope.needsAttention)
                SidebarRow(symbol: "square.stack", title: "All Agents", count: layout.counts.total)
                    .tag(FleetFilter.Scope.all)
            }
            if !layout.repos.isEmpty {
                Section("Repos") {
                    let repos = SidebarView.rankedRepos(layout.repos)
                    let shown = showsAllRepos ? repos : Array(repos.prefix(SidebarView.repoLimit))
                    ForEach(shown) { group in
                        repoRow(group, branches: branches(of: group, in: layout))
                    }
                    if repos.count > SidebarView.repoLimit {
                        MoreRow(count: repos.count - SidebarView.repoLimit, isExpanded: $showsAllRepos)
                    }
                }
            }
            // Rule S4: hidden with one harness.
            if layout.harnessGroups.count > 1 {
                Section("Harnesses") {
                    let groups = layout.harnessGroups
                    let shown = showsAllHarnesses ? groups : Array(groups.prefix(SidebarView.harnessLimit))
                    ForEach(shown) { group in
                        HarnessRow(group: group, isSelected: store.harnessFilter == group.harness) {
                            store.updateFilter { $0.harness = $0.harness == group.harness ? nil : group.harness }
                        }
                    }
                    if groups.count > SidebarView.harnessLimit {
                        MoreRow(count: groups.count - SidebarView.harnessLimit, isExpanded: $showsAllHarnesses)
                    }
                }
            }
            // Rule S5: hidden with one device.
            let devices = store.devices
            if devices.count > 1 {
                Section("Devices") {
                    ForEach(devices) { device in
                        let group = layout.devices.first { $0.scope == .device(device.id) }
                        SidebarRow(
                            symbol: device.isRemote ? "desktopcomputer" : "laptopcomputer", title: device.name,
                            count: group?.count ?? 0, rollup: group?.rollup, isOffline: !device.link.isLive,
                            status: device.link.isLive ? nil : device.link.label,
                            tip: "\(device.name) (\(device.endpoint)): \(device.link.label). \(device.linkDetail)"
                        )
                        .tag(FleetFilter.Scope.device(device.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Sidebar")
    }

    @ViewBuilder private func repoRow(_ group: FleetGroup, branches: [FleetGroup]) -> some View {
        let row = SidebarRow(
            symbol: "folder", title: group.label, count: group.count, rollup: group.rollup,
            isSecondary: group.scope == .repo(""))
        if branches.isEmpty {
            row.tag(group.scope)
        } else {
            DisclosureGroup(isExpanded: repoBinding(group)) {
                ForEach(branches) { branch in
                    // The branch cuts at its end, and the tooltip holds the full name.
                    SidebarRow(
                        symbol: "arrow.triangle.branch", title: branch.label, count: branch.count, rollup: branch.rollup,
                        tip: FleetWindowView.title(for: branch.scope)
                    )
                    .tag(branch.scope)
                }
            } label: {
                row
            }
            .tag(group.scope)
        }
    }

    /// The branches of a repo, from the branch groups of the layout.
    private func branches(of repo: FleetGroup, in layout: FleetLayout) -> [FleetGroup] {
        guard case .repo(let name) = repo.scope, !name.isEmpty else { return [] }
        return layout.branches.filter {
            if case .branch(let owner, _) = $0.scope { return owner == name }
            return false
        }
    }

    /// Rule S2: a repo with an attention item opens by default. A choice of the user wins.
    private func repoBinding(_ group: FleetGroup) -> Binding<Bool> {
        Binding(
            get: { openRepos[group.label] ?? (group.rollup.rank <= SidebarView.attentionRank) },
            set: { openRepos[group.label] = $0 })
    }

    /// The highest rank of an attention state: Needs you, Failed and Suspect have ranks 1 to 3.
    static let attentionRank = 3

    /// Rule S2: the repos by the rank of their roll-up state, then by count. "No Repo" is last (rule S3).
    nonisolated static func rankedRepos(_ repos: [FleetGroup]) -> [FleetGroup] {
        repos.sorted { a, b in
            let aNone = a.scope == .repo("")
            let bNone = b.scope == .repo("")
            if aNone != bNone { return bNone }
            if a.rollup.rank != b.rollup.rank { return a.rollup.rank < b.rollup.rank }
            if a.count != b.count { return a.count > b.count }
            return a.label < b.label
        }
    }

    /// The list needs an optional selection. The scope of the store is never absent.
    private var scopeSelection: Binding<FleetFilter.Scope?> {
        Binding(
            get: { store.scope },
            set: { if let scope = $0 { store.scope = scope } })
    }
}

/// One row of the sidebar: a symbol, a title, the roll-up state of the group and the count.
struct SidebarRow: View {
    let symbol: String
    let title: String
    let count: Int
    /// The state with the highest rank in the group. The row shows its glyph only for ranks 1 to 3 (rule S6).
    var rollup: AgentState?
    var isEmphasized = false
    var isOffline = false
    /// "No Repo" uses `text.secondary` (rule S3).
    var isSecondary = false
    /// The word of a link state that is not live, for example "No daemon". It shows before the count.
    var status: String?
    /// The full name of the group, when the title is a short form or the row can cut it.
    var tip: String?

    var body: some View {
        let _ = FleetTrace.body("SidebarRow")
        HStack(spacing: Tokens.Space.s3) {
            // The colors are explicit: the system dims the text of a sidebar in a window that is not the key window.
            Label {
                Text(title)
                    .foregroundStyle(isSecondary ? Tokens.Palette.textSecondary.color : Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } icon: {
                Image(systemName: symbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            // The name keeps its room before a state word does.
            .layoutPriority(1)
            Spacer(minLength: Tokens.Space.s2)
            if isOffline, status == nil {
                Image(systemName: "wifi.slash")
                    .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .accessibilityHidden(true)
            }
            if let status {
                Text(status)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            // The glyph and the count never shrink: a long name is cut at its end instead.
            if let rollup, StateStyle(rollup).isSalient {
                StateGlyph(state: rollup, size: Tokens.Size.glyphRow)
                    .fixedSize()
            }
            Text("\(count)")
                .font(isEmphasized ? Typeface.subStrong.monospacedDigit() : Typeface.subDigits)
                .foregroundStyle(isEmphasized ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .help(tip ?? title)
    }

    private var spoken: String {
        var text = "\(status == nil ? (tip ?? title) : title), \(count) \(count == 1 ? "agent" : "agents")"
        if let rollup, StateStyle(rollup).isSalient { text += ", highest state: \(StateStyle(rollup).label)" }
        if let status { text += ", link: \(status)" } else if isOffline { text += ", not live" }
        return text
    }
}

/// A harness row: the chip, the name and the count. A click sets or clears the harness filter.
private struct HarnessRow: View {
    let group: HarnessGroup
    let isSelected: Bool
    let toggle: () -> Void

    var body: some View {
        let style = HarnessStyle(harness: group.harness)
        Button(action: toggle) {
            HStack(spacing: Tokens.Space.s3) {
                HarnessChip(harness: style)
                    .frame(minWidth: HarnessRow.chipWidth, alignment: .leading)
                Text(style.name)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: Tokens.Space.s2)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
                if StateStyle(group.rollup).isSalient {
                    StateGlyph(state: group.rollup, size: Tokens.Size.glyphRow)
                }
                Text("\(group.count)")
                    .font(Typeface.subDigits)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(style.name), \(group.count) \(group.count == 1 ? "agent" : "agents")")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(isSelected ? "Shows each harness" : "Shows only this harness")
        .help(isSelected ? "Show each harness" : "Show only \(style.name)")
    }

    /// The width of the chip column. Reason: the names start on one axis for chips of 2 and 3 letters.
    static let chipWidth: CGFloat = 30
}

/// "N More" at the end of a group, and "Show Less" when it is open.
private struct MoreRow: View {
    let count: Int
    @Binding var isExpanded: Bool

    var body: some View {
        Button(isExpanded ? "Show Less" : "\(count) More") { isExpanded.toggle() }
            .buttonStyle(.plain)
            .font(Typeface.sub)
            .foregroundStyle(Tokens.Palette.textSecondary.color)
    }
}

/// The control that switches between the card mode and the table mode. It sits in the toolbar (rule S7).
struct ViewModePicker: View {
    @Bindable var store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("ViewModePicker")
        Picker("View mode", selection: $store.viewMode) {
            ForEach(FleetViewMode.allCases, id: \.self) { mode in
                Label(mode.label, systemImage: mode.symbol)
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("View mode")
        .help("Cards: Command-1. Table: Command-2.")
    }
}
