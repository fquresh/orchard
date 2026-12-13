// The command palette view: a search field, a list of rows and a hint line, on the one custom glass of the app.
// Raycast and Linear set the style: one field, one list, the keyboard does everything.
import SwiftUI

/// The sizes of the palette.
nonisolated enum PaletteMetrics {
    /// The width of the panel. Reason: 640 pt holds a title of 40 characters and the state word, and fits the
    /// smallest window (760 pt) with a margin of 60 pt on each side.
    static let width: CGFloat = 640
    /// The height of the search field row.
    static let fieldHeight: CGFloat = 52
    /// The height of one result row. It is the same for each row, so the list height is known.
    static let rowHeight: CGFloat = 44
    /// The height of a section header row.
    static let headerHeight: CGFloat = 28
    /// The count of rows that the list shows before it scrolls.
    static let visibleRows: CGFloat = 8
    /// The height of the hint line.
    static let hintHeight: CGFloat = 32
    /// The corner radius of the panel.
    static let radius: CGFloat = 16
    /// The corner radius of a row. Concentric with the panel: 16 minus the inset of 8.
    static let rowRadius: CGFloat = 8
    /// The space between the top of the window and the panel.
    static let topInset: CGFloat = 96
}

/// The command palette.
///
/// The view has no logic: keys go to `PaletteModel`, and the model gives the rows. `onClose` runs when the
/// model says that the palette closes (Return on a command, Escape at the root).
public struct PaletteView: View {
    let model: PaletteModel
    let onClose: () -> Void

    /// `true` draws the plain surface of "Reduce Transparency" even when the system setting is off.
    /// A picture that a process draws off screen has no glass (the window server makes it), so the snapshot tests use it.
    let forceOpaque: Bool

    @FocusState private var isFieldFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency

    private var reduceTransparency: Bool { forceOpaque || systemReduceTransparency }

    /// Creates the view for a model.
    public init(model: PaletteModel, onClose: @escaping () -> Void) {
        self.init(model: model, forceOpaque: false, onClose: onClose)
    }

    init(model: PaletteModel, forceOpaque: Bool, onClose: @escaping () -> Void) {
        self.model = model
        self.forceOpaque = forceOpaque
        self.onClose = onClose
    }

    public var body: some View {
        let _ = FleetTrace.body("PaletteView")
        VStack(spacing: 0) {
            field
            PaletteDivider()
            list
            PaletteDivider()
            hintLine
        }
        .frame(width: PaletteMetrics.width)
        .background { panelBackground }
        .clipShape(RoundedRectangle(cornerRadius: PaletteMetrics.radius, style: .continuous))
        .modifier(PanelGlass(reduceTransparency: reduceTransparency))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command palette")
        .onAppear { isFieldFocused = true }
    }

    @ViewBuilder private var panelBackground: some View {
        if reduceTransparency { Tokens.Palette.bgRaised.color }
    }

    // MARK: Field

