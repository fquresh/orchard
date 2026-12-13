import OrchCore
import OrchUI
import SwiftUI

public struct MockInspector: View {
    let agent: MockAgent

    public init(agent: MockAgent) {
        self.agent = agent
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            tabs
            Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(height: 1)
            progress
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Tokens.Palette.bgWindow.color)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Tokens.Space.s2) {
                Glyph(state: agent.state)
                Text(StateStyle(agent.state).label).font(Typeface.subStrong).foregroundStyle(Tokens.Palette.textPrimary.color)
                if let sub = agent.substate { Text(sub).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color) }
                Text("· \(NumberText.age(seconds: agent.ageSeconds))").font(Typeface.subDigits)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                Spacer()
                HarnessChip(harness: agent.harness)
                Text(agent.harness.name).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Text(agent.title).font(Typeface.title).foregroundStyle(Tokens.Palette.textPrimary.color).lineLimit(2)
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                Text("\(agent.repo ?? "~/\(agent.folder)") › \(agent.branch ?? "-")  ·  \(agent.device)  ·  high confidence")
                    .font(Typeface.sub)
            }
            .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .padding(Tokens.Space.s5)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(["Progress", "Timeline", "Terminal", "Diff"], id: \.self) { tab in
                Text(tab)
                    .font(.system(size: 12, weight: tab == "Progress" ? .semibold : .regular))
                    .foregroundStyle(tab == "Progress" ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(tab == "Progress" ? Tokens.Palette.bgHover.color : .clear, in: Capsule())
            }
            Spacer()
        }
        .padding(.horizontal, Tokens.Space.s5 - 4)
        .padding(.bottom, Tokens.Space.s3)
    }

    private var progress: some View {
        let p = agent.progress
        return VStack(alignment: .leading, spacing: Tokens.Space.s5) {
            if let goal = p.goal {
                Block(title: "Goal") {
                    Text(goal).font(Typeface.body).foregroundStyle(Tokens.Palette.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let step = p.step {
                Block(title: "Now") {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(step).font(Typeface.headline).foregroundStyle(Tokens.Palette.textPrimary.color)
                            Spacer()
                            Text("for \(NumberText.age(seconds: p.stepAgeSeconds ?? 0))").font(Typeface.subDigits)
                                .foregroundStyle(Tokens.Palette.textSecondary.color)
                        }
                        if let update = p.update {
                            Text("“\(update)”").font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: Tokens.Space.s4) {
                            if let check = p.check { CheckChip(check: check) }
                            Spacer()
                            if let tokens = p.contextTokens, let limit = p.contextLimit {
                                ContextMeter(tokens: tokens, limit: limit)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            if !p.plan.isEmpty {
                Block(title: "Plan", trailing: "\(p.planDone) of \(p.planTotal)") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(p.plan) { item in
                            HStack(spacing: Tokens.Space.s3) {
                                Image(systemName: item.done ? "checkmark.circle.fill" : item.isCurrent ? "play.circle.fill" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(
                                        item.isCurrent
                                            ? Tokens.Palette.statusWorking.color
                                            : item.done ? Tokens.Palette.textSecondary.color : Tokens.Palette.textTertiary.color)
                                Text(item.text)
                                    .font(item.isCurrent ? Typeface.headline : Typeface.body)
                                    .foregroundStyle(item.done ? Tokens.Palette.textSecondary.color : Tokens.Palette.textPrimary.color)
                                    .lineLimit(1)
                            }
                            .frame(height: 22)
                        }
                    }
                }
            }
            if !p.milestones.isEmpty {
                Block(title: "Milestones") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(p.milestones.reversed()) { milestone in
                            MilestoneRow(milestone: milestone, isLast: milestone.id == p.milestones.first?.id)
                        }
                    }
                }
            }
        }
        .padding(Tokens.Space.s5)
    }
}

struct Block<Content: View>: View {
    let title: String
    var trailing: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Tokens.Palette.textSecondary.color)
                Spacer()
                if let trailing { Text(trailing).font(Typeface.subDigits).foregroundStyle(Tokens.Palette.textSecondary.color) }
            }
            content
        }
    }
}

struct ContextMeter: View {
    let tokens: Int64
    let limit: Int64

