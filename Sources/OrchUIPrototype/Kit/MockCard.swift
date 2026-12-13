// It reads the tokens of OrchUI, so the mockup and the product share one palette.
import OrchCore
import OrchUI
import SwiftUI

/// Tokens that the design adds to `OrchUI/Tokens/Tokens.swift`.
public enum ProtoTokens {
    /// The card height. Reason: 5 rows (16, 18, 16, 16, 22) with 4 gaps of 6 and a padding of 12 on each side.
    public static let cardHeight: CGFloat = 136
    /// Card width: smallest and largest.
    public static let cardMin: CGFloat = 300
    public static let cardMax: CGFloat = 420
    /// The height of the plan bar. Reason: visible at a glance, thinner than a 11 pt line.
    public static let planBarHeight: CGFloat = 4
    /// The width of the plan bar on a card. Reason: 7 steps keep 8 pt each.
    public static let planBarWidth: CGFloat = 64
    /// Chip: height and corner radius.
    public static let chipHeight: CGFloat = 16
    public static let chipRadius: CGFloat = 4
    /// The mock sidebar background. The real sidebar uses the system Liquid Glass; this value only looks near it.
    public static let sidebar = ColorToken("mock.sidebar", dark: 0x252527, light: 0xEDEDEF)
    /// The mock toolbar background, near the glass toolbar over `bg.window`.
    public static let toolbar = ColorToken("mock.toolbar", dark: 0x232324, light: 0xF6F6F7)
}

/// The harness chip: 2 or 3 capitals in SF Mono, or the terminal symbol for a plain process.
struct HarnessChip: View {
    let harness: HarnessSketch

    var body: some View {
        Group {
            if let symbol = harness.symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
            } else {
                Text(harness.chip).font(.system(size: 9, weight: .semibold, design: .monospaced))
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .padding(.horizontal, 5)
        .frame(height: ProtoTokens.chipHeight)
        .background(Tokens.Palette.bgHover.color, in: RoundedRectangle(cornerRadius: ProtoTokens.chipRadius))
        .overlay { RoundedRectangle(cornerRadius: ProtoTokens.chipRadius).strokeBorder(Tokens.Palette.borderSubtle.color) }
        .help(harness.name)
        .accessibilityLabel(harness.name)
    }
}

/// The state glyph with its status color.
struct Glyph: View {
    let state: AgentState
    var size: CGFloat = Tokens.Size.glyphCard

    var body: some View {
        let style = StateStyle(state)
        Image(systemName: style.symbol)
            .font(.system(size: size * 0.8, weight: .semibold))
            .foregroundStyle(style.color.color)
            .frame(width: size, height: size)
    }
}

/// The plan bar: a track and a fill, with "4/7" beside it.
struct PlanBar: View {
    let done: Int
    let total: Int
    var width: CGFloat = ProtoTokens.planBarWidth

    var body: some View {
        HStack(spacing: Tokens.Space.s2 + 2) {
            ZStack(alignment: .leading) {
                Capsule().fill(Tokens.Palette.borderStrong.color)
                Capsule()
                    .fill(done == total ? Tokens.Palette.statusReady.color : Tokens.Palette.textSecondary.color)
                    .frame(width: total > 0 ? width * CGFloat(done) / CGFloat(total) : 0)
            }
            .frame(width: width, height: ProtoTokens.planBarHeight)
            Text("\(done)/\(total)")
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plan: \(done) of \(total) steps done")
    }
}

/// The last check: a symbol in the status color, the kind and the age.
struct CheckChip: View {
    let check: CheckSketch

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color)
            Text("\(check.kind) \(word)")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
            Text(NumberText.age(seconds: check.ageSeconds))
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .lineLimit(1)
        .fixedSize()
    }