    private var field: some View {
        @Bindable var model = model
        return HStack(spacing: Tokens.Space.s3) {
            Image(systemName: "magnifyingglass")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: Tokens.TypeSize.title))
                .foregroundStyle(Tokens.Palette.textSecondary.color)
            TextField(model.placeholder, text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: Tokens.TypeSize.title))
                .foregroundStyle(Tokens.Palette.textPrimary.color)
                .focused($isFieldFocused)
                .onSubmit { finish(model.activate()) }
                .onKeyPress(.upArrow) { model.moveSelection(by: -1); return .handled }
                .onKeyPress(.downArrow) { model.moveSelection(by: 1); return .handled }
                .onKeyPress(.escape) { finish(model.cancel()); return .handled }
                .onKeyPress(phases: .down) { press in
                    // Control-N, Control-P, Control-J and Control-K move the selection, as in Raycast and in a shell.
                    guard press.modifiers == .control else { return .ignored }
                    switch press.characters {
                    case "n", "j": model.moveSelection(by: 1)
                    case "p", "k": model.moveSelection(by: -1)
                    default: return .ignored
                    }
                    return .handled
                }
                .accessibilityLabel("Search")
        }
        .padding(.horizontal, Tokens.Space.s5)
        .frame(height: PaletteMetrics.fieldHeight)
    }

    private func finish(_ outcome: PaletteOutcome) {
        if outcome == .close { onClose() }
    }

    // MARK: List

    private var listHeight: CGFloat {
        let rows = CGFloat(min(model.rows.count, Int(PaletteMetrics.visibleRows)))
        let headers: CGFloat = model.showsSectionHeaders ? PaletteMetrics.headerHeight * 2 : 0
        return max(PaletteMetrics.rowHeight, rows * PaletteMetrics.rowHeight + headers)
    }

    @ViewBuilder private var list: some View {
        if model.rows.isEmpty {
            Text(model.emptyMessage)
                .font(Typeface.callout)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                .frame(maxWidth: .infinity)
                .frame(height: PaletteMetrics.rowHeight * 2)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                            if model.showsSectionHeaders, isFirstOfSection(index) {
                                PaletteSectionHeader(title: model.section(of: row).rawValue)
                            }
                            PaletteRowView(row: row, isSelected: index == model.selectedIndex)
                                .onTapGesture {
                                    model.select(index: index)
                                    finish(model.activate())
                                }
                        }
                    }
                    .padding(.horizontal, Tokens.Space.s3)
                    .padding(.vertical, Tokens.Space.s2)
                }
                .scrollIndicators(.automatic)
                .frame(height: listHeight + Tokens.Space.s3)
                .onChange(of: model.selectedIndex) { _, new in
                    if model.rows.indices.contains(new) { proxy.scrollTo(model.rows[new].id) }
                }
                .onChange(of: model.query) { _, _ in
                    if let first = model.rows.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }

    private func isFirstOfSection(_ index: Int) -> Bool {
        index == 0 || model.section(of: model.rows[index]) != model.section(of: model.rows[index - 1])
    }

    // MARK: Hint line

    private var hintLine: some View {
        HStack(spacing: Tokens.Space.s4) {
            ForEach(model.hints) { hint in
                HStack(spacing: Tokens.Space.s2) {
                    KeyChip(text: hint.keys)
                    Text(hint.label)
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
            }
            Spacer(minLength: 0)
            if !model.query.isEmpty, !model.rows.isEmpty {
                Text(model.rows.count == 1 ? "1 result" : "\(model.rows.count) results")
                    .font(Typeface.subDigits)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
        }
        .padding(.horizontal, Tokens.Space.s5)
        .frame(height: PaletteMetrics.hintHeight)
    }
}

/// A 1 pt line in `border.subtle`. The system divider is white on glass, so the palette draws its own.
private struct PaletteDivider: View {
    var body: some View {
        Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(height: 1)
    }
}

/// The glass of the panel, or a plain border when the user asks for less transparency.
private struct PanelGlass: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.overlay {
                RoundedRectangle(cornerRadius: PaletteMetrics.radius, style: .continuous)
                    .strokeBorder(Tokens.Palette.borderStrong.color, lineWidth: 1)
            }
        } else {
            content.glassEffect(.regular, in: .rect(cornerRadius: PaletteMetrics.radius))
        }
    }
}

/// A key glyph in a small rounded box.
private struct KeyChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Typeface.micro.weight(.semibold))
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .padding(.horizontal, Tokens.Space.s2 + Tokens.Space.s1)
            .frame(minWidth: 20, minHeight: 18)
            .background(
                Tokens.Palette.bgHover.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: Tokens.Radius.chip, style: .continuous)
                    .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

