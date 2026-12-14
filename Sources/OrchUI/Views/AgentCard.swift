// The card of one agent: 5 rows in a box of a fixed height.
// A card reads its agent only through `AgentModel.card`, a value that changes only when a shown value changes.
// `AgentCardView` is Equatable, so SwiftUI skips its body when the value, the selection and the device rule are equal.
import OrchCore
import SwiftUI

/// What one card or one table row shows. Each text is clean. The store builds it; a view only reads it.
public nonisolated struct AgentCardContent: Equatable, Sendable {
    /// Row 3 of a card: the request, the step or one line of text.
    public enum Detail: Equatable, Sendable {
        /// The request of an attention card. `isCommand` sets SF Mono.
        case request(String, isCommand: Bool)
        /// The step that runs now, and its start.
        case step(String, sinceMs: Int64?)
        /// One line. `isPrimary` sets `text.primary`, else `text.secondary`.
        case text(String, isPrimary: Bool)
        /// No text: "No activity" in `text.tertiary`.
        case none

        /// The text of the row, for the tooltip and VoiceOver.
        public var text: String {
            switch self {
            case .request(let text, _), .step(let text, _), .text(let text, _): return text
            case .none: return ""
            }
        }

        /// The start of the step, or `nil`.
        public var sinceMs: Int64? {
            if case .step(_, let since) = self { return since }
            return nil
        }

        /// `true` for the request of a shell command, shown in SF Mono.
        public var isCommand: Bool {
            if case .request(_, true) = self { return true }
            return false
        }
    }

    /// Row 4 of a calm card.
    public enum Progress: Equatable, Sendable {
        /// The plan bar and "4/7".
        case plan(done: Int, total: Int)
        /// One line in `text.secondary`: the counts or the update.
        case text(String)
        /// "No plan" in `text.secondary`.
        case none
    }

    /// A button of an attention card.
    public enum Action: String, Equatable, Sendable, CaseIterable {
        case approve, deny, reply, retry, interrupt, notStuck, open

        /// The title of the button.
        public var title: String {
            switch self {
            case .approve: return "Approve"
            case .deny: return "Deny"
            case .reply: return "Reply"
            case .retry: return "Open prompt"
            case .interrupt: return "Interrupt"
            case .notStuck: return "Not Stuck"
            case .open: return "Open"
            }
        }

        /// The single key of the action on a focused attention card, or `nil`.
        public var key: String? {
            switch self {
            case .approve: return "A"
            case .deny: return "D"
            case .reply: return "R"
            default: return nil
            }
        }

        /// `true` for the first action of a card: `.borderedProminent`.
        public var isProminent: Bool { self == .approve || self == .reply || self == .retry }
    }

    /// The key of the agent.
    public let key: AgentKey
    public let collision: AgentCollisionInfo?
    /// The state.
    public let state: AgentState
    /// The word of the state, with "?" for low confidence (rule C6).
    public let stateLabel: String
    /// The label of the substate, or `nil`.
    public let substate: String?
    /// The title (rule T2).
    public let title: String
    /// The harness.
    public let harness: HarnessStyle
    /// `true` for a Ready agent that the user did not see (rule C7).
    public let isUnread: Bool
    /// `true` for Idle and Ended: the title uses 13 regular (rule C8).
    public let isCalmTitle: Bool
    /// Row 3.
    public let detail: Detail
    /// Row 4 of a calm card.
    public let progress: Progress
    /// The last check, or `nil` when none exists or it is older than the current step (rule C2).
    public let check: CheckDigest?
    /// The activity line (rule T1). Empty when the agent gave none. The table and the filter read it.
    public let activity: String
    /// `true` when the agent has a repo: the place row shows `arrow.triangle.branch`, else `folder` (rule C5).
    public let hasRepo: Bool
    /// The place: "shop-api › lane/auth", "~/notes", or "No repo".
    public let placeText: String
    /// The name of the device.
    public let device: String
    /// The context share: "41%", or `nil`.
    public let context: String?
    /// Only show capacity when the provider supplies a limit.
    let contextUsage: ContextDigest?
    /// The start time of the state.
    public let sinceMs: Int64?
    /// `true` when ranks 1 to 3 give the card its bar and its tint.
    public let isSalient: Bool
    /// `true` when the link of the device is not live.
    public let isStale: Bool
    /// The time of the last live data. Only a stale card has it.
    public let asOfMs: Int64?
    /// `true` when the user muted the agent.
    public let isMuted: Bool
    /// The confidence of the state.
    public let confidence: Confidence
    /// The buttons of an attention card. Empty for a calm card.
    public let actions: [Action]

    /// The place text with no repo and no folder.
    public static let noPlace = "No repo"

    /// Reads the card of an agent. It reads `agent.card` only, so it observes nothing else.
    @MainActor public init(_ agent: AgentModel) {
        self = agent.card
    }

    /// Builds the card from clean parts. Pure assembly: no text is cleaned here.
    init(
        key: AgentKey, record: AgentRecord, digest: AgentDigest, place: WorktreeDigest?, attention: [AttentionItem],
        device: String, isStale: Bool, asOfMs: Int64?, collision: AgentCollisionInfo? = nil
    ) {
        let style = StateStyle(record.state)
        self.key = key
        self.collision = collision
        state = record.state
        stateLabel = digest.stateLabel
        substate = digest.substate
        title = digest.title
        harness = digest.harness
        isUnread = record.state == .ready && !record.flags.seen
        isCalmTitle = record.state == .idle || record.state == .ended
        activity = digest.activity ?? ""
        isSalient = style.isSalient
        self.isStale = isStale
        self.asOfMs = isStale ? asOfMs : nil
        self.device = device
        isMuted = record.flags.muted
        confidence = record.confidence
        sinceMs = record.sinceMs
        contextUsage = digest.context
        context = digest.context.map { "ctx \($0.short)" }
        if let repo = place?.repo {
            hasRepo = true
            placeText = "\(repo) › \(place?.branch ?? Format.detached)"
        } else {
            hasRepo = false
            placeText = digest.folder.map { "~/\($0)" } ?? AgentCardContent.noPlace
        }
        let detail = AgentCardContent.detail(record: record, digest: digest, attention: attention)
        self.detail = detail
        progress = AgentCardContent.progress(digest: digest, detail: detail)
        // A check older than the current step says nothing about the work now (rule C2).
        if let check = digest.check, let stepStart = digest.stepSinceMs, let at = check.atMs, at < stepStart,
            check.status != .running
        {
            self.check = nil
        } else {
            check = digest.check
        }
        let prompt = PromptAvailability.evaluate(capabilities: record.capabilities, state: record.state, linkLive: !isStale)
        actions = AgentCardContent.actions(state: record.state, substate: record.substate).filter {
            ($0 != .reply && $0 != .retry) || prompt.isReady
        }
    }

    private static func detail(record: AgentRecord, digest: AgentDigest, attention: [AttentionItem]) -> Detail {
        switch record.state {
        case .needsInput, .failed, .suspect:
            if let request = attention.lazy.compactMap({ RequestText.text($0.record.request, cwd: record.cwd) }).first {
                return .request(request.text, isCommand: request.isCommand)
            }
            if record.state == .needsInput, let step = digest.step { return .text(step, isPrimary: true) }
            let error = record.state == .needsInput ? digest.activity : digest.update ?? nonEmpty(digest.evidence) ?? digest.activity
            return error.map { .text($0, isPrimary: true) } ?? .none
        case .working:
            if let step = digest.step { return .step(step, sinceMs: digest.stepSinceMs) }
            return digest.activity.map { .text($0, isPrimary: true) } ?? .none
        case .ready:
            return (digest.update ?? digest.activity).map { .text($0, isPrimary: false) } ?? .none
        case .idle, .ended, .unknown, .unrecognized:
            return (digest.update ?? digest.activity).map { .text($0, isPrimary: false) } ?? .none
        }
    }

    private static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }

    private static func progress(digest: AgentDigest, detail: Detail) -> Progress {
        if let plan = digest.plan { return .plan(done: plan.done, total: plan.total) }
        if let counts = digest.countsLine { return .text(counts) }
        // The update line, unless row 3 shows it already.
        if let update = digest.update, update != detail.text { return .text(update) }
        return .none
    }

    private static func actions(state: AgentState, substate: AgentSubstate?) -> [Action] {
        switch state {
        case .needsInput:
            return substate == .question || substate == .form || substate == .stdin || substate == .password
                ? [.reply, .open] : [.approve, .deny, .open]
        case .failed: return [.retry, .open]
        case .suspect: return [.interrupt, .notStuck, .open]
        default: return []
        }
    }

    /// The text that VoiceOver reads for the card:
    /// "<title>, <harness>, <state>, <substate>, <age>. Step: <step>, <step age>. Plan 4 of 7. Tests passed 4 minutes ago. <place>."
    public func spoken(nowMs: Int64, timeZone: TimeZone) -> String {
        var head = [title, harness.name, stateLabel.hasSuffix("?") ? String(stateLabel.dropLast()) + ", not sure" : stateLabel]
        if let substate { head.append(substate) }
        if isStale {
            head.append("old data, \(StaleMark.text(asOfMs: asOfMs, timeZone: timeZone))")
        } else if let sinceMs {
            head.append(Format.spokenAge(milliseconds: nowMs - sinceMs))
        }
        if isUnread { head.append("not seen") }
        if isMuted { head.append("muted") }
        var sentences = [head.joined(separator: ", ")]
        if let collision { sentences.append(collision.detailText) }
        switch detail {
        case .request(let text, _): sentences.append("Request: \(text)")
        case .step(let text, let since):
            sentences.append("Step: \(text)" + (since.map { ", \(Format.spokenAge(milliseconds: nowMs - $0))" } ?? ""))
        case .text(let text, _): sentences.append(text)
        case .none: break
        }
        switch progress {
        case .plan(let done, let total): sentences.append("Plan \(done) of \(total)")
        case .text(let text): sentences.append(text)
        case .none: break
        }
        if let check {
            let age = check.atMs.map { " \(Format.spokenAge(milliseconds: nowMs - $0)) ago" } ?? ""
            sentences.append("\(check.kind.prefix(1).uppercased() + check.kind.dropFirst()) \(check.word)\(age)")
        }
        sentences.append(hasRepo ? placeText.replacingOccurrences(of: " › ", with: " branch ") : placeText)
        sentences.append("on \(device)")
        if let context { sentences.append(context.replacingOccurrences(of: "ctx ", with: "context ")) }
        return sentences.joined(separator: ". ") + "."
    }
}

