// The Progress tab of the inspector: goal, now, plan, milestones, files, counts and request.
import OrchCore
import SwiftUI

/// The Progress tab. It reads the agent digest and current collision.
struct ProgressTab: View {
    let agent: AgentModel
    let clock: FleetClock
    /// Opens the Diff tab. A click on a file calls it.
    let openDiff: () -> Void

    var body: some View {
        let _ = FleetTrace.body("ProgressTab")
        let digest = agent.digest
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: ProgressTab.blockGap) {
                if let collision = agent.collision {
                    CollisionCallout(collision: collision)
                }
                if let goal = digest.goal {
                    ProgressBlock(title: "Goal") {
                        // One clean line; the whole goal shows in the tooltip.
                        Text(goal)
                            .font(Typeface.body)
                            .foregroundStyle(Tokens.Palette.textPrimary.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(digest.goalDetail ?? goal)
                            .accessibilityLabel("Goal: \(digest.goalDetail ?? goal)")
                    }
                }
                NowBlock(digest: digest, clock: clock)
                if let plan = digest.plan {
                    PlanBlock(plan: plan)
                }
                if !digest.milestones.isEmpty {
                    MilestoneBlock(milestones: digest.milestones, timeZone: clock.timeZone)
                }
                if !digest.files.isEmpty {
                    FilesBlock(files: digest.files, open: openDiff)
                }
                if let counts = ProgressTab.countsText(digest.counts) {
                    ProgressBlock(title: "Counts") {
                        Text(counts)
                            .font(Typeface.calloutDigits)
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let request = digest.request, request != digest.goal {
                    RequestBlock(text: request)
                }
                if digest.goal == nil, digest.step == nil, digest.plan == nil, digest.milestones.isEmpty, digest.files.isEmpty {
                    Text("\(digest.harness.name) reports no plan and no steps. The state and the activity come from its process.")
                        .font(Typeface.callout)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DetailsBlock(agent: agent, clock: clock)
            }
            .padding(Tokens.Space.s5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Tokens.Palette.bgWindow.color)
    }

    /// The gap between 2 blocks.
    static let blockGap: CGFloat = 16

    /// "214 tool calls · 9 files edited · 31 commands · 2 errors · 6 turns", or `nil` with no count.
    nonisolated static func countsText(_ counts: AgentProgress.Counts?) -> String? {
        guard let counts else { return nil }
        let parts: [(Int, String, String)] = [
            (counts.toolCalls, "tool call", "tool calls"),
            (counts.filesEdited, "file edited", "files edited"),
            (counts.commands, "command", "commands"),
            (counts.errors, "error", "errors"),
            (counts.turns, "turn", "turns"),
        ]
        let shown = parts.filter { $0.0 > 0 }.map { "\(DisplayText.integer($0.0)) \($0.0 == 1 ? $0.1 : $0.2)" }
        return shown.isEmpty ? nil : shown.joined(separator: " · ")
    }
}

private struct CollisionCallout: View {
    let collision: AgentCollisionInfo

    private var heading: String {
        switch collision.severity {
        case .overlappingFiles: "Potential file conflict"
        case .sharedWorkspace: "Shared worktree"
        case .sameBranch: "Same branch across worktrees"
        }
    }

    private var accent: Color {
        switch collision.severity {
        case .overlappingFiles: Tokens.Palette.statusFailed.color
        case .sharedWorkspace: Tokens.Palette.statusNeeds.color
        case .sameBranch: Tokens.Palette.textSecondary.color
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s2) {
            Text(heading)
                .font(Typeface.subStrong)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .accessibilityAddTraits(.isHeader)
            Text("Other agents: \(collision.peerTitles.joined(separator: ", "))")
                .font(Typeface.callout)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(collision.overlappingFiles, id: \.self) { file in
                Text(file)
                    .font(Typeface.monoSmall)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file)
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .padding(.leading, Tokens.Space.s4)
        .padding([.trailing, .top, .bottom], Tokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.bgRaised.color)
        .overlay(alignment: .leading) {
            Rectangle().fill(accent).frame(width: Tokens.Size.attentionBarWidth)
                .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.bar))
        }
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.input))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.input)
                .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A block of the Progress tab: a title in 11 semibold `text.secondary`, then the content.
struct ProgressBlock<Content: View>: View {
    let title: String
    var trailing: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s3) {
            HStack {
                Text(title)
                    .font(Typeface.subStrong)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Tokens.Space.s3)
                if let trailing {
                    Text(trailing)
                        .font(Typeface.subDigits)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Now": the step and its age, the update in quotes, the check chip and the context meter.
private struct NowBlock: View {
    let digest: AgentDigest
    let clock: FleetClock

    var body: some View {
        ProgressBlock(title: "Now") {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Space.s3) {
                Text(digest.step ?? digest.activity ?? "No activity")
                    .font(Typeface.headline)
                    .foregroundStyle(
                        digest.step == nil && digest.activity == nil
                            ? Tokens.Palette.textSecondary.color : Tokens.Palette.textPrimary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: Tokens.Space.s3)
                if let since = digest.stepSinceMs {
                    HStack(spacing: Tokens.Space.s1) {
                        Text("for")
                            .font(Typeface.sub)
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                        AgeText(sinceMs: since, clock: clock)
                    }
                    .fixedSize()
                }
            }
            if let update = digest.update, update != digest.step {
                Text("“\(update)”")
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if digest.check != nil || digest.context != nil {
                HStack(spacing: Tokens.Space.s4) {
                    if let check = digest.check {
                        CheckChip(check: check, clock: clock)
                            .accessibilityHidden(false)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(check.kind) \(check.word)")
                    }
                    Spacer(minLength: 0)
                    if let context = digest.context {
                        ContextMeter(context: context)
                    }
                }
            }
        }
    }
}

/// The context meter: a 48 x 4 bar and "82k of 200k". With no limit it shows the tokens only.
private struct ContextMeter: View {
    let context: ContextDigest

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            if let fraction = context.fraction {
                PlanTrack(
                    fraction: fraction, size: Tokens.Size.contextMeter,
                    fill: fraction >= ContextMeter.warning ? Tokens.Palette.fillWarning.color : nil)
            }
            Text(context.long)
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context \(context.long)")
    }

    /// The fraction from which the meter shows the needs-input color. Reason: near the limit an agent compacts or stops.
    static let warning = 0.8
}

/// "Plan": "4 of 7" and one row of 22 pt for each item.
private struct PlanBlock: View {
    let plan: PlanDigest

    var body: some View {
        ProgressBlock(title: "Plan", trailing: plan.long) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(plan.items.enumerated()), id: \.offset) { _, item in
                    PlanRow(item: item)
                }
            }
        }
    }
}