    var body: some View {
        HStack(spacing: 6) {
            Text("context").font(Typeface.sub)
            ZStack(alignment: .leading) {
                Capsule().fill(Tokens.Palette.borderStrong.color)
                Capsule().fill(Tokens.Palette.textSecondary.color).frame(width: 48 * CGFloat(tokens) / CGFloat(limit))
            }
            .frame(width: 48, height: 4)
            Text("\(NumberText.compact(tokens)) of \(NumberText.compact(limit))").font(Typeface.subDigits)
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
    }
}

struct MilestoneRow: View {
    let milestone: MilestoneSketch
    let isLast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Tokens.Space.s3) {
            Text(milestone.clock).font(Typeface.monoSmall).foregroundStyle(Tokens.Palette.textSecondary.color)
                .frame(width: 38, alignment: .leading)
            VStack(spacing: 0) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
                    .frame(width: 16, height: 16)
                if !isLast {
                    Rectangle().fill(Tokens.Palette.borderStrong.color).frame(width: 1, height: 8)
                }
            }
            Text(milestone.text).font(Typeface.callout).foregroundStyle(Tokens.Palette.textPrimary.color).lineLimit(1)
                .padding(.top, 1)
        }
    }

    var symbol: String {
        switch milestone.kind {
        case "prompt": return "text.bubble"
        case "plan": return "list.bullet"
        case "edit": return "pencil"
        case "check-pass": return "checkmark.circle.fill"
        case "check-fail": return "xmark.circle.fill"
        case "check-run": return "circle.dotted"
        default: return "circle"
        }
    }

    var color: Color {
        switch milestone.kind {
        case "check-pass": return Tokens.Palette.statusReady.color
        case "check-fail": return Tokens.Palette.statusFailed.color
        case "check-run": return Tokens.Palette.statusWorking.color
        default: return Tokens.Palette.textSecondary.color
        }
    }
}

public struct MockEmptyState: View {
    public enum Kind: CaseIterable {
        case noDaemon, noAgents, noMatch, firstRun
    }

    let kind: Kind

    public init(kind: Kind) {
        self.kind = kind
    }

    public var body: some View {
        VStack(spacing: Tokens.Space.s3) {
            Image(systemName: symbol).font(.system(size: 36, weight: .light)).foregroundStyle(Tokens.Palette.textSecondary.color)
                .padding(.bottom, 4)
            Text(title).font(Typeface.title).foregroundStyle(Tokens.Palette.textPrimary.color)
            Text(message).font(Typeface.body).foregroundStyle(Tokens.Palette.textSecondary.color)
                .multilineTextAlignment(.center).frame(maxWidth: 360)
            if let command {
                HStack(spacing: 8) {
                    Text(command).font(Typeface.mono).foregroundStyle(Tokens.Palette.textPrimary.color)
                    Image(systemName: "doc.on.doc").font(.system(size: 11)).foregroundStyle(Tokens.Palette.textSecondary.color)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Tokens.Palette.bgSunken.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.input))
                .overlay { RoundedRectangle(cornerRadius: Tokens.Radius.input).strokeBorder(Tokens.Palette.borderSubtle.color) }
            }
            HStack(spacing: Tokens.Space.s3) {
                ForEach(buttons, id: \.self) { title in MockButton(title: title, prominent: title == buttons.first) }
            }
            .padding(.top, 4)
        }
        .padding(Tokens.Space.s7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Tokens.Palette.bgWindow.color)
    }

    var symbol: String {
        switch kind {
        case .noDaemon: return "bolt.horizontal.circle"
        case .noAgents: return "square.stack"
        case .noMatch: return "line.3.horizontal.decrease.circle"
        case .firstRun: return "sparkles.rectangle.stack"
        }
    }

    var title: String {
        switch kind {
        case .noDaemon: return "No daemon on this Mac"
        case .noAgents: return "No agents yet"
        case .noMatch: return "No agent matches “billing”"
        case .firstRun: return "Welcome to the fleet"
        }
    }

    var message: String {
        switch kind {
        case .noDaemon: return "The app reads agents from orchard. Start it, and the fleet shows here at once."
        case .noAgents: return "orchard runs. Start Claude Code, Codex, Hermes or any agent, and it shows here within 1 second."
        case .noMatch: return "The filter hides 23 agents. Other repos or devices can hold the agent."
        case .firstRun: return "orchard found 14 agents. Hooks are not installed, so states have medium confidence at most."
        }
    }

    var command: String? {
        switch kind {
        case .noDaemon: return "orchard --foreground"
        case .firstRun: return "orchctl hooks print"
        default: return nil
        }
    }

    var buttons: [String] {
        switch kind {
        case .noDaemon: return ["Retry Now", "Open Setup Guide"]
        case .noAgents: return ["Open Setup Guide"]
        case .noMatch: return ["Clear Filter", "Search All Agents"]
        case .firstRun: return ["Show the Fleet", "How to Install Hooks"]
        }
    }
}