/// The request of an attention item as one line: a command, a question or a tool phrase.
nonisolated enum RequestText {
    /// The line and whether it is a command. `nil` when the request gives no text.
    static func text(_ request: JSONValue?, cwd: String?) -> (text: String, isCommand: Bool)? {
        guard let members = request?.objectValue else { return nil }
        for key in ["question", "prompt", "message"] {
            if let text = DisplayText.summaryIfAny(members[key]?.stringValue) { return (text, false) }
        }
        let tool = members["tool"]?.stringValue ?? members["tool_name"]?.stringValue
        let input = members["input"] ?? members["tool_input"]
        if let command = ProgressText.command(in: input) ?? members["command"]?.stringValue {
            let line = DisplayText.plain(ProgressText.displayCommand(command))
            guard !line.isEmpty else { return nil }
            let name = tool.map { DisplayText.plain($0, limit: AgentProgress.Limits.nameCharacters) } ?? "Bash"
            return ("\(name): \(line)", true)
        }
        guard let tool else { return nil }
        let phrase = DisplayText.plain(ProgressText.stepPhrase(tool: tool, input: input, cwd: cwd))
        return phrase.isEmpty ? nil : (phrase, false)
    }
}

/// The card of one agent. It reads `agent.card` and `agent.isSelected` only, then hands the values to `AgentCardView`.
/// The parent never reads the selection, so a selection move runs the body of 2 cards only.
struct AgentCard: View {
    let agent: AgentModel
    let clock: FleetClock
    /// `true` when the fleet has 2 or more devices (rule C5).
    let showsDevice: Bool
    /// Opens the agent: selects it and shows the inspector.
    let open: () -> Void
    /// Runs the buttons other than "Open", or `nil`: then only "Open" acts.
    var actions: (any CardActionRunning)? = nil

