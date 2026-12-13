// Small views that several parts of the window share: the state glyph, the age text, the section header.
import OrchCore
import SwiftUI

/// The glyph of a state: its shape and its color. The word of the state is always next to it or in its label.
struct StateGlyph: View {
    let state: AgentState
    var size: CGFloat = Tokens.Size.glyphCard

    /// The share of the glyph box that the symbol fills. Reason: SF Symbols need a margin inside a square box.
    private static let fill: CGFloat = 0.82

    var body: some View {
        let style = StateStyle(state)
        Image(systemName: style.symbol)
            .font(.system(size: size * StateGlyph.fill, weight: .semibold))
            .foregroundStyle(style.color.color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The age of a state as text, for example "12m". Only this view reads the clock: each second for a young age,
/// each 10 s for an older one.
struct AgeText: View {
    let sinceMs: Int64?
    let clock: FleetClock

    var body: some View {
        Text(Format.age(sinceMs: sinceMs, nowMs: clock.ageNowMs(since: sinceMs)) ?? "")
            .font(Typeface.subDigits)
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .lineLimit(1)
            .fixedSize()
    }
}

/// The mark of old data: the `wifi.slash` symbol and "as of HH:MM".
struct StaleMark: View {
    let asOfMs: Int64?
    let clock: FleetClock

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            Image(systemName: "wifi.slash")
                .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                .accessibilityHidden(true)
            Text(StaleMark.text(asOfMs: asOfMs, timeZone: clock.timeZone))
                .font(Typeface.subDigits)
                .lineLimit(1)
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .fixedSize()
    }

    /// "as of 16:20", or "not live" when the time of the last data is not known.
    nonisolated static func text(asOfMs: Int64?, timeZone: TimeZone) -> String {
        guard let asOfMs else { return "not live" }
        return "as of \(Format.clock(ms: asOfMs, timeZone: timeZone))"
    }
}

/// The header of a section of the fleet: the title and the count. A section that collapses also has a chevron.
struct SectionHeader: View {
    let title: String
    let count: Int
    /// `nil` for a section that does not collapse.
    var isExpanded: Binding<Bool>?

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            if let isExpanded {
                Button {
                    isExpanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: Tokens.Space.s3) {
                        Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                            .foregroundStyle(Tokens.Palette.textTertiary.color)
                            .frame(width: Tokens.Space.s4)
                        label
                    }
                    .frame(minHeight: Tokens.Size.clickTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title), \(count) \(count == 1 ? "agent" : "agents")")
                .accessibilityValue(isExpanded.wrappedValue ? "expanded" : "collapsed")
                .accessibilityHint(isExpanded.wrappedValue ? "Collapses the section" : "Expands the section")
            } else {
                label
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(title), \(count) \(count == 1 ? "agent" : "agents")")
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
        }
        .frame(height: Tokens.Size.sectionHeaderHeight)
    }

    private var label: some View {
        HStack(spacing: Tokens.Space.s3) {
            Text(title)
                .font(Typeface.subStrong)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
            Text("\(count)")
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
    }
}

/// A command in a monospaced chip, for example `orchard`. The user can select and copy the text.
struct CommandChip: View {
    let command: String

    var body: some View {
        HStack(spacing: Tokens.Space.s2) {
            Text(command)
                .font(Typeface.mono)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .textSelection(.enabled)
                .accessibilityLabel("Command: \(command)")
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: Tokens.TypeSize.sub))
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .frame(width: Tokens.Size.clickTarget, height: Tokens.Size.clickTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy the command")
            .accessibilityLabel("Copy the command")
        }
        .padding(.leading, Tokens.Space.s3)
        .background(Tokens.Palette.bgSunken.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.chip)
                .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        )
    }
}

/// A hairline in the color `border.subtle`.
struct Hairline: View {
    var vertical = false

    var body: some View {
        Rectangle()
            .fill(Tokens.Palette.borderSubtle.color)
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .accessibilityHidden(true)
    }
}