/// One plan item: its symbol and its text, in the style of its status.
private struct PlanRow: View {
    let item: PlanDigest.Item

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: symbol)
                .font(.system(size: Tokens.TypeSize.callout))
                .foregroundStyle(symbolColor)
                .frame(width: PlanRow.symbolWidth)
            Text(item.text)
                .font(item.status == .active ? Typeface.headline : Typeface.body)
                .foregroundStyle(item.status == .done ? Tokens.Palette.textSecondary.color : Tokens.Palette.textPrimary.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(item.text)
            Spacer(minLength: 0)
        }
        .frame(height: PlanRow.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(spokenStatus): \(item.text)")
    }

    /// The row height.
    static let height: CGFloat = 22
    /// The symbol column. Reason: the 12 pt symbols align on one axis.
    static let symbolWidth: CGFloat = 16

    private var symbol: String {
        switch item.status {
        case .done: return "checkmark.circle.fill"
        case .active: return "play.circle.fill"
        case .pending, .unrecognized: return "circle"
        }
    }

    private var symbolColor: Color {
        switch item.status {
        case .done: return Tokens.Palette.textSecondary.color
        case .active: return Tokens.Palette.statusWorking.color
        case .pending, .unrecognized: return Tokens.Palette.textTertiary.color
        }
    }

    private var spokenStatus: String {
        switch item.status {
        case .done: return "Done"
        case .active: return "Current"
        case .pending, .unrecognized: return "Open"
        }
    }
}

/// "Milestones": newest first. Each row: "HH:MM", a symbol on a rail, and the text.
private struct MilestoneBlock: View {
    let milestones: [MilestoneDigest]
    let timeZone: TimeZone

