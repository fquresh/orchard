// The AppKit text view of the diff: one NSTextView with one attributed string, a line gutter and full-width line colors.
// A diff of 20,000 lines is one text storage, not 20,000 views. TextKit 2 lays out only the lines in view.
// Each row has the same fixed height and never wraps, so row i is at y = i * rowHeight. The gutter, the line
// colors and the clicks use that rule and need no query to the layout. A test checks the rule against TextKit.
import AppKit
import SwiftUI

/// The fixed metrics of the diff text.
nonisolated enum DiffMetrics {
    /// The height of a row. Reason: 11 pt text with 2.5 pt above and below; the same for each row, so no estimate is wrong.
    static let rowHeight: CGFloat = 16
    /// The font of the code: `type.mono.small`, 11 pt.
    static let fontSize: CGFloat = 11
    /// The inset of the text from the gutter.
    static let textInset: CGFloat = 8
    /// The space on each side of a gutter column.
    static let gutterPadding: CGFloat = 6
    /// The opacity of the add and delete colors over the content background. Reason: strong enough to read as a block
    /// in light and dark, weak enough that the text keeps 4.5:1 contrast (checked in `DiffColorTests`).
    static let tintOpacity: CGFloat = 0.16
    /// The opacity of the same colors in the gutter. Reason: a little stronger, so the gutter marks the change.
    static let gutterTintOpacity: CGFloat = 0.28
}

/// The colors of the diff, all from the tokens. A color follows the appearance of the view that draws it.
nonisolated enum DiffColors {
    static var text: NSColor { Tokens.Palette.textPrimary.nsColor }
    static var secondary: NSColor { Tokens.Palette.textSecondary.nsColor }
    static var addition: NSColor { Tokens.Palette.statusReady.nsColor }
    static var deletion: NSColor { Tokens.Palette.statusFailed.nsColor }
    static var background: NSColor { Tokens.Palette.bgSunken.nsColor }
    static var header: NSColor { Tokens.Palette.bgRaised.nsColor }
    static var hunk: NSColor { Tokens.Palette.bgHover.nsColor }
    static var border: NSColor { Tokens.Palette.borderSubtle.nsColor }

    /// The background of a row kind, or `nil` for the plain background.
    static func rowBackground(_ kind: DiffRowKind) -> NSColor? {
        switch kind {
        case .addition: return addition.withAlphaComponent(DiffMetrics.tintOpacity)
        case .deletion: return deletion.withAlphaComponent(DiffMetrics.tintOpacity)
        case .fileHeader: return header
        case .hunk: return hunk
        case .note, .context, .noNewline: return nil
        }
    }

    /// The background of the gutter for a row kind.
    static func gutterBackground(_ kind: DiffRowKind) -> NSColor? {
        switch kind {
        case .addition: return addition.withAlphaComponent(DiffMetrics.gutterTintOpacity)
        case .deletion: return deletion.withAlphaComponent(DiffMetrics.gutterTintOpacity)
        case .fileHeader: return header
        case .hunk: return hunk
        case .note, .context, .noNewline: return nil
        }
    }
}

/// The text view. A click on a file header row toggles the file. It draws the color of each visible row under the text.
@MainActor
final class DiffNSTextView: NSTextView {
    var onToggleFile: ((Int) -> Void)?
    var diffLayout = DiffLayout.empty {
        didSet { needsDisplay = true }
    }

    /// The index of the row at a y position of this view, or `nil` outside the rows.
    func row(atY y: CGFloat) -> Int? {
        let index = Int((y - textContainerOrigin.y) / DiffMetrics.rowHeight)
        return y >= textContainerOrigin.y && diffLayout.rows.indices.contains(index) ? index : nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, let index = row(atY: point.y), diffLayout.rows[index].kind == .fileHeader {
            onToggleFile?(Int(diffLayout.rows[index].file))
            return
        }
        super.mouseDown(with: event)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        // The color of each row in the dirty rectangle, full width, on top of the background and under the text.
        if !diffLayout.rows.isEmpty {
            let first = max(0, Int((dirtyRect.minY - textContainerOrigin.y) / DiffMetrics.rowHeight))
            let last = min(diffLayout.rows.count - 1, Int((dirtyRect.maxY - textContainerOrigin.y) / DiffMetrics.rowHeight))
            if first <= last {
                for index in first...last {
                    guard let color = DiffColors.rowBackground(diffLayout.rows[index].kind) else { continue }
                    color.setFill()
                    NSRect(
                        x: dirtyRect.minX, y: textContainerOrigin.y + CGFloat(index) * DiffMetrics.rowHeight,
                        width: dirtyRect.width, height: DiffMetrics.rowHeight
                    ).fill()
                }
            }
        }
    }
}

