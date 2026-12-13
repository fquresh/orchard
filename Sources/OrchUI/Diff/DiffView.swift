// The diff view: a summary bar, a file list, the diff text and a note when the diff is cut.
import SwiftUI

/// A unified diff with a file list, per-file collapse, line numbers and add and delete colors.
///
/// The code is one `NSTextView` (see `DiffTextView.swift`), so a diff of 20,000 lines scrolls at the display rate.
/// A width of `DiffView.listMinWidth` or more shows the file list at the leading side. A narrower view,
/// for example the inspector, shows a menu of the files in the summary bar.
public struct DiffView: View {
    /// The smallest width that shows the file list beside the text. Reason: the list needs 200 pt and the code 360 pt.
    public static let listMinWidth: CGFloat = 560
    /// The width of the file list.
    static let listWidth: CGFloat = 220

    let model: DiffModel

    /// Creates the view for a model.
    public init(model: DiffModel) { self.model = model }

    /// The sentence under the diff, or `nil` when the diff is whole.
    private var truncationNote: String? {
        let cutLines = model.document.hasCutLines ? "Some long lines are cut." : nil
        return [model.document.truncation?.note, cutLines].compactMap { $0 }.joined(separator: " ").nilIfEmpty
    }

    public var body: some View {
        let _ = FleetTrace.body("DiffView")
        GeometryReader { proxy in
            let wide = proxy.size.width >= Self.listMinWidth
            VStack(spacing: 0) {
                switch model.phase {
                case .idle, .loading:
                    PlaceholderView(symbol: "plusminus", title: "Loading the diff", detail: nil)
                case .failed(let message):
                    PlaceholderView(symbol: "exclamationmark.triangle", title: message, detail: "Check the link to the device.")
                case .loaded where model.document.isEmpty:
                    PlaceholderView(symbol: "checkmark.circle", title: "No changes", detail: "The worktree matches its base.")
                case .loaded:
                    DiffSummaryBar(model: model, compact: !wide)
                    Divider()
                    HStack(spacing: 0) {
                        if wide {
                            DiffFileList(model: model).frame(width: Self.listWidth)
                            Divider()
                        }
                        DiffTextRepresentable(
                            model: model, layoutVersion: model.layoutVersion, scrollSerial: model.scrollRequest?.serial ?? 0)
                    }
                    if let note = truncationNote {
                        DiffTruncationNote(text: note)
                    }
                }
            }
            .background(Tokens.Palette.bgSunken.color)
        }
    }
}

/// The line above the diff: the totals, the buttons to collapse and expand, and in a narrow view the file menu.
private struct DiffSummaryBar: View {
    let model: DiffModel
    let compact: Bool

    var body: some View {
        let document = model.document
        HStack(spacing: Tokens.Space.s3) {
            if compact {
                Menu {
                    ForEach(document.files) { file in
                        Button {
                            model.focus(file: file.id)
                        } label: {
                            Label("\(file.path)  +\(file.additions) −\(file.deletions)", systemImage: file.status.symbol)
                        }
                    }
                } label: {
                    Label(fileCountText(document.files.count), systemImage: "doc.on.doc")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Text(fileCountText(document.files.count))
                    .font(Typeface.subStrong)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
            }
            SignedCounts(additions: document.additions, deletions: document.deletions)
            Spacer(minLength: 0)
            Button(model.isAllCollapsed ? "Expand All" : "Collapse All") {
                if model.isAllCollapsed { model.expandAll() } else { model.collapseAll() }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(Typeface.sub)
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: Tokens.Size.clickTarget + Tokens.Space.s3)
        .background(Tokens.Palette.bgRaised.color)
    }

    private func fileCountText(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }
}

/// The list of files at the leading side.
private struct DiffFileList: View {
    let model: DiffModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.document.files) { file in
                    DiffFileRow(file: file, isCurrent: file.id == model.currentFile, isCollapsed: model.collapsed.contains(file.id)) {
                        model.focus(file: file.id)
                    }
                }
            }
            .padding(.vertical, Tokens.Space.s2)
        }
        .background(Tokens.Palette.bgWindow.color)
    }
}

private struct DiffFileRow: View {
    let file: DiffFile
    let isCurrent: Bool
    let isCollapsed: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Tokens.Space.s3) {
                Image(systemName: file.status.symbol)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(statusColor)
                    .frame(width: Tokens.Size.glyphRow)
                VStack(alignment: .leading, spacing: 0) {
                    Text(file.name)
                        .font(Typeface.callout)
                        .foregroundStyle(Tokens.Palette.textPrimary.color)
                        .lineLimit(1)
                    if !file.folder.isEmpty {
                        Text(file.folder)
                            .font(Typeface.sub)
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: Tokens.Space.s2)
                SignedCounts(additions: file.additions, deletions: file.deletions, stacked: true)
            }
            .padding(.horizontal, Tokens.Space.s3)
            .frame(height: Tokens.Size.tableRowHeight + Tokens.Space.s2)
            .contentShape(Rectangle())
            .background(isCurrent ? Tokens.Palette.bgHover.color : Color.clear)
            .opacity(isCollapsed ? 0.7 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(file.status.label) \(file.path), \(file.additions) added, \(file.deletions) removed")
    }

    private var statusColor: Color {
        switch file.status {
        case .added: return Tokens.Palette.statusReady.color
        case .deleted: return Tokens.Palette.statusFailed.color
        case .modified, .renamed: return Tokens.Palette.textSecondary.color
        }
    }
}

/// The note under the diff when it is cut.
private struct DiffTruncationNote: View {
    let text: String

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: "scissors")
                .foregroundStyle(Tokens.Palette.statusNeeds.color)
            Text(text)
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: Tokens.Size.clickTarget + Tokens.Space.s3)
        .background(Tokens.Palette.bgRaised.color)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A centered symbol, a title and an optional line. Used for loading, an error and no change.
private struct PlaceholderView: View {
    let symbol: String
    let title: String
    let detail: String?

    var body: some View {
        VStack(spacing: Tokens.Space.s3) {
            Image(systemName: symbol)
                .font(.system(size: 28))
                .foregroundStyle(Tokens.Palette.textSecondary.color)
            Text(title)
                .font(Typeface.headline)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            if let detail {
                Text(detail)
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// "+12 −3". The sign has the status color and the digits have `text.primary`, because `status.failed` fails 4.5:1
/// as text on `bg.raised` in dark, and a sign is a glyph that needs 3:1.
private struct SignedCounts: View {
    let additions: Int
    let deletions: Int
    var stacked = false

    var body: some View {
        let plus = Self.count(sign: "+", signColor: Tokens.Palette.statusReady.color, value: additions)
        let minus = Self.count(sign: "−", signColor: Tokens.Palette.statusFailed.color, value: deletions)
        Group {
            if stacked {
                VStack(alignment: .trailing, spacing: 0) {
                    plus
                    minus
                }
            } else {
                HStack(spacing: Tokens.Space.s3) {
                    plus
                    minus
                }
            }
        }
        .font(Typeface.monoSmall.bold())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(additions) added, \(deletions) removed")
    }

    private static func count(sign: String, signColor: Color, value: Int) -> Text {
        var signText = AttributedString(sign)
        signText.foregroundColor = signColor
        var digits = AttributedString(value.formatted())
        digits.foregroundColor = Tokens.Palette.textPrimary.color
        return Text(signText + digits)
    }
}
