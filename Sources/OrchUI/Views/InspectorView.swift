// The inspector of one agent: the header, the request box of an attention agent, and the tabs.
import OrchCore
import SwiftUI

/// The tabs of the inspector.
public nonisolated enum InspectorTab: String, Sendable, CaseIterable {
    /// Goal, now, plan, milestones, files, counts and request. The default tab.
    case progress
    /// The transcript events of the agent.
    case timeline
    /// The terminal of the agent.
    case terminal
    /// The diff of the worktree.
    case diff

    /// The title of the tab.
    public var title: String {
        switch self {
        case .progress: return "Progress"
        case .timeline: return "Timeline"
        case .terminal: return "Terminal"
        case .diff: return "Diff"
        }
    }
}

/// One label and one value of the inspector.
public struct InspectorField: Equatable, Identifiable, Sendable {
    /// The label, for example "Model".
    public var label: String
    /// The value as text.
    public var value: String
    /// `true` for a value that is a path, a hash or an `id`. The view shows it in a monospaced face.
    public var isCode = false

    /// Creates a field. The value goes through `Format.display`, because most values come from a daemon.
    public init(label: String, value: String, isCode: Bool = false) {
        self.label = label
        self.value = Format.display(value)
        self.isCode = isCode
    }

    public var id: String { label }
}

/// The texts of the inspector, as pure functions of the agent.
public enum InspectorContent {
    /// Each field of the agent that has a value, in display order.
    public static func fields(_ agent: AgentModel, nowMs: Int64, home: String) -> [InspectorField] {
        let record = agent.record
        var fields: [InspectorField] = [
            InspectorField(label: "Device", value: agent.daemon.name),
            InspectorField(label: "Harness", value: [record.harness, record.harnessVersion ?? ""].filter { !$0.isEmpty }.joined(separator: " ")),
        ]
        if let entrypoint = record.entrypoint {
            fields.append(InspectorField(label: "Entrypoint", value: entrypoint.isRecognized ? entrypoint.wireValue : "Unknown"))
        }
        if let model = record.model {
            fields.append(InspectorField(label: "Model", value: record.effort.map { "\(model), effort \($0)" } ?? model))
        }
        if let cwd = record.cwd {
            fields.append(InspectorField(label: "Directory", value: Format.tildePath(cwd, home: home), isCode: true))
        }
        if let tokens = record.tokens {
            fields.append(
                InspectorField(
                    label: "Tokens",
                    value:
                        "\(Format.tokens(tokens.input)) in, \(Format.tokens(tokens.output)) out, \(Format.tokens(tokens.cache)) cache"))
            fields.append(InspectorField(label: "Context", value: "\(Format.tokens(tokens.context)) tokens"))
        }
        if let cost = record.costUSD {
            fields.append(InspectorField(label: "Cost", value: Format.cost(cost)))
        }
        if let turn = record.turnStartedMs {
            fields.append(InspectorField(label: "Turn", value: "started \(Format.age(milliseconds: nowMs - turn)) ago"))
        }
        if let last = record.lastEventMs {
            fields.append(InspectorField(label: "Last event", value: "\(Format.age(milliseconds: nowMs - last)) ago"))
        }
        if let pid = record.pid {
            fields.append(InspectorField(label: "Process", value: "pid \(pid)", isCode: true))
        }
        if let locator = record.locator {
            let parts = [locator.session, locator.workspace, locator.tab, locator.pane].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                fields.append(InspectorField(label: "Pane", value: parts.joined(separator: " / "), isCode: true))
            }
        }
        if !record.capabilities.isEmpty {
            let names = record.capabilities.filter(\.isRecognized).map(\.wireValue)
            let unknown = record.capabilities.count - names.count
            let text = names.joined(separator: ", ") + (unknown > 0 ? (names.isEmpty ? "" : ", ") + "\(unknown) unknown" : "")
            fields.append(InspectorField(label: "Can", value: text))
        }
        var flags: [String] = []
        if record.flags.muted { flags.append("muted") }
        if let until = record.flags.snoozedUntilMs, until > nowMs {
            flags.append("snoozed for \(Format.age(milliseconds: until - nowMs))")
        }
        if !record.flags.seen, record.state == .ready { flags.append("not seen") }
        if !flags.isEmpty {
            fields.append(InspectorField(label: "Flags", value: flags.joined(separator: ", ")))
        }
        fields.append(InspectorField(label: "Agent id", value: agent.key.id, isCode: true))
        return fields.filter { !$0.value.isEmpty }
    }

    /// The fields of the git part, or an empty list for an agent with no worktree.
    public static func gitFields(_ agent: AgentModel, home: String) -> [InspectorField] {
        guard let worktree = agent.worktree else { return [] }
        var fields = [
            InspectorField(label: "Repo", value: Format.tildePath(worktree.repoRoot, home: home), isCode: true),
            InspectorField(label: "Branch", value: worktree.branch ?? Format.detached, isCode: true),
        ]
        if let upstream = worktree.upstream {
            fields.append(
                InspectorField(
                    label: "Upstream", value: "\(upstream): \(max(0, worktree.ahead)) ahead, \(max(0, worktree.behind)) behind"))
        } else {
            fields.append(InspectorField(label: "Upstream", value: "none"))
        }
        fields.append(
            InspectorField(
                label: "Changed files",
                value:
                    "\(max(0, worktree.staged)) staged, \(max(0, worktree.unstaged)) not staged, \(max(0, worktree.untracked)) not tracked"
            ))
        if let commit = worktree.lastCommit {
            fields.append(
                InspectorField(label: "Last commit", value: "\(commit.hash.prefix(12)) \(Format.activity(commit.subject, limit: 72))"))
        }
        return fields
    }

    /// The confidence line: "High confidence: hook PermissionRequest, no answer yet".
    public static func confidenceLine(_ record: AgentRecord) -> String {
        let label = "\(ConfidenceStyle.label(record.confidence).capitalized) confidence"
        let evidence = Format.activity(record.evidence)
        return evidence.isEmpty ? "\(label). The daemon gave no evidence." : "\(label): \(evidence)"
    }

    /// One line for each open attention item: "Permission request, open for 4m".
    public static func attentionLines(_ agent: AgentModel, nowMs: Int64) -> [String] {
        agent.attention.map { item in
            let reason: String
            switch item.record.reason {
            case .permission: reason = "Permission request"
            case .question: reason = "Question"
            case .plan: reason = "Plan to approve"
            case .password: reason = "Password prompt"
            case .stdin: reason = "Input prompt"
            case .failure: reason = "Failure"
            case .suspect: reason = "Suspect"
            case .unrecognized: reason = "Unknown request"
            }
            guard let since = item.record.sinceMs else { return reason }
            return "\(reason), open for \(Format.age(milliseconds: nowMs - since))"
        }
    }
}

