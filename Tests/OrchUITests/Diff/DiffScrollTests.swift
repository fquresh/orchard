// The speed and the exactness of the diff view with 20,000 lines. The view is real: a hosting view in an
// off-screen window, with the real text view and ruler.
import AppKit
import SwiftUI
import Testing

@testable import OrchUI

@MainActor @Suite("Diff scroll speed", .serialized)
struct DiffScrollTests {
    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
        for child in view.subviews { if let found = findScrollView(in: child) { return found } }
        return nil
    }

    /// The y of a row as TextKit lays it out, found through the text layout manager.
    private func layoutY(of row: Int, in textView: NSTextView, layout: DiffLayout) -> CGFloat? {
        guard let manager = textView.textLayoutManager, let storage = manager.textContentManager as? NSTextContentStorage
        else { return nil }
        guard
            let location = storage.location(storage.documentRange.location, offsetBy: layout.rowStarts[row])
        else { return nil }
        var result: CGFloat?
        manager.enumerateTextLayoutFragments(from: location, options: [.ensuresLayout]) { fragment in
            result = fragment.layoutFragmentFrame.minY
            return false
        }
        return result
    }

    @Test("a diff of 20,000 lines opens, has an exact height and scrolls at the display rate")
    func largeDiff() throws {
        let clock = ContinuousClock()
        let model = DiffModel(text: DiffFixtures.large(lines: 20_000))
        #expect(model.document.lineCount >= 20_000)
        let size = CGSize(width: 1_000, height: 640)
        var stage: PaletteSnapshotSupport.Stage?
        let open = clock.measure {
            stage = PaletteSnapshotSupport.makeStage(DiffView(model: model), size: size, isDark: true)
        }
        let rig = try #require(stage)
        defer { rig.close() }
        let scroll = try #require(findScrollView(in: rig.hosting))
        let textView = try #require(scroll.documentView as? NSTextView)
        let rows = model.layout.rows.count

        // The rule of the view: row i is at y = i * rowHeight, and the text view is rows * rowHeight high.
        // TextKit 2 estimates the height of the rows that it has not laid out, so the rule must hold at once.
        let expectedHeight = CGFloat(rows) * DiffMetrics.rowHeight
        print("diff 20,000 lines: rows \(rows), height \(textView.frame.height), expected \(expectedHeight), open \(open)")
        #expect(abs(textView.frame.height - expectedHeight) < DiffMetrics.rowHeight * 2)
        for row in [0, 1, 17, rows / 2, rows - 2] {
            let y = try #require(layoutY(of: row, in: textView, layout: model.layout))
            #expect(abs(y - CGFloat(row) * DiffMetrics.rowHeight) < 0.5, "row \(row) is at \(y)")
        }

        // Scroll in jumps of 120 rows, draw each one into a bitmap, and time the draw.
        let visible = scroll.contentView.bounds.height
        var times: [Duration] = []
        var y: CGFloat = 0
        while y < expectedHeight - visible, times.count < 120 {
            y += DiffMetrics.rowHeight * 120
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { continue }
            times.append(clock.measure { scroll.cacheDisplay(in: scroll.bounds, to: bitmap) })
        }
        times.sort()
        let median = times[times.count / 2]
        let worst = times[times.count - 1]
        print("diff 20,000 lines: draw after a jump of 120 rows: median \(median), worst \(worst), jumps \(times.count)")
        #expect(median < .milliseconds(33), "median draw \(median)")
    }

    @Test("the parts of the open time of a large diff")
    func openParts() {
        let clock = ContinuousClock()
        let text = DiffFixtures.large(lines: 20_000)
        var document = DiffDocument.empty
        let parse = clock.measure { document = DiffParser.parse(text) }
        var layout = DiffLayout.empty
        let build = clock.measure { layout = DiffLayout(document: document) }
        var attributed = NSAttributedString()
        let style = clock.measure { attributed = DiffTextRepresentable.Coordinator.attributedText(for: layout) }
        let storage = NSTextView(usingTextLayoutManager: true)
        let apply = clock.measure { storage.textStorage?.setAttributedString(attributed) }
        print("diff open parts: parse \(parse), layout \(build), attributed \(style), setAttributedString \(apply)")
    }

    @Test("collapsing a file of a large diff rebuilds the text quickly")
    func collapseLarge() {
        let model = DiffModel(text: DiffFixtures.large(lines: 20_000))
        let clock = ContinuousClock()
        let elapsed = clock.measure { model.toggle(file: 0) }
        print("diff 20,000 lines: layout rebuild after a collapse: \(elapsed)")
        #expect(elapsed < .milliseconds(250))
    }
}