private struct PaletteSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Typeface.subStrong)
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Tokens.Space.s3)
            .frame(height: PaletteMetrics.headerHeight, alignment: .bottomLeading)
            .padding(.bottom, Tokens.Space.s1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One result row.
private struct PaletteRowView: View {
    let row: PaletteRow
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            icon
                .frame(width: Tokens.Size.glyphCard, height: Tokens.Size.glyphCard)
            VStack(alignment: .leading, spacing: 0) {
                Text(PaletteHighlight.attributed(row.title, positions: row.titlePositions, isSelected: isSelected))
                    .font(Typeface.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle {
                    Text(subtitle)
                        .font(Typeface.sub)
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: Tokens.Space.s3)
            trailing
        }
        .padding(.horizontal, Tokens.Space.s3)
        .frame(height: PaletteMetrics.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: PaletteMetrics.rowRadius, style: .continuous)
                .fill(background)
        }
        .opacity(row.isEnabled ? 1 : 0.5)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var background: Color {
        if isSelected { return Tokens.Palette.accentSelection.color }
        return isHovered ? Tokens.Palette.bgHover.color : Color.clear
    }

    private var primary: Color { isSelected ? .white : Tokens.Palette.textPrimary.color }
    // The second line is full white on the selected row: white at 85% fails 4.5:1 on the light accent.
    private var secondary: Color { isSelected ? .white : Tokens.Palette.textSecondary.color }

    @ViewBuilder private var icon: some View {
        switch row.content {
        case .agent(let agent):
            Image(systemName: agent.state.symbol)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(isSelected ? Color.white : agent.state.color.color)
        case .action(let kind, _, _):
            Image(systemName: kind.symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(secondary)
        }
    }

    /// The second line: the place and the harness of an agent, or the detail of an action.
    private var subtitle: String? {
        switch row.content {
        case .agent(let agent):
            let parts = [agent.place, agent.harness, agent.device].compactMap { $0 }
            return parts.joined(separator: " · ")
        case .action:
            return row.detail
        }
    }

    @ViewBuilder private var trailing: some View {
        switch row.content {
        case .agent(let agent):
            // The glyph carries the state color (3:1 is enough for a glyph). The word is `text.secondary`,
            // because `status.failed` and `status.working` fail 4.5:1 as text on `bg.raised` in dark.
            Text(agent.state.label)
                .font(Typeface.sub)
                .foregroundStyle(secondary)
        case .action(let kind, _, let command):
            if command == nil, kind == .filterByState || kind == .switchView {
                Image(systemName: "chevron.right")
                    .font(Typeface.sub)
                    .foregroundStyle(secondary)
            }
        }
    }
}

/// The title text with the matched letters in a heavier weight.
nonisolated enum PaletteHighlight {
    /// Builds the text. `positions` are scalar offsets, as the matcher gives them.
    /// A position beyond the text is ignored, so a stale row cannot trap.
    @MainActor
    static func attributed(_ text: String, positions: [Int], isSelected: Bool) -> AttributedString {
        var result = AttributedString()
        let matched = Set(positions)
        var plain = ""
        func flush() {
            guard !plain.isEmpty else { return }
            var piece = AttributedString(plain)
            piece.foregroundColor = isSelected ? .white : Tokens.Palette.textPrimary.color
            result.append(piece)
            plain = ""
        }
        for (offset, scalar) in text.unicodeScalars.enumerated() {
            if matched.contains(offset) {
                flush()
                var piece = AttributedString(String(scalar))
                piece.font = Typeface.headline
                piece.foregroundColor = isSelected ? .white : Tokens.Palette.textPrimary.color
                result.append(piece)
            } else {
                plain.unicodeScalars.append(scalar)
            }
        }
        flush()
        return result
    }
}

// MARK: Presentation

/// The dimmed layer and the palette panel. Use it through `View.commandPalette`.
private struct PaletteOverlay: View {
    let model: PaletteModel
    let onClose: () -> Void
    @Environment(\.offscreenPicture) private var offscreenPicture

    var body: some View {
        let _ = FleetTrace.body("PaletteOverlay")
        ZStack(alignment: .top) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
                .accessibilityHidden(true)
            PaletteView(model: model, forceOpaque: offscreenPicture, onClose: onClose)
                .padding(.top, PaletteMetrics.topInset)
        }
        .transition(.opacity)
    }
}

extension View {
    /// Shows the command palette over this view while `isPresented` is true.
    ///
    /// A new `PaletteModel` is made each time the palette opens, so it starts with an empty query.
    ///
    /// - Parameters:
    ///   - isPresented: `Cmd+K` sets it to true. The palette sets it to false when it closes.
    ///   - agents: the agents to search, with the ones that need the user first.
    ///   - contextAgentID: the agent that is selected in the window, or `nil`.
    ///   - handler: runs the commands of the palette.
    public func commandPalette(
        isPresented: Binding<Bool>, agents: [PaletteAgent], contextAgentID: String?, handler: any PaletteHandler
    ) -> some View {
        modifier(
            CommandPaletteModifier(isPresented: isPresented, agents: agents, contextAgentID: contextAgentID, handler: handler))
    }
}

private struct CommandPaletteModifier: ViewModifier {
    @Binding var isPresented: Bool
    let agents: [PaletteAgent]
    let contextAgentID: String?
    let handler: any PaletteHandler
    @State private var model: PaletteModel?

    func body(content: Content) -> some View {
        content
            .overlay {
                if isPresented, let model {
                    PaletteOverlay(model: model) { isPresented = false }
                }
            }
            .onChange(of: isPresented, initial: true) { _, shown in
                if shown {
                    model = PaletteModel(agents: agents, contextAgentID: contextAgentID, handler: handler)
                } else {
                    model = nil
                }
            }
            .onChange(of: agents) { _, new in model?.setAgents(new) }
    }
}