/// The inspector column.
///
/// The body reads the selection and the tab only. A change of the selected agent then updates its child views,
/// not the tab picker: an update of the segmented control costs about 2 ms of AppKit work.
struct InspectorView: View {
    let store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("InspectorView")
        Group {
            if !store.isInspectorPresented {
                // A closed inspector keeps its view alive. With no content, a change of the agent costs nothing.
                Color.clear
            } else if let agent = store.selectedAgent {
                VStack(spacing: 0) {
                    InspectorHeader(agent: agent, clock: store.clock, showsDevice: store.deviceGroupCount > 1)
                    InspectorAttention(agent: agent, store: store)
                    Hairline()
                    InspectorTabPicker(store: store)
                    Hairline()
                    switch store.inspectorTab {
                    case .progress:
                        ProgressTab(agent: agent, clock: store.clock) { store.inspectorTab = .diff }
                    case .timeline:
                        if store.timelineSource != nil {
                            TimelinePane(agent: agent, store: store)
                        } else {
                            UnavailableTabView(
                                symbol: "list.bullet.rectangle", title: "Timeline",
                                text: "This session has no timeline source.")
                        }
                    case .terminal:
                        if let actions = store.actions {
                            InspectorTerminal(agent: agent, actions: actions)
                        } else {
                            UnavailableTabView(
                                symbol: "terminal", title: "Terminal", text: "This window has no link to a daemon.")
                        }
                    case .diff:
                        if let actions = store.actions {
                            InspectorDiff(agent: agent, actions: actions)
                        } else {
                            UnavailableTabView(
                                symbol: "plus.forwardslash.minus", title: "Diff", text: "This window has no link to a daemon.")
                        }
                    }
                }
            } else {
                VStack(spacing: Tokens.Space.s3) {
                    Image(systemName: "sidebar.trailing")
                        .font(.system(size: EmptyStateView.symbolSize, weight: .light))
                        .foregroundStyle(Tokens.Palette.textTertiary.color)
                        .accessibilityHidden(true)
                    Text("No agent selected")
                        .font(Typeface.title)
                        .foregroundStyle(Tokens.Palette.textPrimary.color)
                    Text("Select an agent in the fleet to see its fields and its timeline.")
                        .font(Typeface.body)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .multilineTextAlignment(.center)
                }
                .padding(Tokens.Space.s6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Tokens.Palette.bgWindow.color)
    }

}

/// The attention box of a salient agent, under the header. Only this view reads the card here.
private struct InspectorAttention: View {
    let agent: AgentModel
    let store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("InspectorAttention")
        if agent.card.isSalient {
            let target = agent.decisionID
            AttentionBox(content: agent.card, actions: store.actions, canDecide: target != nil) { action in
                InspectorAttention.run(action, agent: agent.key, store: store, target: target)
            }
            .padding(.horizontal, Tokens.Space.s5)
            .padding(.bottom, Tokens.Space.s4)
        }
    }

