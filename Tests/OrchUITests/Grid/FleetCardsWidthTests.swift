// The width of the card mode follows the window, never the content (bug of 2026-12-11).
// The old grid measured its content. A saved count of 6 made the content 1,900 pt wide at a window of 1,280 pt,
// and that width kept the count at 6.
import AppKit
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
@Suite struct FleetCardsWidthTests {
    /// Runs the main run loop for at most 200 short turns, until `done` holds.
    private func runMainLoop(until done: () -> Bool) -> Bool {
        for _ in 0..<200 {
            if done() { return true }
            _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
        return done()
    }

    /// The card mode alone, with no sidebar: 900 pt gives 868 pt of content and 2 columns, 1,280 pt gives 4.
    @Test(arguments: [(900.0, 2), (1280.0, 4)])
    func savedColumnCountDoesNotWidenTheGrid(width: Double, columns: Int) throws {
        let store = try FleetFixtures.store(for: .twentyAgents)
        store.gridColumns = 6
        let size = CGSize(width: width, height: 700)
        let host = NSHostingView(rootView: FleetCardsView(store: store))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.frame = CGRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        // Keep the available width independent of the user's scrollbar preference.
        var pending: [NSView] = [host]
        while let view = pending.popLast() {
            if let scrollView = view as? NSScrollView { scrollView.scrollerStyle = .overlay }
            pending.append(contentsOf: view.subviews)
        }
        host.layoutSubtreeIfNeeded()

        #expect(runMainLoop {
            host.layoutSubtreeIfNeeded()
            return store.gridColumns == columns
        })
        #expect(store.gridColumns == columns)
        #expect(host.fittingSize.width <= width)
        // No view of the card mode is wider than the window.
        var widest: CGFloat = 0
        var stack: [NSView] = [host]
        while let view = stack.popLast() {
            if !(view is NSClipView), view.enclosingScrollView?.documentView !== view { widest = max(widest, view.frame.width) }
            stack.append(contentsOf: view.subviews)
        }
        #expect(widest <= width)
    }

    /// The widest view under `host`, without the clip views and the document views of scroll views.
    private func widestView(in host: NSView) -> CGFloat {
        var widest: CGFloat = 0
        var stack: [NSView] = [host]
        while let view = stack.popLast() {
            if !(view is NSClipView), view.enclosingScrollView?.documentView !== view { widest = max(widest, view.frame.width) }
            stack.append(contentsOf: view.subviews)
        }
        return widest
    }

    /// The whole window at 1,280 pt, the case the owner saw: with the sidebar, the grid has at most 3 columns.
    /// The launch skeleton shows first, then the gate opens and the grid replaces it. Neither may widen the window.
    @Test func savedColumnCountDoesNotWidenTheWindow() throws {
        let store = try FleetFixtures.store(for: .twentyAgents)
        store.gridColumns = 6
        let size = CGSize(width: 1280, height: 800)
        let host = NSHostingView(rootView: FleetWindowView(store: store))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = runMainLoop { false }
        #expect(widestView(in: host) <= size.width, "the launch skeleton")

        store.launch.open()
        // Keep the available width independent of the user's scrollbar preference.
        var pending: [NSView] = [host]
        while let view = pending.popLast() {
            if let scrollView = view as? NSScrollView { scrollView.scrollerStyle = .overlay }
            pending.append(contentsOf: view.subviews)
        }
        host.layoutSubtreeIfNeeded()

        #expect(runMainLoop {
            host.layoutSubtreeIfNeeded()
            return (1...3).contains(store.gridColumns)
        })
        #expect(widestView(in: host) <= size.width, "the grid")
    }
}