    var body: some View {
        let _ = FleetTrace.body("AgentCard")
        AgentCardView(
            content: agent.card, clock: clock, isSelected: agent.isSelected, showsDevice: showsDevice, open: open,
            actions: actions
        )
        .equatable()
    }
}

/// The body of a card. SwiftUI skips it when the content, the selection and the device rule are equal.
struct AgentCardView: View, Equatable {
    let content: AgentCardContent
    let clock: FleetClock
    let isSelected: Bool
    let showsDevice: Bool
    let open: () -> Void
    let actions: (any CardActionRunning)?

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: AgentCardView, rhs: AgentCardView) -> Bool {
        lhs.content == rhs.content && lhs.isSelected == rhs.isSelected && lhs.showsDevice == rhs.showsDevice
            && lhs.clock === rhs.clock && lhs.actions === rhs.actions
    }

    var body: some View {
        let _ = FleetTrace.body("AgentCardView")
        let style = StateStyle(content.state)
        let dimmed = content.isStale ? Tokens.staleOpacity : 1
        HStack(spacing: 0) {
            // Only ranks 1 to 3 have the bar.
            Rectangle()
                .fill(content.isSalient ? style.color.color : Color.clear)
                .frame(width: Tokens.Size.attentionBarWidth)
                .accessibilityHidden(true)
            // Each row is its own Equatable view, so a new activity runs the detail row only, not the whole card.
            VStack(alignment: .leading, spacing: Tokens.Space.row) {
                CardStateRow(
                    state: content.state, label: content.stateLabel, substate: content.substate, isStale: content.isStale,
                    asOfMs: content.asOfMs, sinceMs: content.sinceMs, collision: content.collision, clock: clock
                )
                .equatable()
                CardTitleRow(
                    title: content.title, isCalm: content.isCalmTitle, isUnread: content.isUnread, isMuted: content.isMuted,
                    harness: content.harness, dimmed: dimmed
                )
                .equatable()
                CardDetailRow(detail: content.detail, dimmed: dimmed, clock: clock).equatable()
                if content.isSalient {
                    placeRow(dimmed)
                    CardActionRow(
                        key: content.key, actions: content.actions.filter { $0 != .approve && $0 != .deny },
                        isStale: content.isStale, runner: actions, open: open
                    )
                    .equatable()
                } else {
                    CardProgressRow(progress: content.progress, check: content.check, dimmed: dimmed, clock: clock)
                        .equatable()
                    placeRow(dimmed)
                }
            }
            .padding(.leading, Tokens.Space.s4 - Tokens.Size.attentionBarWidth)
            .padding([.trailing, .top, .bottom], Tokens.Space.s4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(height: Tokens.Size.card.height)
        .background {
            ZStack {
                (isHovered ? Tokens.Palette.bgHover : Tokens.Palette.bgRaised).color
                if content.isSalient { style.color.color.opacity(tintOpacity) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(
                    isSelected ? Tokens.Palette.accentSelection.color : borderColor,
                    lineWidth: isSelected ? Tokens.Size.selectionOutline : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .linear(duration: Motion.hover)) { isHovered = hovering }
        }
        .accessibilityElement(children: .ignore)
        .modifier(CardSpeech(content: content, clock: clock))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Open", open)
        .accessibilityAction(named: "Inspect", open)
    }

    private var tintOpacity: Double {
        let base = colorScheme == .dark ? Tokens.Tint.dark : Tokens.Tint.light
        return contrast == .increased ? base * Tokens.Tint.highContrastFactor : base
    }

    /// Increase Contrast: `border.subtle` becomes `border.strong`.
    private var borderColor: Color {
        contrast == .increased ? Tokens.Palette.borderStrong.color : Tokens.Palette.borderSubtle.color
    }

    private func placeRow(_ dimmed: Double) -> some View {
        CardPlaceRow(
            hasRepo: content.hasRepo, place: content.placeText, device: showsDevice ? content.device : nil,
            context: content.contextUsage, dimmed: dimmed
        )
        .equatable()
    }
}

/// The secondary text color of a card. Increase Contrast makes it `text.primary`.
@MainActor
private func cardSecondary(_ contrast: ColorSchemeContrast) -> Color {
    contrast == .increased ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color
}

/// Row 1 of a card: the glyph, the state word, the substate, and the age (or "as of" for a stale card).
private struct CardStateRow: View, Equatable {
    let state: AgentState
    let label: String
    let substate: String?
    let isStale: Bool
    let asOfMs: Int64?
    let sinceMs: Int64?
    let collision: AgentCollisionInfo?
    let clock: FleetClock

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: CardStateRow, rhs: CardStateRow) -> Bool {
        lhs.state == rhs.state && lhs.label == rhs.label && lhs.substate == rhs.substate && lhs.isStale == rhs.isStale
            && lhs.collision == rhs.collision && lhs.asOfMs == rhs.asOfMs && lhs.sinceMs == rhs.sinceMs && lhs.clock === rhs.clock
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            HStack(spacing: Tokens.Space.s2) {
                StateGlyph(state: state)
                Text(label)
                    .font(Typeface.subStrong)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .fixedSize()
                if let substate {
                    Text(substate)
                        .font(Typeface.sub)
                        .foregroundStyle(cardSecondary(contrast))
                }
            }
            .opacity(isStale ? Tokens.staleOpacity : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: Motion.stateChange), value: state)
            Spacer(minLength: Tokens.Space.s3)
            if let collision, collision.severity != .sameBranch {
                let conflict = collision.severity == .overlappingFiles
                Image(systemName: conflict ? "exclamationmark.triangle.fill" : "arrow.triangle.branch")
                    .font(Typeface.subStrong)
                    .foregroundStyle(conflict ? Tokens.Palette.statusFailed.color : Tokens.Palette.statusNeeds.color)
                    .accessibilityLabel(collision.shortLabel)
                    .help(collision.detailText)
            }
            if isStale {
                StaleMark(asOfMs: asOfMs, clock: clock)
            } else {
                AgeText(sinceMs: sinceMs, clock: clock)
            }
        }
        .lineLimit(1)
        .frame(height: Tokens.Size.cardRow)
    }
}