/// The ruler that draws the two line number columns.
@MainActor
final class DiffGutterView: NSRulerView {
    var diffLayout = DiffLayout.empty {
        didSet { updateThickness() }
    }
    private let font = NSFont.monospacedDigitSystemFont(ofSize: DiffMetrics.fontSize, weight: .regular)

    override var isFlipped: Bool { true }

    private func updateThickness() {
        let digits = max(3, String(diffLayout.maxLineNumber).count)
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let column = ceil(CGFloat(digits) * digitWidth) + DiffMetrics.gutterPadding * 2
        ruleThickness = column * 2
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = clientView as? DiffNSTextView, !diffLayout.rows.isEmpty else { return }
        DiffColors.background.setFill()
        bounds.fill()
        let visible = textView.visibleRect
        let origin = textView.textContainerOrigin
        let rowHeight = DiffMetrics.rowHeight
        let first = max(0, Int((visible.minY - origin.y) / rowHeight))
        let last = min(diffLayout.rows.count - 1, Int((visible.maxY - origin.y) / rowHeight))
        let column = ruleThickness / 2
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        // Numbers on a changed row use `text.primary`: `text.secondary` fails 4.5:1 on the stronger gutter tint.
        func attributes(_ kind: DiffRowKind) -> [NSAttributedString.Key: Any] {
            let changed = kind == .addition || kind == .deletion
            return [
                .font: font, .foregroundColor: changed ? DiffColors.text : DiffColors.secondary, .paragraphStyle: paragraph,
            ]
        }
        if first <= last {
            for index in first...last {
                let row = diffLayout.rows[index]
                // The text view y to the ruler y: the scroll offset is removed.
                let y = origin.y + CGFloat(index) * rowHeight - visible.minY
                if let color = DiffColors.gutterBackground(row.kind) {
                    color.setFill()
                    NSRect(x: 0, y: y, width: ruleThickness, height: rowHeight).fill()
                }
                guard row.kind != .fileHeader, row.kind != .hunk, row.kind != .note else { continue }
                let numberRect = { (x: CGFloat) in
                    NSRect(
                        x: x, y: y + (rowHeight - DiffMetrics.fontSize - 3) / 2, width: column - DiffMetrics.gutterPadding,
                        height: DiffMetrics.fontSize + 4)
                }
                if row.oldNumber > 0 { ("\(row.oldNumber)" as NSString).draw(in: numberRect(0), withAttributes: attributes(row.kind)) }
                if row.newNumber > 0 {
                    ("\(row.newNumber)" as NSString).draw(in: numberRect(column), withAttributes: attributes(row.kind))
                }
            }
        }
        DiffColors.border.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }
}

