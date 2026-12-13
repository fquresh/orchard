// A switch of the view mode ends, and the new grid shows the state of the store.
// A new grid can start with a scroll view of 0 pt. Its layout solver once looped for good on that size.
import AppKit
import OrchCore
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
@Suite struct ViewModeSwitchTests {
    private func settle(_ host: NSView) {
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
    }

    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var found: [T] = []
        var stack = [root]
        while let view = stack.popLast() {
            if let match = view as? T { found.append(match) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

    @Test func aSwitchEndsAndShowsTheFilter() throws {
        let store = try FleetFixtures.store(for: .fleet1280)
        store.launch.open()
        let host = NSHostingView(rootView: FleetWindowView(store: store))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        settle(host)
        let cells = try #require(find(GridCollectionView.self, in: host).first).visibleItems().count
        #expect(cells > 0)

        store.viewMode = .table
        settle(host)
        #expect(find(GridCollectionView.self, in: host).isEmpty, "the grid left the window")

        // A change while the table shows reaches the new grid of the cards.
        store.filterText = "auth"
        settle(host)
        store.viewMode = .cards
        settle(host)
        let grid = try #require(find(GridCollectionView.self, in: host).first)
        let controller = try #require(grid.grid)
        let shown = Set(store.layout.ordered)
        let cards = controller.plan.sections.flatMap(\.items).compactMap { item -> AgentKey? in
            if case .card(let key) = item { return key }
            return nil
        }
        #expect(!cards.isEmpty)
        #expect(cards.allSatisfy { shown.contains($0) }, "the grid shows the filter that came while the table showed")
        #expect(cards.count < cells)
    }
}