/// Row 2 of a card: the title, the unread dot, the muted mark, and the harness chip.
private struct CardTitleRow: View, Equatable {
    let title: String
    let isCalm: Bool
    let isUnread: Bool
    let isMuted: Bool
    let harness: HarnessStyle
    let dimmed: Double

    nonisolated static func == (lhs: CardTitleRow, rhs: CardTitleRow) -> Bool {
        lhs.title == rhs.title && lhs.isCalm == rhs.isCalm && lhs.isUnread == rhs.isUnread && lhs.isMuted == rhs.isMuted
            && lhs.harness == rhs.harness && lhs.dimmed == rhs.dimmed
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            HStack(spacing: Tokens.Space.s3) {
                Text(title)
                    .font(isCalm && !isUnread ? Typeface.body : Typeface.headline)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(title)
                if isUnread {
                    Circle()
                        .fill(Tokens.Palette.accentSelection.color)
                        .frame(width: Tokens.Size.unreadDot, height: Tokens.Size.unreadDot)
                }
                if isMuted {
                    Image(systemName: "bell.slash")
                        .font(.system(size: Tokens.TypeSize.micro))
                        .foregroundStyle(Tokens.Palette.textTertiary.color)
                }
            }
            .opacity(dimmed)
            Spacer(minLength: Tokens.Space.s2)
            HarnessChip(harness: harness)
                .opacity(dimmed)
        }
        .frame(height: Tokens.Size.cardTitleRow)
    }
}