/// The SwiftUI wrapper of the scroll view with the diff text.
struct DiffTextRepresentable: NSViewRepresentable {
    let model: DiffModel
    /// These two values change when the model has a new layout or a scroll request. A change makes SwiftUI call `updateNSView`.
    let layoutVersion: Int
    let scrollSerial: Int

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        // TextKit 2: it lays out the rows in view only. Rows have one fixed height, so its height estimate is exact.
        let textView = DiffNSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = true
        textView.backgroundColor = DiffColors.background
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = DiffMetrics.textInset
        // No wrap: each row is one line, and a long line scrolls sideways.
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Diff")
        textView.onToggleFile = { [weak coordinator] file in coordinator?.toggle(file) }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = DiffColors.background
        scroll.documentView = textView
        let gutter = DiffGutterView(scrollView: scroll, orientation: .verticalRuler)
        gutter.clientView = textView
        // Since macOS 14 a view does not clip by default. The ruler draws its border line past its own top edge,
        // over the header above the diff. Clipping keeps each mark inside the ruler.
        gutter.clipsToBounds = true
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        coordinator.attach(scroll: scroll, textView: textView, gutter: gutter)
        coordinator.apply(model.layout, version: model.layoutVersion)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        if coordinator.appliedVersion != model.layoutVersion {
            coordinator.apply(model.layout, version: model.layoutVersion)
        }
        if let request = model.scrollRequest, request.serial != coordinator.handledScroll {
            coordinator.handledScroll = request.serial
            coordinator.scroll(toFile: request.file)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var model: DiffModel
        var appliedVersion = -1
        var handledScroll = 0
        private weak var scroll: NSScrollView?
        private weak var textView: DiffNSTextView?
        private weak var gutter: DiffGutterView?
        private var layout = DiffLayout.empty

        init(model: DiffModel) { self.model = model }

        func attach(scroll: NSScrollView, textView: DiffNSTextView, gutter: DiffGutterView) {
            self.scroll = scroll
            self.textView = textView
            self.gutter = gutter
            scroll.contentView.postsBoundsChangedNotifications = true
            // An observer with a selector goes away when the coordinator is released, so no deinit is needed.
            NotificationCenter.default.addObserver(
                self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }

        func toggle(_ file: Int) { model.toggle(file: file) }

        /// Puts a layout into the text view. The scroll position stays where it was.
        func apply(_ next: DiffLayout, version: Int) {
            guard let textView, let scroll else { return }
            appliedVersion = version
            layout = next
            let origin = scroll.contentView.bounds.origin
            textView.diffLayout = next
            gutter?.diffLayout = next
            textView.textStorage?.setAttributedString(Self.attributedText(for: next))
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
            gutter?.needsDisplay = true
        }

        /// The attributed string of a layout. The font, color and line height cover the whole text.
        /// Only the file headers, hunk headers and notes get an own color or weight, so the cost is small.
        static func attributedText(for layout: DiffLayout) -> NSAttributedString {
            let font = NSFont.monospacedSystemFont(ofSize: DiffMetrics.fontSize, weight: .regular)
            let bold = NSFont.monospacedSystemFont(ofSize: DiffMetrics.fontSize, weight: .semibold)
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = DiffMetrics.rowHeight
            paragraph.maximumLineHeight = DiffMetrics.rowHeight
            paragraph.lineBreakMode = .byClipping
            paragraph.defaultTabInterval = font.maximumAdvancement.width * 4
            let result = NSMutableAttributedString(
                string: layout.text,
                attributes: [
                    .font: font, .foregroundColor: DiffColors.text, .paragraphStyle: paragraph,
                    // The line height is above the font height, so the baseline moves down by half of the gap.
                    .baselineOffset: -1,
                ])
            let total = (layout.text as NSString).length
            for (index, row) in layout.rows.enumerated() {
                let start = layout.rowStarts[index]
                let end = index + 1 < layout.rows.count ? layout.rowStarts[index + 1] - 1 : total
                let range = NSRange(location: start, length: max(0, end - start))
                switch row.kind {
                case .fileHeader:
                    result.addAttribute(.font, value: bold, range: range)
                    colorCounts(in: result, range: range, source: layout.text as NSString)
                case .hunk, .note, .noNewline:
                    result.addAttribute(.foregroundColor, value: DiffColors.secondary, range: range)
                case .context, .addition, .deletion:
                    break
                }
            }
            return result
        }

        /// Colors the "+12 −3" counts at the end of a file header.
        private static func colorCounts(in text: NSMutableAttributedString, range: NSRange, source: NSString) {
            let gap = source.range(of: "   +", options: .backwards, range: range)
            let minus = source.range(of: "−", options: .backwards, range: range)
            guard gap.location != NSNotFound, minus.location != NSNotFound, minus.location > gap.location else { return }
            // Only the sign has the status color. A sign is a glyph (3:1), and `status.failed` fails 4.5:1 as text
            // on `bg.raised` in dark. The digits keep `text.primary`.
            text.addAttribute(.foregroundColor, value: DiffColors.addition, range: NSRange(location: gap.location + 3, length: 1))
            text.addAttribute(.foregroundColor, value: DiffColors.deletion, range: NSRange(location: minus.location, length: 1))
        }

        /// Scrolls so that the header of a file is at the top.
        func scroll(toFile file: Int) {
            guard let scroll, let textView, layout.headerRows.indices.contains(file) else { return }
            let y = textView.textContainerOrigin.y + CGFloat(layout.headerRows[file]) * DiffMetrics.rowHeight
            let maxY = max(0, textView.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, maxY)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        @objc private func boundsChanged(_ note: Notification) { scrolled() }

        /// Reports the file at the top of the view, for the highlight in the file list.
        private func scrolled() {
            guard let textView, !layout.rows.isEmpty else { return }
            let top = textView.visibleRect.minY
            guard let index = textView.row(atY: max(top, textView.textContainerOrigin.y)) else { return }
            let file = Int(layout.rows[index].file)
            if file != model.currentFile { model.currentFile = file }
        }
    }
}