    var body: some View {
        ProgressBlock(title: "Milestones") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(milestones.enumerated()), id: \.offset) { index, milestone in
                    HStack(alignment: .center, spacing: Tokens.Space.s3) {
                        Text(milestone.atMs.map { Format.clock(ms: $0, timeZone: timeZone) } ?? "")
                            .font(Typeface.monoSmall)
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                            .frame(width: MilestoneBlock.timeWidth, alignment: .leading)
                        ZStack {
                            Rectangle()
                                .fill(Tokens.Palette.borderStrong.color)
                                .frame(width: 1)
                                .padding(.top, index == 0 ? MilestoneBlock.rowHeight / 2 : 0)
                                .padding(.bottom, index == milestones.count - 1 ? MilestoneBlock.rowHeight / 2 : 0)
                            Image(systemName: milestone.symbol)
                                .font(.system(size: Tokens.TypeSize.sub))
                                .foregroundStyle(MilestoneBlock.color(milestone.kind))
                                .frame(width: MilestoneBlock.symbolSize, height: MilestoneBlock.symbolSize)
                                .background(Tokens.Palette.bgWindow.color, in: Circle())
                        }
                        .frame(width: MilestoneBlock.symbolSize)
                        Text(milestone.text)
                            .font(Typeface.callout)
                            .foregroundStyle(Tokens.Palette.textPrimary.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(milestone.detail ?? milestone.text)
                        Spacer(minLength: 0)
                    }
                    .frame(height: MilestoneBlock.rowHeight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        [milestone.atMs.map { Format.clock(ms: $0, timeZone: timeZone) }, milestone.text].compactMap { $0 }
                            .joined(separator: ", "))
                }
            }
        }
    }

    /// A milestone row. Reason: the fixed height of a timeline row keeps the layout cost flat.
    static let rowHeight: CGFloat = 22
    /// The symbol on the rail.
    static let symbolSize: CGFloat = 16
    /// The time column. Reason: fits "23:59" in SF Mono 11.
    static let timeWidth: CGFloat = 38

    /// Check milestones use the check colors. Others use `text.secondary`.
    static func color(_ kind: MilestoneKind) -> Color {
        switch kind {
        case .checkPassed: return Tokens.Palette.statusReady.color
        case .checkFailed, .error: return Tokens.Palette.statusFailed.color
        case .approval: return Tokens.Palette.statusNeeds.color
        default: return Tokens.Palette.textSecondary.color
        }
    }
}

/// "Files": the last 10 files, SF Mono 11, cut in the middle. A click opens the Diff tab.
private struct FilesBlock: View {
    let files: [String]
    let open: () -> Void

    var body: some View {
        ProgressBlock(title: "Files", trailing: files.count == 1 ? "1 file" : "\(files.count) files") {
            VStack(alignment: .leading, spacing: Tokens.Space.s1) {
                ForEach(files, id: \.self) { file in
                    Button(action: open) {
                        Text(file)
                            .font(Typeface.monoSmall)
                            .foregroundStyle(Tokens.Palette.textPrimary.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, minHeight: Tokens.Size.timelineRowHeight, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(file)
                    .accessibilityLabel("File \(file)")
                    .accessibilityHint("Opens the Diff tab")
                }
            }
        }
    }
}

/// "Request": the first user prompt, 2 lines, with "More".
private struct RequestBlock: View {
    let text: String
    @State private var isExpanded = false

    var body: some View {
        ProgressBlock(title: "Request") {
            Text(text)
                .font(Typeface.callout)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(isExpanded ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if text.count > RequestBlock.moreThreshold {
                Button(isExpanded ? "Less" : "More") { isExpanded.toggle() }
                    .buttonStyle(.link)
                    .font(Typeface.sub)
            }
        }
    }

    /// The character count above which "More" shows. Reason: about 2 lines at 12 pt in the inspector of 380 pt.
    static let moreThreshold = 110
}

/// "Details": the git fields and the agent fields, closed by default.
private struct DetailsBlock: View {
    let agent: AgentModel
    let clock: FleetClock
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: Tokens.Space.s4) {
                Text(InspectorContent.confidenceLine(agent.record))
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                let home = NSHomeDirectory()
                let git = InspectorContent.gitFields(agent, home: home)
                FieldList(
                    title: "Git",
                    fields: git.isEmpty ? [InspectorField(label: "Repo", value: "The agent has no git worktree.")] : git)
                FieldList(title: "Agent", fields: InspectorContent.fields(agent, nowMs: clock.nowMs, home: home))
            }
            .padding(.top, Tokens.Space.s3)
        } label: {
            Text("Details")
                .font(Typeface.subStrong)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
    }
}
