// The small progress views of a card and of the inspector.
// Each one has no own VoiceOver element on a card: the card label says the same in words.
import OrchCore
import SwiftUI

/// The harness chip (rule C3): 2 or 3 capitals in SF Mono 9, or the `terminal` symbol for a plain process.
struct HarnessChip: View {
    let harness: HarnessStyle

    var body: some View {
        Group {
            if let symbol = harness.symbol {
                Image(systemName: symbol)
                    .font(.system(size: Tokens.TypeSize.chip, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
            } else {
                Text(harness.chip).font(Typeface.chip)
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .padding(.horizontal, HarnessChip.padding)
        .frame(height: Tokens.Size.chipHeight)
        .background(Tokens.Palette.bgHover.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.harnessChip))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.harnessChip)
                .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        }
        .fixedSize()
        .help(harness.name)
        .accessibilityLabel(harness.name)
    }

    /// The side padding of the chip.
    static let padding: CGFloat = 5
}

/// The plan bar (rule C1): a capsule track with a fill, and "4/7" beside it.
struct PlanBar: View {
    let done: Int
    let total: Int
    var size = Tokens.Size.planBar

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            PlanTrack(fraction: total > 0 ? Double(done) / Double(total) : 0, isComplete: total > 0 && done >= total, size: size)
            Text("\(done)/\(total)")
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plan \(done) of \(total)")
    }
}

/// The track and the fill of a plan bar or a context meter.
struct PlanTrack: View {
    let fraction: Double
    var isComplete = false
    var size = Tokens.Size.planBar
    /// The fill color. `nil` gives `text.secondary`, or `status.ready` for a complete plan.
    var fill: Color?

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = min(1, max(0, fraction))
        ZStack(alignment: .leading) {
            // Increase Contrast: the track becomes `text.tertiary`.
            Capsule().fill(contrast == .increased ? Tokens.Palette.textTertiary.color : Tokens.Palette.borderStrong.color)
            Capsule()
                .fill(fill ?? (isComplete ? Tokens.Palette.statusReady.color : Tokens.Palette.textSecondary.color))
                // A started plan shows at least a dot, so 1 of 12 is not an empty track.
                .frame(width: clamped > 0 ? max(size.height, size.width * clamped) : 0)
        }
        .frame(width: size.width, height: size.height)
        .animation(reduceMotion ? nil : .easeOut(duration: Motion.planFill), value: clamped)
        .accessibilityHidden(true)
    }
}

/// The last check (rule C2): the symbol in the check color, "tests passed", and the age.
struct CheckChip: View {
    let check: CheckDigest
    let clock: FleetClock

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            Image(systemName: check.symbol)
                .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                .foregroundStyle(CheckChip.color(check.status))
            Text("\(check.kind) \(check.word)")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
            if let at = check.atMs {
                AgeText(sinceMs: at, clock: clock)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .help(check.command)
        .accessibilityHidden(true)
    }

    /// The color of a check status: passed in `status.ready`, failed in `status.failed`, running in `status.working`.
    static func color(_ status: CheckStatus) -> Color {
        switch status {
        case .running: return Tokens.Palette.statusWorking.color
        case .passed: return Tokens.Palette.statusReady.color
        case .failed: return Tokens.Palette.statusFailed.color
        case .unrecognized: return Tokens.Palette.textTertiary.color
        }
    }
}

enum Motion {
    /// The state word and glyph crossfade.
    static let stateChange = 0.15
    /// The plan bar fill.
    static let planFill = 0.25
    /// A count change.
    static let count = 0.2
    /// The hover fill.
    static let hover = 0.08
    /// A card that moves to another section.
    static let move = 0.25
    /// a column travels up to 560 pt, so it takes the upper half of that range.
    static let panel = 0.22
    /// The border highlight of a card that enters Needs Attention.
    static let highlight = 0.6
}