    var symbol: String {
        switch check.result {
        case .running: return "circle.dotted"
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    var word: String {
        switch check.result {
        case .running: return "running"
        case .passed: return "passed"
        case .failed: return "failed"
        }
    }

    var color: Color {
        switch check.result {
        case .running: return Tokens.Palette.statusWorking.color
        case .passed: return Tokens.Palette.statusReady.color
        case .failed: return Tokens.Palette.statusFailed.color
        }
    }
}

/// The proposed card.
public struct MockCard: View {
    let agent: MockAgent
    var isSelected = false
    var isHovered = false
    var showsDevice = true
    @Environment(\.colorScheme) private var scheme

    public init(agent: MockAgent, isSelected: Bool = false, isHovered: Bool = false, showsDevice: Bool = true) {
        self.agent = agent
        self.isSelected = isSelected
        self.isHovered = isHovered
        self.showsDevice = showsDevice
    }

    var style: StateStyle { StateStyle(agent.state) }

    public var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(style.isSalient ? style.color.color : .clear)
                .frame(width: Tokens.Size.attentionBarWidth)
            VStack(alignment: .leading, spacing: 6) {
                stateRow
                titleRow
                detailRow
                if style.isSalient { placeRow } else { progressRow }
                if style.isSalient { actionRow } else { placeRow }
            }
            .padding(.leading, Tokens.Space.s4 - Tokens.Size.attentionBarWidth)
            .padding([.trailing, .vertical], Tokens.Space.s4)
            .opacity(agent.isStale ? Tokens.staleOpacity : 1)
        }
        .frame(height: ProtoTokens.cardHeight)
        .background {
            ZStack {
                (isHovered ? Tokens.Palette.bgHover : Tokens.Palette.bgRaised).color
                if style.isSalient { style.color.color.opacity(scheme == .dark ? Tokens.Tint.dark : Tokens.Tint.light) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(
                    isSelected ? Tokens.Palette.accentSelection.color : Tokens.Palette.borderSubtle.color,
                    lineWidth: isSelected ? Tokens.Size.selectionOutline : 1)
        }
    }

    private var stateRow: some View {
        HStack(spacing: Tokens.Space.s2) {
            Glyph(state: agent.state)
            Text(style.label + (agent.lowConfidence ? "?" : ""))
                .font(Typeface.subStrong)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            if let sub = agent.substate {
                Text(sub).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Spacer(minLength: Tokens.Space.s3)
            if agent.isStale {
                Image(systemName: "wifi.slash").font(.system(size: 10, weight: .semibold))
                Text("as of 16:20").font(Typeface.subDigits)
            } else {
                Text(NumberText.age(seconds: agent.ageSeconds)).font(Typeface.subDigits)
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .lineLimit(1)
        .frame(height: 16)
    }

    private var titleRow: some View {
        HStack(spacing: Tokens.Space.s3) {
            Text(agent.title)
                .font(agent.state == .idle || agent.state == .ended ? Typeface.body : Typeface.headline)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(1)
            if agent.isUnread {
                Circle().fill(Tokens.Palette.accentSelection.color).frame(width: 6, height: 6)
                    .accessibilityLabel("not seen")
            }
            Spacer(minLength: Tokens.Space.s2)
            HarnessChip(harness: agent.harness)
        }
        .frame(height: 18)
    }

    /// Row 3: the request of an attention card, the current step of a working card, or the last update.
    private var detailRow: some View {
        HStack(spacing: Tokens.Space.s2) {
            if let request = agent.request {
                Text(request)
                    .font(request.hasPrefix("Bash:") ? Typeface.mono : Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
            } else if let step = agent.progress.step, agent.state == .working || agent.state == .needsInput {
                Text(step).font(Typeface.callout).foregroundStyle(Tokens.Palette.textPrimary.color)
                if let age = agent.progress.stepAgeSeconds {
                    Text("· \(NumberText.age(seconds: age))").font(Typeface.subDigits)
                        .foregroundStyle(Tokens.Palette.textSecondary.color).fixedSize()
                }
            } else {
                Text(agent.progress.update ?? agent.progress.step ?? "No activity")
                    .font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(height: 16)
    }

    /// Row 4 of a calm card: the plan bar and the last check. With no plan: the counts.
    private var progressRow: some View {
        HStack(spacing: Tokens.Space.s4) {
            if agent.progress.planTotal > 0 {
                PlanBar(done: agent.progress.planDone, total: agent.progress.planTotal)
            } else if agent.progress.toolCalls > 0 || !agent.progress.filesTouched.isEmpty {
                Text(counts).font(Typeface.subDigits).foregroundStyle(Tokens.Palette.textSecondary.color)
            } else if let update = agent.progress.update, agent.progress.step != nil {
                Text(update).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color)
            } else {
                Text("No plan").font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Spacer(minLength: 0)
            if let check = agent.progress.check { CheckChip(check: check) }
        }
        .lineLimit(1)
        .frame(height: 16)
    }

    private var counts: String {
        let calls = agent.progress.toolCalls
        let files = agent.progress.filesTouched.count
        return "\(calls) tool calls · \(files) \(files == 1 ? "file" : "files")"
    }

    /// The repo and branch (or the folder), the device when the fleet has more than one, and the context share.
    private var placeRow: some View {
        HStack(spacing: Tokens.Space.s2) {
            Image(systemName: agent.repo == nil ? "folder" : "arrow.triangle.branch")
                .font(.system(size: 10))
            Text(agent.repo.map { "\($0) › \(agent.branch ?? "detached")" } ?? "~/\(agent.folder)")
                .font(Typeface.sub)
                .truncationMode(.middle)
            Spacer(minLength: Tokens.Space.s3)
            if showsDevice {
                Text(agent.device).font(Typeface.sub)
            }
            if let tokens = agent.progress.contextTokens {
                Text("ctx \(NumberText.context(tokens: tokens, limit: agent.progress.contextLimit))")
                    .font(Typeface.subDigits)
                    .fixedSize()
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .lineLimit(1)
        .frame(height: 16)
    }

    private var actionRow: some View {
        HStack(spacing: Tokens.Space.s3) {
            switch agent.state {
            case .needsInput where agent.substate == "question":
                MockButton(title: "Reply", prominent: true)
                MockButton(title: "Open")
            case .needsInput:
                MockButton(title: "Approve", prominent: true, key: "A")
                MockButton(title: "Deny", key: "D")
                MockButton(title: "Open")
            case .failed:
                MockButton(title: "Retry", prominent: true)
                MockButton(title: "Open")
            default:
                MockButton(title: "Interrupt")
                MockButton(title: "Not Stuck")
                MockButton(title: "Open")
            }
            Spacer(minLength: 0)
        }
        .frame(height: 22)
    }
}

/// A small push button as AppKit draws it, for the off-screen mockups. The product uses `.controlSize(.small)`.
struct MockButton: View {
    let title: String
    var prominent = false
    var key: String?

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 11, weight: prominent ? .semibold : .regular))
            if let key {
                Text(key).font(.system(size: 9, weight: .medium, design: .monospaced))
                    .opacity(0.7)
            }
        }
        .foregroundStyle(prominent ? Color.white : Tokens.Palette.textPrimary.color)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(
            prominent ? Color(nsColor: .controlAccentColor) : Tokens.Palette.bgHover.color,
            in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            if !prominent { RoundedRectangle(cornerRadius: 6).strokeBorder(Tokens.Palette.borderStrong.color) }
        }
    }
}