/// Row 3 of a card: the request, the step with its age, or one line of text.
private struct CardDetailRow: View, Equatable {
    let detail: AgentCardContent.Detail
    let dimmed: Double
    let clock: FleetClock

    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (lhs: CardDetailRow, rhs: CardDetailRow) -> Bool {
        lhs.detail == rhs.detail && lhs.dimmed == rhs.dimmed && lhs.clock === rhs.clock
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            switch detail {
            case .request(let text, let isCommand):
                Text(text)
                    .font(isCommand ? Typeface.mono : Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .truncationMode(.tail)
            case .step(let text, let sinceMs):
                Text(text)
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .truncationMode(.tail)
                if let sinceMs {
                    Text("·")
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textTertiary.color)
                    AgeText(sinceMs: sinceMs, clock: clock)
                }
            case .text(let text, let isPrimary):
                Text(text)
                    .font(Typeface.callout)
                    .foregroundStyle(isPrimary ? Tokens.Palette.textPrimary.color : cardSecondary(contrast))
                    .truncationMode(.tail)
            case .none:
                Text("No activity")
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(height: Tokens.Size.cardRow)
        .opacity(dimmed)
        .help(detail.text)
    }
}

/// Row 4 of a calm card: the plan bar and the last check. With no plan: the counts, the update or "No plan".
private struct CardProgressRow: View, Equatable {
    let progress: AgentCardContent.Progress
    let check: CheckDigest?
    let dimmed: Double
    let clock: FleetClock

    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (lhs: CardProgressRow, rhs: CardProgressRow) -> Bool {
        lhs.progress == rhs.progress && lhs.check == rhs.check && lhs.dimmed == rhs.dimmed && lhs.clock === rhs.clock
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s4) {
            switch progress {
            case .plan(let done, let total):
                PlanBar(done: done, total: total)
            case .text(let text):
                Text(text)
                    .font(Typeface.subDigits)
                    .foregroundStyle(cardSecondary(contrast))
                    .truncationMode(.tail)
            case .none:
                Text("No plan")
                    .font(Typeface.sub)
                    .foregroundStyle(cardSecondary(contrast))
            }
            Spacer(minLength: 0)
            if let check {
                CheckChip(check: check, clock: clock)
            }
        }
        .lineLimit(1)
        .frame(height: Tokens.Size.cardRow)
        .opacity(dimmed)
    }
}

