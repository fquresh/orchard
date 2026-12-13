// The 3 columns of the fleet window always fit the window.
// At 1,280 pt with the inspector open, the old split view shrank the sidebar to about 80 pt, and the inspector
// content ran past the window edge. These tests host the whole window at 900, 1,280 and 1,600 pt.
import AppKit
import OrchCore
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
@Suite struct WindowGeometryTests {
    /// Test widths: a small window, the default window, a wide window.
    static let widths: [CGFloat] = [900, 1280, 1600]
    /// The tolerance of a frame edge, in points. Reason: SwiftUI rounds each edge to the pixel grid of 2x.
    static let tolerance: CGFloat = 0.5

    // MARK: - The plan

    /// Each window width from the minimum to a large display: the columns fill the window, the content keeps its
    /// min width, and the sidebar is collapsed or at least its min width.
    @Test(arguments: [false, true])
    func planFitsEachWidth(inspectorOpen: Bool) {
        for width in stride(from: Tokens.Size.windowMin.width, through: 2560, by: 1) {
            let plan = WindowColumns.plan(width: width, showsSidebar: true, inspectorOpen: inspectorOpen)
            let dividers = (plan.sidebar == nil ? 0 : 1) + (plan.inspector == nil ? 0 : 1)
            let sum = (plan.sidebar ?? 0) + plan.content + (plan.inspector ?? 0) + CGFloat(dividers) * WindowColumns.divider
            #expect(abs(sum - width) < 0.001, "width \(width)")
            #expect(plan.content >= WindowColumns.contentMin, "width \(width)")
            if let sidebar = plan.sidebar { #expect(sidebar >= Tokens.Size.sidebar.min, "width \(width)") }
            #expect((plan.inspector != nil) == inspectorOpen)
            if let inspector = plan.inspector {
                #expect(inspector >= Tokens.Size.inspector.min && inspector <= Tokens.Size.inspector.max)
            }
        }
    }

    /// below 1,000 pt an open inspector collapses the sidebar; at 1,280 pt each column has its
    /// ideal width; with the inspector closed the sidebar shows from the window minimum.
    @Test func planFollowsTheDesignTable() {
        #expect(WindowColumns.plan(width: 900, showsSidebar: true, inspectorOpen: true).sidebar == nil)
        #expect(WindowColumns.plan(width: 999, showsSidebar: true, inspectorOpen: true).sidebar == nil)
        #expect(WindowColumns.plan(width: 1000, showsSidebar: true, inspectorOpen: true).sidebar != nil)
        #expect(
            WindowColumns.plan(width: 1280, showsSidebar: true, inspectorOpen: true)
                == WindowColumns(sidebar: 220, content: 678, inspector: 380))
        #expect(WindowColumns.plan(width: 760, showsSidebar: true, inspectorOpen: false).sidebar == 220)
        #expect(WindowColumns.plan(width: 1280, showsSidebar: false, inspectorOpen: true).sidebar == nil)
        // A width that the user dragged stays within the min and the max, and the content keeps its min width.
        let dragged = WindowColumns.plan(
            width: 1000, showsSidebar: true, inspectorOpen: true, sidebarWidth: 900, inspectorWidth: 900)
        #expect(dragged.sidebar == Tokens.Size.sidebar.min)
        #expect(dragged.content >= WindowColumns.contentMin)
    }

    // MARK: - The hosted window

    /// The frames of the 3 columns in a hosted window, in window coordinates.
    struct Columns {
        var window: CGFloat
        var sidebar: CGRect?
        var content: CGRect
        var inspector: CGRect?
    }