    /// Runs one button of the attention box. Reply and Retry open the prompt input of the terminal tab.
    static func run(_ action: AgentCardContent.Action, agent key: AgentKey, store: FleetStore, target: String?) {
        guard let actions = store.actions else { return }
        let decision: FleetActions.Decision
        switch action {
        case .approve: decision = .approve
        case .deny: decision = .deny
        case .interrupt: decision = .interrupt
        case .notStuck: decision = .notStuck
        case .reply, .retry:
            store.inspectorTab = .terminal
            return
        case .open:
            store.openInspector()
            return
        }
        Task { await actions.decide(decision, for: key, item: target) }
    }
}

/// The terminal tab: the live pane of the agent and the prompt input under it.
///
/// It builds nothing until the tab shows. The models come from `FleetActions`, one of each for each agent,
/// so the screen and the draft stay when the user moves to another tab.
private struct InspectorTerminal: View {
    let agent: AgentModel
    let actions: FleetActions

    var body: some View {
        let _ = FleetTrace.body("InspectorTerminal")
        VStack(spacing: 0) {
            TerminalPane(model: actions.terminal(for: agent))
            Hairline()
            InspectorPrompt(agent: agent, model: actions.prompt(for: agent))
        }
        // A new agent gets a new pane: its stream closes and the stream of the next agent opens.
        .id(agent.key)
    }
}

/// The prompt input of the terminal tab. Only this view reads the record, so an agent update runs this small body,
/// and `PromptInput` runs its body only when its availability changes.
private struct InspectorPrompt: View {
    let agent: AgentModel
    let model: PromptInputModel

    var body: some View {
        let _ = FleetTrace.body("InspectorPrompt")
        let record = agent.record
        let live = agent.daemon.link.isLive
        PromptInput(
            model: model,
            availability: .evaluate(capabilities: record.capabilities, state: record.state, linkLive: live),
            canInterrupt: PromptAvailability.canInterrupt(capabilities: record.capabilities, state: record.state, linkLive: live))
    }
}

/// The diff tab. It loads the diff each time it opens and each time the selection moves.
private struct InspectorDiff: View {
    let agent: AgentModel
    let actions: FleetActions

    var body: some View {
        let _ = FleetTrace.body("InspectorDiff")
        let model = actions.diff(for: agent)
        DiffView(model: model)
            .task(id: agent.key) { await model.load(agentID: agent.key.id) }
    }
}

/// The tab control of the inspector. It updates only when the tab changes.
/// It makes its binding in its own body: a binding from the parent is a new value each time, and the picker then
/// runs with each body of the inspector.
private struct InspectorTabPicker: View {
    let store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("InspectorTabPicker")
        @Bindable var store = store
        Picker("Inspector tab", selection: $store.inspectorTab) {
            ForEach(InspectorTab.allCases, id: \.self) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Tokens.Space.s4)
        .padding(.vertical, Tokens.Space.s3)
        .accessibilityLabel("Inspector tab")
    }
}

/// The header of the inspector: the state line with the harness, the title, and the place line.
struct InspectorHeader: View {
    let agent: AgentModel
    let clock: FleetClock
    /// `true` when the fleet has 2 or more devices (rule C5).
    var showsDevice = true

    /// The width of the label column of a field list. Reason: fits "Changed files" at 11 pt.
    static let labelWidth: CGFloat = 84