/// Row 5 of a calm card, row 4 of an attention card: the place, the device with 2 or more devices, the context.
private struct CardPlaceRow: View, Equatable {
    let hasRepo: Bool
    let place: String
    /// The device name, or `nil` when the fleet has one device (rule C5).
    let device: String?
    let context: ContextDigest?
    let dimmed: Double

    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (lhs: CardPlaceRow, rhs: CardPlaceRow) -> Bool {
        lhs.hasRepo == rhs.hasRepo && lhs.place == rhs.place && lhs.device == rhs.device && lhs.context == rhs.context
            && lhs.dimmed == rhs.dimmed
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            Image(systemName: hasRepo ? "arrow.triangle.branch" : "folder")
                .font(.system(size: Tokens.TypeSize.micro))
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)
            // The place cuts at the end, so a branch name keeps its start.
            Text(place)
                .font(Typeface.sub)
                .truncationMode(.tail)
                .help(place)
            Spacer(minLength: Tokens.Space.s3)
            if let device {
                Text(device)
                    .font(Typeface.sub)
                    .fixedSize()
            }
            if let context {
                HStack(spacing: 4) {
                    if let fraction = context.fraction {
                        Circle()
                            .stroke(Tokens.Palette.borderStrong.color, lineWidth: 2)
                            .overlay {
                                Circle().trim(from: 0, to: CGFloat(fraction))
                                    .stroke(fraction >= 0.8 ? Tokens.Palette.fillWarning.color : cardSecondary(contrast),
                                            lineWidth: 2)
                                    .rotationEffect(.degrees(-90))
                            }
                            .frame(width: 10, height: 10)
                            .accessibilityHidden(true)
                    }
                    Text("ctx \(context.short)").font(Typeface.subDigits)
                }
                .fixedSize()
                .help("Context used: \(context.long)")
            }
        }
        .foregroundStyle(cardSecondary(contrast))
        .lineLimit(1)
        .frame(height: Tokens.Size.cardRow)
        .opacity(dimmed)
    }
}

/// Row 5 of an attention card: up to 3 small buttons. "Open" always acts on a live card.
/// Each other button acts through the runner of the card buttons; with no runner it is off and says so.
private struct CardActionRow: View, Equatable {
    let key: AgentKey
    let actions: [AgentCardContent.Action]
    let isStale: Bool
    let runner: (any CardActionRunning)?
    let open: () -> Void

