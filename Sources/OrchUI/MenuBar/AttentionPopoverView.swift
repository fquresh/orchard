// The popover of the menu bar item: the Needs Attention list with Approve, Deny and Open.
import AppKit
import SwiftUI

/// The fixed sizes of the popover.
nonisolated enum PopoverMetrics {
    /// The width of the popover. Reason: a request line of about 45 characters fits in the row.
    static let width: CGFloat = 380
    /// The height of a row. The row never changes its height, so the list needs no layout pass for its size.
    static let rowHeight: CGFloat = 84
    /// The gap between rows.
    static let rowGap: CGFloat = Tokens.Space.s3
    /// The height of the header.
    static let headerHeight: CGFloat = 36
    /// The height of the footer with the key hints.
    static let footerHeight: CGFloat = 32
    /// The largest height of the list. Reason: about 5 rows, so a tall queue scrolls and the popover stays on a small display.
    static let maxListHeight: CGFloat = 480
    /// The height of the list with no row.
    static let emptyHeight: CGFloat = 112
    /// The height of the title line and of the request line in a row. They match rows 1 and 3 of a card.
    static let titleLineHeight: CGFloat = 18
    static let requestLineHeight: CGFloat = 16
    static let chipHeight: CGFloat = 16
    static let chipRadius: CGFloat = 4
    static let chipPadding: CGFloat = 5
    static let chipFontSize: CGFloat = 9
    static let emptyGlyph: CGFloat = 28

    /// The height of the whole popover for a count of rows.
    static func height(rows: Int) -> CGFloat {
        let list = rows == 0
            ? emptyHeight
            : min(maxListHeight, CGFloat(rows) * rowHeight + CGFloat(rows - 1) * rowGap + 2 * Tokens.Space.s4)
        return headerHeight + list + footerHeight
    }
}

/// The content of the popover.
public struct AttentionPopoverView: View {
    @AppStorage(OrchardTheme.key) private var theme = OrchardTheme.orchard
    let model: AttentionQueueModel
    let now: Date?
    let openFleet: (() -> Void)?

    /// Creates the view. `now` fixes the clock for a snapshot; `nil` follows the real clock.
    /// `openFleet` shows the fleet window; with `nil` the footer has no such button.
    public init(model: AttentionQueueModel, now: Date? = nil, openFleet: (() -> Void)? = nil) {
        self.model = model
        self.now = now
        self.openFleet = openFleet
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.rows.isEmpty {
                emptyState
            } else if let now {
                list(now: now)
            } else {
                // The ages change only while the popover is open. One tick each 15 s keeps "4m" true.
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    list(now: context.date)
                }
            }
            Divider()
            footer
        }
        .frame(width: PopoverMetrics.width, height: PopoverMetrics.height(rows: model.rows.count))
        .preferredColorScheme(theme == .light ? .light : .dark)
        .tint(theme == .orchard ? Tokens.Palette.accentSelection.color : .accentColor)
        .background(Tokens.Palette.bgWindow.color)
        .id(theme)
    }

    private var header: some View {
        HStack(spacing: Tokens.Space.s3) {
            Text("Needs Attention")
                .font(Typeface.headline)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Spacer(minLength: Tokens.Space.s3)
            Text(summary)
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .accessibilityLabel(summary)
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: PopoverMetrics.headerHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// "2 need you · 1 failed", or "All clear".
    private var summary: String {
        let tally = model.tally
        var parts: [String] = []
        if tally.needsYou > 0 { parts.append("\(tally.needsYou) need you") }
        if tally.failed > 0 { parts.append("\(tally.failed) failed") }
        if tally.suspect > 0 { parts.append("\(tally.suspect) suspect") }
        return parts.isEmpty ? "All clear" : parts.joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: Tokens.Space.s2) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: PopoverMetrics.emptyGlyph))
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .accessibilityHidden(true)
            Text("All clear")
                .font(Typeface.headline)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Text("No agent needs you.")
                .font(Typeface.callout)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func list(now: Date) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: PopoverMetrics.rowGap) {
                    ForEach(model.rows) { entry in
                        AttentionRow(
                            entry: entry, now: now, isSelected: entry.id == model.selectedID,
                            isBusy: model.busy.contains(entry.id), failure: model.failures[entry.id],
                            onSelect: { model.select(entry.id) },
                            onCommand: { model.run($0, on: entry) })
                            .id(entry.id)
                    }
                }
                .padding(Tokens.Space.s4)
            }
            .scrollIndicators(.automatic)
            .onChange(of: model.selectedID) { _, id in
                guard let id else { return }
                proxy.scrollTo(id)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: Tokens.Space.s3) {
            Text("↑↓ select   ⏎ open   A approve   D deny   esc close")
                .font(Typeface.micro)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            if let openFleet {
                Button("Open Fleet", action: openFleet)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .focusable(false)
                    .help("Show the fleet window")
            }
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: PopoverMetrics.footerHeight)
    }
}