    /// Runs the layout and the main run loop until the window settles, with its removal transitions.
    private func settle(_ host: NSView) {
        for _ in 0..<80 {
            host.layoutSubtreeIfNeeded()
            _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
    }

    /// Hosts the whole window with the 1,280 fixture, the gate open, and returns the frames of its columns.
    private func hostWindow(
        width: CGFloat, inspectorOpen: Bool, check: (NSWindow) -> Void = { _ in }
    ) throws -> (Columns, FleetStore) {
        let store = try FleetFixtures.store(for: .fleet1280)
        store.launch.open()
        store.isInspectorPresented = inspectorOpen
        let size = CGSize(width: width, height: 800)
        let host = NSHostingView(rootView: FleetWindowView(store: store))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        settle(host)
        // Rule I1 opens the inspector after the first fleet frame of a wide window. The test then sets its case.
        store.isInspectorPresented = inspectorOpen
        settle(host)
        var sidebar: CGRect?
        var content: CGRect?
        var inspector: CGRect?
        var stack: [NSView] = [host]
        while let view = stack.popLast() {
            let frame = view.convert(view.bounds, to: nil)
            if String(describing: type(of: view)).hasPrefix("ListCoreScrollView"), sidebar == nil {
                sidebar = frame
            } else if view is GridCollectionView {
                content = view.enclosingScrollView.map { $0.convert($0.bounds, to: nil) }
            } else if view is InspectorHostingView {
                inspector = frame
            }
            stack.append(contentsOf: view.subviews)
        }
        check(window)
        let columns = Columns(window: host.bounds.width, sidebar: sidebar, content: try #require(content), inspector: inspector)
        return (columns, store)
    }

    /// The columns fit the window at 900, 1,280 and 1,600 pt, with the inspector open and closed.
    @Test(arguments: [false, true])
    func hostedWindowColumnsFit(inspectorOpen: Bool) throws {
        for width in WindowGeometryTests.widths {
            let (columns, _) = try hostWindow(width: width, inspectorOpen: inspectorOpen)
            let edge = WindowGeometryTests.tolerance
            #expect(abs(columns.window - width) < edge)
            // A collapsed sidebar is off the leading edge or not in the window at all.
            let sidebar = columns.sidebar.flatMap { $0.maxX > edge ? $0 : nil }
            if let sidebar {
                #expect(sidebar.minX >= -edge, "width \(width)")
                #expect(sidebar.width >= Tokens.Size.sidebar.min - edge, "width \(width): sidebar \(sidebar.width) pt")
                #expect(sidebar.maxX <= columns.content.minX + edge, "width \(width)")
            } else {
                #expect(width < WindowColumns.sidebarWithInspectorWidth && inspectorOpen, "width \(width): no sidebar")
            }
            #expect(columns.content.minX >= -edge)
            #expect(columns.content.width >= WindowColumns.contentMin - edge, "width \(width)")
            if inspectorOpen {
                let inspector = try #require(columns.inspector, "width \(width): no inspector")
                #expect(columns.content.maxX <= inspector.minX + edge, "width \(width)")
                #expect(inspector.maxX <= width + edge, "width \(width): inspector ends at \(inspector.maxX)")
                #expect(inspector.width >= Tokens.Size.inspector.min - edge, "width \(width)")
            } else {
                #expect(columns.inspector == nil)
                #expect(columns.content.maxX <= width + edge)
            }
        }
    }

    /// At 1,280 pt with the inspector open, each column has its ideal width: the case that the owner saw.
    @Test func defaultWindowHasIdealColumns() throws {
        let (columns, _) = try hostWindow(width: 1280, inspectorOpen: true)
        let sidebar = try #require(columns.sidebar)
        let inspector = try #require(columns.inspector)
        #expect(abs(sidebar.width - Tokens.Size.sidebar.ideal) < WindowGeometryTests.tolerance)
        #expect(abs(inspector.width - Tokens.Size.inspector.ideal) < WindowGeometryTests.tolerance)
        #expect(abs(columns.content.width - 678) < WindowGeometryTests.tolerance)
    }

    /// At launch the keyboard focus is in the fleet, not in the filter field.
    @Test func launchFocusIsNotTheFilterField() throws {
        var responder: NSResponder?
        var fields: [FilterSearchField] = []
        _ = try hostWindow(width: 1280, inspectorOpen: true) { window in
            responder = window.firstResponder
            var stack = [window.contentView?.superview].compactMap { $0 }
            while let view = stack.popLast() {
                if let field = view as? FilterSearchField { fields.append(field) }
                stack.append(contentsOf: view.subviews)
            }
        }
        let editor = responder as? NSTextView
        #expect(!(responder is FilterSearchField))
        #expect(!(editor?.delegate is FilterSearchField), "the field editor of the filter field has the focus")
        #expect(!(responder is NSWindow), "no view has the focus: \(String(describing: responder))")
        for field in fields { #expect(!field.acceptsFocus) }
    }

    /// A down arrow at launch moves the selection: the grid has the keyboard focus.
    ///
    /// The window shows before the launch gate opens, as in the app. AppKit then gives the focus to the first key
    /// view, the sidebar list, and the grid must take it when it joins the window. The key goes to the window, as
    /// `OrchProto probe` and a real key send it.
    @Test func anArrowKeyAtLaunchMovesTheSelection() throws {
        let store = try FleetFixtures.store(for: .fleet1280)
        let host = NSHostingView(rootView: FleetWindowView(store: store))
        let window = NSWindow(
            contentRect: CGRect(x: -30_000, y: -30_000, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        settle(host)
        store.launch.open()
        settle(host)

        let responder = window.firstResponder
        #expect(responder is GridCollectionView, "first responder: \(String(describing: responder))")
        let before = store.selection
        #expect(before != nil, "the launch selects the first card")
        let arrow = String(Character(UnicodeScalar(NSDownArrowFunctionKey) ?? " "))
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: arrow, charactersIgnoringModifiers: arrow,
                isARepeat: false, keyCode: 125)
            {
                window.sendEvent(event)
            }
        }
        settle(host)
        #expect(store.selection != before, "the arrow key did not move the selection")
    }

    // MARK: - The content of the inspector

    /// The width of the empty margin on each side of the inspector in `inspectorDrawsInItsColumn`, in points.
    static let margin: CGFloat = 120

    /// Draws the inspector at one column width between 2 empty margins, in a window far off screen.
    /// Returns the count of pixels that something drew in the margins.
    private func pixelsOutsideColumn(_ store: FleetStore, width: CGFloat) throws -> Int {
        let margin = WindowGeometryTests.margin
        let size = CGSize(width: width + 2 * margin, height: 700)
        let root = HStack(spacing: 0) {
            Color.clear.frame(width: margin)
            InspectorView(store: store).frame(width: width)
            Color.clear.frame(width: margin)
        }
        let host = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        // One pixel of slack on each side: an antialiased hairline at the column edge is inside the column.
        let left = Int((margin - 1) * scale)
        let right = Int((margin + width + 1) * scale)
        var drawn = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in Array(0..<left) + Array(right..<bitmap.pixelsWide)
            where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                drawn += 1
            }
        }
        return drawn
    }

    /// No text or control of the inspector draws outside its column: for each agent of the fixture on the
    /// Progress tab, for each tab of the selected agent, and for each inspector width of the plan at 900, 1,280
    /// and 1,600 pt, plus its min width.
    ///
    /// The test reads pixels, not frames. Reason: the accessibility tree of SwiftUI is empty in a test process, and
    /// a view in a vertical scroll view can be wider than the column with no change to the size that fits.
    @Test func inspectorDrawsInItsColumn() throws {
        let store = try FleetFixtures.store(for: .fleet1280)
        store.isInspectorPresented = true
        store.timelineSource = FixtureTimelineSource(entries: FleetFixtures.timeline(count: 30))
        var widths = Set<CGFloat>([Tokens.Size.inspector.min])
        for width in WindowGeometryTests.widths {
            if let inspector = WindowColumns.plan(width: width, showsSidebar: true, inspectorOpen: true).inspector {
                widths.insert(inspector)
            }
        }
        var cases: [(AgentKey, InspectorTab)] = store.layout.ordered.map { ($0, .progress) }
        if let first = store.layout.ordered.first {
            cases += [InspectorTab.timeline, .terminal, .diff].map { (first, $0) }
        }
        for (key, tab) in cases {
            store.selection = key
            store.inspectorTab = tab
            for width in widths.sorted() {
                let drawn = try pixelsOutsideColumn(store, width: width)
                #expect(drawn == 0, "\(key.id), \(tab), \(width) pt: \(drawn) pixels outside the column")
            }
        }
    }

    /// The pixel check finds a view that is wider than its column. Reason: a check that never fails proves nothing.
    @Test func pixelCheckFindsOverflow() throws {
        let margin = WindowGeometryTests.margin
        let root = HStack(spacing: 0) {
            Color.clear.frame(width: margin)
            Text(String(repeating: "wide ", count: 60)).fixedSize().frame(width: 200)
            Color.clear.frame(width: margin)
        }
        let size = CGSize(width: 200 + 2 * margin, height: 100)
        let host = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var drawn = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<Int(margin) where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { drawn += 1 }
        }
        #expect(drawn > 0)
    }

    /// The count strip and the banners fit the narrowest content column.
    @Test func contentBarsFitTheNarrowestColumn() throws {
        let store = try FleetFixtures.store(for: .fleet1280)
        let width = WindowColumns.contentMin
        for view in [AnyView(CountStrip(store: store)), AnyView(NoticeBanners(store: store))] {
            let controller = NSHostingController(rootView: view)
            controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 100)
            controller.view.layoutSubtreeIfNeeded()
            _ = CFRunLoopRunInMode(.defaultMode, 0.02, true)
            let size = controller.sizeThatFits(in: CGSize(width: width, height: 100))
            #expect(size.width <= width + WindowGeometryTests.tolerance)
        }
    }
}