    /// The closure is left out: each card passes the same action for its agent.
    nonisolated static func == (lhs: CardActionRow, rhs: CardActionRow) -> Bool {
        lhs.key == rhs.key && lhs.actions == rhs.actions && lhs.isStale == rhs.isStale && lhs.runner === rhs.runner
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            ForEach(actions, id: \.self) { action in
                // `canRun` reads observable state of the runner, so this body runs again when that state changes.
                let state = CardButtonState.make(
                    action, isStale: isStale, canRun: action == .open ? true : runner?.canRun(action, for: key))
                CardButton(action: action, state: state) {
                    if action == .open { open() } else { runner?.run(action, for: key) }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(height: Tokens.Size.cardButton)
        .opacity(isStale ? Tokens.staleOpacity : 1)
    }
}

/// A small button of an attention card, with its key hint.
private struct CardButton: View {
    let action: AgentCardContent.Action
    let state: CardButtonState
    let run: () -> Void

    var body: some View {
        let button = Button(action: run) {
            HStack(spacing: Tokens.Space.s2) {
                Text(action.title)
                if let key = action.key {
                    Text(key)
                        .font(.system(size: Tokens.TypeSize.chip, weight: .medium, design: .monospaced))
                        .opacity(CardButton.keyOpacity)
                }
            }
        }
        .controlSize(.small)
        .disabled(!state.isEnabled)
        .help(state.help)
        .accessibilityLabel(action.title)
        // Each card button keeps a 24 pt hit area.
        .frame(minHeight: Tokens.Size.clickTarget)
        if action.isProminent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    /// The opacity of the key hint. Reason: the hint is secondary to the title, as in the menus of macOS.
    static let keyOpacity = 0.7
}

/// The VoiceOver label of a card. Only this modifier reads the clock, so the 1 s tick runs it and not the card body.
private struct CardSpeech: ViewModifier {
    let content: AgentCardContent
    let clock: FleetClock

    func body(content view: Content) -> some View {
        // The newest time of the label sets the clock value: an old card reads the 10 s clock only.
        let newest = [content.sinceMs, content.detail.sinceMs, content.check?.atMs].compactMap { $0 }.max()
        view.accessibilityLabel(content.spoken(nowMs: clock.ageNowMs(since: newest), timeZone: clock.timeZone))
    }
}

/// One compact row of an agent, for the expanded sections "Idle Today" and "Dormant".
struct AgentRow: View {
    let agent: AgentModel
    let clock: FleetClock
    /// `true` when the fleet has 2 or more devices (rule C5).
    var showsDevice = true

    var body: some View {
        AgentRowView(content: agent.card, clock: clock, isSelected: agent.isSelected, showsDevice: showsDevice).equatable()
    }
}

/// The body of a compact row. SwiftUI skips it when the content and the selection are equal.
private struct AgentRowView: View, Equatable {
    let content: AgentCardContent
    let clock: FleetClock
    let isSelected: Bool
    let showsDevice: Bool

    nonisolated static func == (lhs: AgentRowView, rhs: AgentRowView) -> Bool {
        lhs.content == rhs.content && lhs.isSelected == rhs.isSelected && lhs.showsDevice == rhs.showsDevice
            && lhs.clock === rhs.clock
    }

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            StateGlyph(state: content.state, size: Tokens.Size.glyphRow)
            Text(content.title)
                .font(Typeface.body)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(1)
                .frame(width: AgentRow.titleWidth, alignment: .leading)
            Text(content.substate.map { "\(content.stateLabel) - \($0)" } ?? content.stateLabel)
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .frame(width: AgentRow.stateWidth, alignment: .leading)
            Text(content.placeText)
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(content.placeText)
            if showsDevice {
                Text(content.device)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
            }
            if content.isStale {
                StaleMark(asOfMs: content.asOfMs, clock: clock)
            } else {
                AgeText(sinceMs: content.sinceMs, clock: clock)
                    .frame(minWidth: AgentRow.ageWidth, alignment: .trailing)
            }
        }
        .opacity(content.isStale ? Tokens.staleOpacity : 1)
        .padding(.horizontal, Tokens.Space.s3)
        .frame(height: Tokens.Size.tableRowHeight)
        .background(
            isSelected ? Tokens.Palette.bgHover.color : Color.clear, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: Tokens.Radius.chip)
                    .strokeBorder(Tokens.Palette.accentSelection.color, lineWidth: Tokens.Size.selectionOutline)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .modifier(CardSpeech(content: content, clock: clock))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

extension AgentRow {
    /// The width of the name column of a compact row. Reason: the width of the "Agent" column of the table mode.
    static let titleWidth: CGFloat = 140
    /// The width of the state column of a compact row. Reason: fits "Idle - dormant" at 11 pt.
    static let stateWidth: CGFloat = 96
    /// The smallest width of the age. Reason: fits "52d" at 11 pt, so the ages form a column.
    static let ageWidth: CGFloat = 28
}