    var body: some View {
        let _ = FleetTrace.body("InspectorHeader")
        let content = agent.card
        VStack(alignment: .leading, spacing: Tokens.Space.s3) {
            HStack(spacing: Tokens.Space.s2) {
                StateGlyph(state: content.state)
                Text(content.stateLabel)
                    .font(Typeface.subStrong)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .fixedSize()
                if let substate = content.substate {
                    Text(substate)
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
                Text("·")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textTertiary.color)
                if content.isStale {
                    StaleMark(asOfMs: content.asOfMs, clock: clock)
                } else {
                    AgeText(sinceMs: content.sinceMs, clock: clock)
                }
                Spacer(minLength: Tokens.Space.s3)
                HarnessChip(harness: content.harness)
                Text(content.harness.name)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .fixedSize()
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .modifier(HeaderSpeech(content: content, clock: clock))
            Text(content.title)
                .font(Typeface.title)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            Text(placeLine(content))
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(placeLine(content))
        }
        .padding(Tokens.Space.s5)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "repo › branch · device · confidence".
    private func placeLine(_ content: AgentCardContent) -> String {
        var parts = [content.placeText]
        if showsDevice { parts.append(content.device) }
        parts.append("\(ConfidenceStyle.label(content.confidence)) confidence")
        return parts.joined(separator: " · ")
    }
}

/// The VoiceOver label of the state line. Only this modifier reads the clock.
private struct HeaderSpeech: ViewModifier {
    let content: AgentCardContent
    let clock: FleetClock

    func body(content view: Content) -> some View {
        let card = self.content
        var parts = [card.stateLabel]
        if let substate = card.substate { parts.append(substate) }
        if card.isStale {
            parts.append("old data, \(StaleMark.text(asOfMs: card.asOfMs, timeZone: clock.timeZone))")
        } else if let since = card.sinceMs {
            parts.append(Format.spokenAge(milliseconds: clock.ageNowMs(since: since) - since))
        }
        parts.append(card.harness.name)
        return view.accessibilityLabel(parts.joined(separator: ", "))
    }
}

/// The request of an attention agent and its buttons, above the tabs, in a box with the tint of its state.
struct AttentionBox: View {
    let content: AgentCardContent
    /// The command path, or `nil`: then each button stays off.
    let actions: FleetActions?
    let canDecide: Bool
    let run: (AgentCardContent.Action) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let color = StateStyle(content.state).color.color
        VStack(alignment: .leading, spacing: Tokens.Space.s3) {
            Text(content.detail.text.isEmpty ? content.stateLabel : content.detail.text)
                .font(content.detail.isCommand ? Typeface.mono : Typeface.body)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: Tokens.Space.s3) {
                let busy = actions?.pending.contains(content.key) ?? true
                ForEach(content.actions.filter { $0 != .open && (canDecide || ($0 != .approve && $0 != .deny)) }, id: \.self) { action in
                    let button = Button(action.title) { run(action) }
                        .controlSize(.small)
                        .disabled(busy)
                        .help(busy ? "The command waits for its result" : action.title)
                    if action.isProminent {
                        button.buttonStyle(.borderedProminent)
                    } else {
                        button.buttonStyle(.bordered)
                    }
                }
                Spacer(minLength: 0)
            }
            if let failure = actions?.failures[content.key] {
                Text(failure)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.statusFailed.color)
                    .accessibilityLabel("Command failed: \(failure)")
            }
        }
        .padding(Tokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Tokens.Palette.bgRaised.color
                color.opacity(tint)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.input))
        .overlay(alignment: .leading) {
            Rectangle().fill(color).frame(width: Tokens.Size.attentionBarWidth)
                .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.bar))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.input).strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Request")
    }

    private var tint: Double {
        let base = colorScheme == .dark ? Tokens.Tint.dark : Tokens.Tint.light
        return contrast == .increased ? base * Tokens.Tint.highContrastFactor : base
    }
}

/// A titled list of fields.
struct FieldList: View {
    let title: String
    let fields: [InspectorField]

    var body: some View {
        let _ = FleetTrace.body("FieldList")
        VStack(alignment: .leading, spacing: Tokens.Space.s2) {
            Text(title)
                .font(Typeface.subStrong)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .accessibilityAddTraits(.isHeader)
            ForEach(fields) { field in
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.s3) {
                    Text(field.label)
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .frame(width: InspectorHeader.labelWidth, alignment: .leading)
                    Text(field.value)
                        .font(field.isCode ? Typeface.monoSmall : Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textPrimary.color)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(field.label): \(field.value)")
            }
        }
    }
}

struct UnavailableTabView: View {
    let symbol: String
    let title: String
    let text: String
    var heading = "Unavailable"

    var body: some View {
        VStack(spacing: Tokens.Space.s3) {
            Image(systemName: symbol)
                .font(.system(size: EmptyStateView.symbolSize, weight: .light))
                .foregroundStyle(Tokens.Palette.textTertiary.color)
                .accessibilityHidden(true)
            Text(heading)
                .font(Typeface.title)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Text(text)
                .font(Typeface.body)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .multilineTextAlignment(.center)
        }
        .padding(Tokens.Space.s6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Tokens.Palette.bgWindow.color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(heading). \(text)")
    }
}
