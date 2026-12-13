// Clicks and scroll requests in a real window: a click on a file header collapses the file,
// and a request to focus a file scrolls its header to the top.
import AppKit
import SwiftUI
import Testing

@testable import OrchUI

@MainActor @Suite("Diff interaction", .serialized)
struct DiffInteractionTests {
    private func findTextView(in view: NSView) -> DiffNSTextView? {
        if let found = view as? DiffNSTextView { return found }
        for child in view.subviews { if let found = findTextView(in: child) { return found } }
        return nil
    }

    /// Calls `mouseDown` of the text view with a real mouse event at a point of the text view.
    /// The test does not route the event through the window. `NSTextView.mouseDown` for a code row starts a
    /// tracking loop that waits for the mouse up in the event queue, and a mouse event that went through the
    /// window and the queue ended the test process silently (seen on macOS 26.5.1). The tests click header rows only.
    private func click(_ textView: DiffNSTextView, at point: NSPoint) {
        guard let window = textView.window else { return }
        let location = textView.convert(point, to: nil)
        guard
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        else { return }
        textView.mouseDown(with: down)
        PaletteSnapshotSupport.settle(textView, turns: 2)
    }

    private func stage(_ model: DiffModel, size: CGSize = CGSize(width: 1_000, height: 520)) -> PaletteSnapshotSupport.Stage {
        let stage = PaletteSnapshotSupport.makeStage(DiffView(model: model), size: size, isDark: true)
        stage.window.orderFrontRegardless()
        PaletteSnapshotSupport.settle(stage.hosting, turns: 2)
        return stage
    }

    @Test("a click on a file header collapses the file, and a second click expands it")
    func clickHeader() throws {
        let model = DiffModel(text: DiffFixtures.threeFiles)
        let rig = stage(model)
        defer { rig.close() }
        let textView = try #require(findTextView(in: rig.hosting))
        let headerRow = model.layout.headerRows[1]
        let point = NSPoint(x: 300, y: textView.textContainerOrigin.y + CGFloat(headerRow) * DiffMetrics.rowHeight + 8)
        click(textView, at: point)
        #expect(model.collapsed == [1])
        // The header row stays where it was, so a second click at the same point expands the file.
        click(textView, at: point)
        #expect(model.collapsed.isEmpty)
        // A code row is not a file header, so a click there does not toggle a file. A real click on a code row starts
        // the text selection of `NSTextView`, which waits for the mouse up in its own event loop, so the test
        // checks the hit rule instead of sending that click.
        let codeRow = model.layout.headerRows[0] + 3
        let codeY = textView.textContainerOrigin.y + CGFloat(codeRow) * DiffMetrics.rowHeight + 8
        #expect(textView.row(atY: codeY) == codeRow)
        #expect(model.layout.rows[codeRow].kind != .fileHeader)
    }

    @Test("a request to focus a file scrolls its header to the top and reports the file")
    func focusScrolls() throws {
        let model = DiffModel(text: DiffFixtures.large(lines: 5_000))
        let rig = stage(model)
        defer { rig.close() }
        let textView = try #require(findTextView(in: rig.hosting))
        let scroll = try #require(textView.enclosingScrollView)
        #expect(model.document.files.count > 20)
        model.focus(file: 12)
        PaletteSnapshotSupport.settle(rig.hosting, turns: 3)
        let expected = CGFloat(model.layout.headerRows[12]) * DiffMetrics.rowHeight
        #expect(abs(scroll.contentView.bounds.origin.y - expected) < 1, "scrolled to \(scroll.contentView.bounds.origin.y)")
        #expect(model.currentFile == 12)
        // Scrolling by the user updates the current file.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(model.layout.headerRows[3]) * DiffMetrics.rowHeight + 40))
        scroll.reflectScrolledClipView(scroll.contentView)
        PaletteSnapshotSupport.settle(rig.hosting, turns: 2)
        #expect(model.currentFile == 3)
    }
}