/// One row: the state glyph, the agent, the harness chip, the age, the request and the buttons.
struct AttentionRow: View {
    let entry: AttentionEntry
    let now: Date
    let isSelected: Bool
    let isBusy: Bool
    let failure: String?
    let onSelect: () -> Void
    let onCommand: (AttentionCommand) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var hue: ColorToken {
        switch entry.reason {
        case .failure: return Tokens.Palette.statusFailed
        case .suspect: return Tokens.Palette.statusSuspect
        default: return Tokens.Palette.statusNeeds
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s2) {
            titleLine
            requestLine
            buttonLine
        }
        .padding(.horizontal, Tokens.Space.s4)
        .padding(.vertical, Tokens.Space.s3)
        .frame(height: PopoverMetrics.rowHeight, alignment: .topLeading)
        .background { rowBackground }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: Tokens.Radius.bar)
                .fill(hue.color)
                .frame(width: Tokens.Size.attentionBarWidth)
                .padding(.vertical, Tokens.Space.s3)
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(Tokens.Palette.accentSelection.color, lineWidth: Tokens.Size.selectionOutline)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AttentionText.spokenRow(entry, now: now))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var rowBackground: some View {
        let tint = colorScheme == .dark ? Tokens.Tint.dark : Tokens.Tint.light
        return ZStack {
            RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(Tokens.Palette.bgRaised.color)
            RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(hue.color.opacity(tint))
        }
    }

    private var titleLine: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: AttentionText.symbol(entry.reason))
                .font(.system(size: Tokens.Size.glyphCard))
                .foregroundStyle(hue.color)
                .frame(width: Tokens.Size.glyphCard)
                .accessibilityHidden(true)
            Text(Format.display(entry.agentName, limit: 80))
                .font(Typeface.headline)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .lineLimit(1)
                .truncationMode(.tail)
            PopoverHarnessChip(harness: entry.harness)
            Spacer(minLength: Tokens.Space.s3)
            Text(AttentionText.age(entry, now: now))
                .font(Typeface.subDigits)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(1)
        }
        .frame(height: PopoverMetrics.titleLineHeight)
    }

    private var requestLine: some View {
        HStack(spacing: Tokens.Space.s2) {
            if let failure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.statusFailed.color)
                Text(failure)
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.statusFailed.color)
                    .lineLimit(1)
            } else {
                Text(AttentionText.reasonWord(entry.reason))
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
                    .fixedSize()
                Text(AttentionText.detailLine(entry))
                    .font(entry.reason == .permission ? Typeface.mono : Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(AttentionText.detailLine(entry))
            }
        }
        .frame(height: PopoverMetrics.requestLineHeight, alignment: .leading)
        .padding(.leading, Tokens.Size.glyphCard + Tokens.Space.s3)
    }

    private var buttonLine: some View {
        HStack(spacing: Tokens.Space.s3) {
            if entry.canDecide {
                Button("Approve") { onCommand(.approve) }
                    .buttonStyle(.borderedProminent)
                    // A popover of a menu bar item is seldom the key window, and AppKit then draws a prominent button gray.
                    // Approve is the primary action of the row in each state, as on the fleet cards.
                    .environment(\.controlActiveState, .key)
                    .help("Approve (A)")
                Button("Deny") { onCommand(.deny) }
                    .buttonStyle(.bordered)
                    .help("Deny (D)")
            }
            Button("Open") { onCommand(.open) }
                .buttonStyle(.bordered)
                .help("Open the agent (Return)")
        }
        .controlSize(.small)
        .focusable(false)
        .disabled(isBusy)
        .frame(height: Tokens.Size.clickTarget, alignment: .leading)
        .padding(.leading, Tokens.Size.glyphCard + Tokens.Space.s3)
    }
}

struct PopoverHarnessChip: View {
    let harness: String

    var body: some View {
        Group {
            if let label = AttentionText.harnessChip(harness) {
                Text(label).font(.system(size: PopoverMetrics.chipFontSize, weight: .semibold, design: .monospaced))
            } else if harness.isEmpty {
                Image(systemName: "terminal").font(.system(size: PopoverMetrics.chipFontSize, weight: .semibold))
            } else {
                Text(Format.display(harness, limit: 12))
                    .font(.system(size: PopoverMetrics.chipFontSize, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Tokens.Palette.textSecondary.color)
        .padding(.horizontal, PopoverMetrics.chipPadding)
        .frame(height: PopoverMetrics.chipHeight)
        .background(Tokens.Palette.bgHover.color, in: RoundedRectangle(cornerRadius: PopoverMetrics.chipRadius))
        .overlay(RoundedRectangle(cornerRadius: PopoverMetrics.chipRadius).strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1))
        .help(harness.isEmpty ? "Process" : harness)
        .accessibilityHidden(true)
    }
}

/// An `NSHostingView` that takes the keys of the popover. The arrows, Return, Escape, A and D go to the model.
final class PopoverHostingView<Content: View>: NSHostingView<Content> {
    var model: AttentionQueueModel?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        if flags.isEmpty, let model,
            let key = PopoverKey(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers),
            model.handle(key)
        {
            return
        }
        super.keyDown(with: event)
    }
}
