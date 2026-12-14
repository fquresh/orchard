// The main window: the sidebar, the fleet content and the inspector, placed by `WindowColumnsLayout`.
// `FleetSnapshotView` composes the same 3 parts with no window chrome, for pictures off screen.
import OrchCore
import SwiftUI

/// The fleet content: the count strip, the banners, and the cards or the table.
public struct FleetContentView: View {
    @Bindable var store: FleetStore
    @FocusState private var hasFocus: Bool

    /// Creates the view.
    public init(store: FleetStore) {
        self.store = store
    }

    public var body: some View {
        let _ = FleetTrace.body("FleetContentView")
        VStack(spacing: 0) {
            CountStrip(store: store)
            Hairline()
            NoticeBanners(store: store)
            if let empty = FleetNotices.emptyState(for: store) {
                EmptyStateView(state: empty, store: store)
            } else {
                switch store.viewMode {
                case .cards:
                    FleetLaunchCards(store: store)
                        .focusable()
                        .focusEffectDisabled()
                        .focused($hasFocus)
                        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                            store.move(FleetContentView.direction(of: press.key))
                            return .handled
                        }
                        .onKeyPress(.return) {
                            store.openInspector()
                            return .handled
                        }
                        .onKeyPress(.space) {
                            // Space shows or hides the inspector for the selection.
                            if store.isInspectorPresented {
                                store.isInspectorPresented = false
                            } else {
                                store.openInspector()
                            }
                            return .handled
                        }
                        .onAppear { hasFocus = true }
                        .accessibilityLabel("Fleet cards")
                case .table:
                    // The table has the arrow keys and Return of NSTableView.
                    FleetTableView(store: store)
                }
            }
        }
        .background(Tokens.Palette.bgWindow.color)
        .onKeyPress(.escape) {
            guard store.isInspectorPresented else { return .ignored }
            store.isInspectorPresented = false
            return .handled
        }
    }

    static func direction(of key: KeyEquivalent) -> MoveDirection {
        switch key {
        case .upArrow: return .up
        case .downArrow: return .down
        case .leftArrow: return .left
        default: return .right
        }
    }
}

/// The main window of the app: the sidebar, the fleet content and the inspector, with the toolbar.
///
/// Guarantees:
/// - The 3 columns always fit the window (`WindowColumns`). A narrow window collapses the sidebar, and never clips
///   a column.
/// - The body reads only the inspector flag, the sidebar flag and the scope. A move, a filter key or a new count
///   does not run it.
/// - The fleet has the keyboard focus at launch. Command-F or a click moves it to the filter field.
public struct FleetWindowView: View {
    @Bindable var store: FleetStore
    /// `true` when the sidebar has room next to the content and the inspector. It changes only at the threshold.
    @AppStorage(OrchardTheme.key) private var theme = OrchardTheme.orchard
    @State private var sidebarFits = true
    @State private var didApplyLaunchRules = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// From this window width the inspector opens at launch with the first card selected (rule I1).
    nonisolated static let inspectorWidth: CGFloat = 1280

    /// Creates the view.
    public init(store: FleetStore) {
        self.store = store
    }

    public var body: some View {
        let _ = FleetTrace.body("FleetWindowView")
        let inspectorOpen = store.isInspectorPresented
        FleetColumnsView(store: store, showsSidebar: !store.isSidebarHidden && sidebarFits)
            .id(theme)
            .animation(reduceMotion ? nil : .snappy(duration: Motion.panel), value: inspectorOpen)
            .animation(reduceMotion ? nil : .snappy(duration: Motion.panel), value: store.isSidebarHidden)
            .toolbar { FleetToolbar(store: store) }
            .sheet(isPresented: $store.isOnboardingPresented) { OnboardingView(store: store) }
            .sheet(isPresented: $store.isTailscaleSetupPresented) { TailscaleSetupView(store: store) }
            .background(FrameClockView(frames: store.frames))
            .overlay { FleetPaletteHost(store: store) }
            .frame(minWidth: Tokens.Size.windowMin.width, minHeight: Tokens.Size.windowMin.height)
            .onGeometryChange(for: Bool.self) {
                WindowColumns.sidebarFits(width: $0.size.width, inspectorOpen: inspectorOpen)
            } action: {
                sidebarFits = $0
            }
            .background { LaunchRules(store: store, didApply: $didApplyLaunchRules) }
    }

    /// The title of the window for a scope. `deviceName` gives the model of a device link.
    static func title(for scope: FleetFilter.Scope, deviceName: (DaemonID) -> DaemonModel? = { _ in nil }) -> String {
        switch scope {
        case .all: return "All Agents"
        case .needsAttention: return "Needs Attention"
        case .device(let id): return deviceName(id)?.name ?? id.rawValue
        case .repo(let name): return name.isEmpty ? Format.noRepo : name
        case .branch(let repo, let branch): return "\(repo) / \(branch)"
        }
    }

    /// The subtitle of the window: "20 agents, 6 need attention".
    static func subtitle(counts: FleetCounts) -> String {
        let agents = counts.total == 1 ? "1 agent" : "\(counts.total) agents"
        guard counts.attention > 0 else { return agents }
        return "\(agents), \(counts.attention) \(counts.attention == 1 ? "needs" : "need") attention"
    }
}

/// Rule I1: the first card of the first section has the selection at launch.
/// The inspector opens with it in a window of 1280 pt or more. Only this view reads the first key.
private struct LaunchRules: View {
    let store: FleetStore
    @Binding var didApply: Bool
    /// The width of the window, or `nil` before its first layout.
    @State private var width: CGFloat?

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0; apply() }
            .onChange(of: store.firstKey, initial: true) { apply() }
    }

    /// Runs once, when both the first agent and the window width are known.
    /// Reason: the rule reads the width. A guess before the first layout opened the inspector at 900 pt.
    private func apply() {
        guard !didApply, let width, let first = store.firstKey else { return }
        didApply = true
        if store.selection == nil { store.selection = first }
        // The inspector opens after the first fleet frame, so that frame pays only for the fleet (budget B1).
        if width >= FleetWindowView.inspectorWidth {
            let store = store
            store.launch.afterFirstFleetFrame { store.isInspectorPresented = true }
        }
    }
}

/// The toolbar of the window: the sidebar button, the view mode, the harness filter, the inspector button and the
/// filter field.
private struct FleetToolbar: ToolbarContent {
    let store: FleetStore

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            SidebarToggle(store: store)
        }
        ToolbarItem(placement: .principal) {
            // Rule S7: the view mode control sits in the toolbar.
            ViewModePicker(store: store)
        }
        ToolbarItem(placement: .primaryAction) {
            HarnessMenu(store: store)
        }
        ToolbarItem(placement: .primaryAction) {
            InspectorToggle(store: store)
        }
        ToolbarItem(placement: .primaryAction) {
            FilterFieldItem(store: store)
        }
    }
}

/// The sidebar button of the toolbar (Control-Command-S).
private struct SidebarToggle: View {
    let store: FleetStore

    var body: some View {
        Button {
            store.isSidebarHidden.toggle()
        } label: {
            Label("Sidebar", systemImage: "sidebar.leading")
        }
        .help("Show or hide the sidebar (Control-Command-S)")
        .accessibilityLabel(store.isSidebarHidden ? "Show the sidebar" : "Hide the sidebar")
    }
}

/// The inspector button of the toolbar (Control-Command-I).
private struct InspectorToggle: View {
    let store: FleetStore

    var body: some View {
        Button {
            store.isInspectorPresented.toggle()
        } label: {
            Label("Inspector", systemImage: "sidebar.trailing")
        }
        .help("Show or hide the inspector (Control-Command-I)")
        .accessibilityLabel(store.isInspectorPresented ? "Hide the inspector" : "Show the inspector")
    }
}

/// The harness filter of the toolbar. Only this view reads the harness list.
private struct HarnessMenu: View {
    let store: FleetStore

    var body: some View {
        Menu {
            Picker("Harness", selection: selection) {
                Text("Each Harness").tag(String?.none)
                ForEach(store.harnesses, id: \.self) { harness in
                    Text(harness).tag(String?.some(harness))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Harness Filter", systemImage: "line.3.horizontal.decrease")
        }
        .help("Show the agents of one harness")
        .accessibilityLabel("Harness filter")
    }

    private var selection: Binding<String?> {
        let store = store
        return Binding(
            get: { store.harnessFilter },
            set: { harness in store.updateFilter { $0.harness = harness } })
    }
}

/// The 3 columns of the window, placed by `WindowColumns`, with the window title.
/// The window and the pictures off screen use the same view, so a picture shows the real layout.
struct FleetColumnsView: View {
    let store: FleetStore
    /// `false` when the user hid the sidebar or the window is too narrow for it.
    let showsSidebar: Bool

    @AppStorage(WindowColumnsLayout.sidebarWidthKey) private var sidebarWidth = Double(Tokens.Size.sidebar.ideal)
    @AppStorage(WindowColumnsLayout.inspectorWidthKey) private var inspectorWidth = Double(Tokens.Size.inspector.ideal)

    var body: some View {
        let inspectorOpen = store.isInspectorPresented
        WindowColumnsLayout(sidebarWidth: sidebarWidth, inspectorWidth: inspectorWidth) {
            if showsSidebar {
                SidebarColumn(store: store)
                    .layoutValue(key: WindowColumnRole.self, value: .sidebar)
                    .transition(.move(edge: .leading))
                ColumnDivider(name: "Sidebar width", width: $sidebarWidth, range: Tokens.Size.sidebar, growsToTrailing: true)
                    .layoutValue(key: WindowColumnRole.self, value: .sidebarDivider)
                    .transition(.move(edge: .leading))
            }
            WindowTitled(store: store) {
                FleetContentView(store: store)
            }
            .layoutValue(key: WindowColumnRole.self, value: .content)
            if inspectorOpen {
                ColumnDivider(name: "Inspector width", width: $inspectorWidth, range: Tokens.Size.inspector, growsToTrailing: false)
                    .layoutValue(key: WindowColumnRole.self, value: .inspectorDivider)
                    .transition(.move(edge: .trailing))
                InspectorHost(store: store)
                    .layoutValue(key: WindowColumnRole.self, value: .inspector)
                    .transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .background(Tokens.Palette.bgWindow.color)
    }
}

/// The inspector in its own `NSHostingView`.
///
/// Reason: as a part of the window graph, each new selection updated the inspector and then walked the display list
/// of the whole window: about 14 ms of the arrow key with the inspector open. In its own hosting view, a selection
/// change updates only the inspector graph. The hosting view also takes the column width as a hard size, so no
/// inspector content can widen the column.
private struct InspectorHost: NSViewRepresentable {
    let store: FleetStore
    @Environment(\.offscreenPicture) private var offscreenPicture

    func makeNSView(context: Context) -> InspectorHostingView {
        InspectorHostingView(rootView: InspectorHost.root(store: store, offscreenPicture: offscreenPicture))
    }

    func updateNSView(_ view: InspectorHostingView, context: Context) {
        // The store is the same object for the life of the window; only the picture flag can change.
        if view.offscreenPicture != offscreenPicture {
            view.offscreenPicture = offscreenPicture
            view.rootView = InspectorHost.root(store: store, offscreenPicture: offscreenPicture)
        }
    }

    static func root(store: FleetStore, offscreenPicture: Bool) -> InspectorRoot {
        InspectorRoot(store: store, offscreenPicture: offscreenPicture)
    }
}

/// The root view of the inspector hosting view: the inspector with the environment of the window.
struct InspectorRoot: View {
    let store: FleetStore
    let offscreenPicture: Bool

    var body: some View {
        InspectorView(store: store)
            .environment(\.offscreenPicture, offscreenPicture)
    }
}

/// The hosting view of the inspector. It sets no size constraint of its own: the column gives its size.
final class InspectorHostingView: NSHostingView<InspectorRoot> {
    var offscreenPicture = false

    required init(rootView: InspectorRoot) {
        super.init(rootView: rootView)
        offscreenPicture = rootView.offscreenPicture
        sizingOptions = []
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

/// The sidebar column with the system sidebar material. A picture off screen gets an opaque fill instead,
/// because a material behind the window draws nothing into a bitmap.
private struct SidebarColumn: View {
    let store: FleetStore
    @Environment(\.offscreenPicture) private var offscreenPicture

    var body: some View {
        SidebarView(store: store)
            .scrollContentBackground(.hidden)
            .background {
                if offscreenPicture {
                    Tokens.Palette.bgSunken.color
                } else {
                    SidebarMaterial()
                }
            }
    }
}

/// The system sidebar material, as `NSSplitViewController` gives a sidebar.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The window title and subtitle. Only this view reads the scope and the counts.
private struct WindowTitled<Content: View>: View {
    let store: FleetStore
    @ViewBuilder let content: Content

    var body: some View {
        content
            .navigationTitle(FleetWindowView.title(for: store.scope, deviceName: store.daemon))
            .navigationSubtitle(FleetWindowView.subtitle(counts: store.counts))
    }
}

/// The divider between 2 columns: one hairline. A drag on it sets the width of the column at its side.
private struct ColumnDivider: View {
    /// The VoiceOver name of the divider.
    let name: String
    @Binding var width: Double
    let range: (min: CGFloat, ideal: CGFloat, max: CGFloat)
    /// `true` for the sidebar divider: a drag to the trailing side widens the column.
    let growsToTrailing: Bool
    @State private var start: Double?

    /// The width of the drag area. Reason: a hairline of 1 pt is too thin to hit; AppKit split views use about 8 pt.
    static let hitWidth: CGFloat = 8
    /// The change of one VoiceOver increment, in points. Reason: 3 steps cross the sidebar range of 60 pt.
    static let voiceOverStep: Double = 20

    var body: some View {
        Rectangle()
            .fill(Tokens.Palette.borderSubtle.color)
            .overlay {
                Color.clear
                    .frame(width: ColumnDivider.hitWidth)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(drag)
                    .onTapGesture(count: 2) { width = Double(range.ideal) }
            }
            // VoiceOver: one adjustable element, as the divider of an AppKit split view.
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue("\(Int(width.rounded())) points")
            .accessibilityHint("Swipe up or down to resize the column")
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? ColumnDivider.voiceOverStep : -ColumnDivider.voiceOverStep
                width = Double(WindowColumns.clamp(CGFloat(width + step), range))
            }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let base = start ?? width
                if start == nil { start = base }
                let delta = Double(value.translation.width) * (growsToTrailing ? 1 : -1)
                let next = Double(WindowColumns.clamp(CGFloat(base + delta), range))
                if next != width { width = next }
            }
            .onEnded { _ in start = nil }
    }
}

/// The role of one subview of `WindowColumnsLayout`.
nonisolated enum WindowColumnRole: LayoutValueKey {
    case sidebar, sidebarDivider, content, inspectorDivider, inspector

    static let defaultValue = WindowColumnRole.content
}

/// Places the columns of the window with the plan of `WindowColumns`.
/// A sidebar with no room goes off the leading edge, so the content never shrinks below its min width.
struct WindowColumnsLayout: Layout {
    /// The width that the user chose for the sidebar.
    let sidebarWidth: Double
    /// The width that the user chose for the inspector.
    let inspectorWidth: Double

    /// The defaults key of the sidebar width.
    static let sidebarWidthKey = "window.sidebarWidth"
    /// The defaults key of the inspector width.
    static let inspectorWidthKey = "window.inspectorWidth"

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: Tokens.Size.windowDefault)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let roles = subviews.map { $0[WindowColumnRole.self] }
        let plan = columns(width: bounds.width, roles: roles)
        let height = bounds.height
        var x = bounds.minX
        func place(_ subview: LayoutSubview, width: CGFloat, at left: CGFloat) {
            subview.place(
                at: CGPoint(x: left, y: bounds.minY), anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: height))
        }
        for (subview, role) in zip(subviews, roles) {
            switch role {
            case .sidebar:
                let width = plan.sidebar ?? Tokens.Size.sidebar.min
                place(subview, width: width, at: plan.sidebar == nil ? bounds.minX - width - WindowColumns.divider : x)
                if plan.sidebar != nil { x += width }
            case .sidebarDivider:
                place(subview, width: WindowColumns.divider, at: plan.sidebar == nil ? bounds.minX - WindowColumns.divider : x)
                if plan.sidebar != nil { x += WindowColumns.divider }
            case .content:
                place(subview, width: plan.content, at: x)
                x += plan.content
            case .inspectorDivider:
                place(subview, width: WindowColumns.divider, at: x)
                x += WindowColumns.divider
            case .inspector:
                place(subview, width: plan.inspector ?? Tokens.Size.inspector.min, at: x)
                x += plan.inspector ?? 0
            }
        }
    }

    /// The plan for the subviews that the body gives.
    func columns(width: CGFloat, roles: [WindowColumnRole]) -> WindowColumns {
        WindowColumns.plan(
            width: width, showsSidebar: roles.contains(.sidebar), inspectorOpen: roles.contains(.inspector),
            sidebarWidth: CGFloat(sidebarWidth), inspectorWidth: CGFloat(inspectorWidth))
    }
}

/// The filter field of the toolbar. It is the only view of the window that reads the filter text.
/// Reason: `.searchable` changes the environment of the whole window on each key, and each text of the window
/// then resolves again: about 46 ms for each key with 200 agents. An `NSSearchField` changes nothing.
private struct FilterFieldItem: View {
    let store: FleetStore

    /// The width of the field. Reason: the width of the system search field of a toolbar.
    static let width: CGFloat = 200

    var body: some View {
        FilterField(store: store, text: store.filterText, focusRequests: store.filterFocusRequests)
            .frame(width: FilterFieldItem.width)
    }
}

/// An `NSSearchField` that writes each change of its text to `FleetStore.filterText`.
private struct FilterField: NSViewRepresentable {
    let store: FleetStore
    /// The text of the store. A change from outside (Clear Filter) sets the field.
    let text: String
    /// The focus requests of the store. A new request moves the keyboard focus to the field.
    let focusRequests: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store, focusRequests: focusRequests)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = FilterSearchField()
        // the field shows the "⌘K" hint of the palette slot.
        field.placeholderString = "Filter agents  ⌘K"
        field.setAccessibilityLabel("Filter agents")
        field.stringValue = text
        field.delegate = context.coordinator
        // The clear button and the Escape key send the action, not a text change.
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.store = store
        if field.stringValue != text { field.stringValue = text }
        if focusRequests != context.coordinator.focusRequests {
            context.coordinator.focusRequests = focusRequests
            (field as? FilterSearchField)?.acceptsFocus = true
            field.window?.makeFirstResponder(field)
        }
    }

    /// The delegate and the target of the field.
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var store: FleetStore
        var focusRequests: Int

        init(store: FleetStore, focusRequests: Int) {
            self.store = store
            self.focusRequests = focusRequests
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            changed(field)
        }

        @objc func changed(_ field: NSSearchField) {
            FleetTrace.input("filter") {
                if store.filterText != field.stringValue { store.filterText = field.stringValue }
            }
        }
    }
}

/// The search field of the filter. It refuses the keyboard focus until the user asks for it.
///
/// Reason: AppKit gives the first key view of a new window the focus, and the toolbar field is the first one.
/// The fleet must have the focus at launch, so the arrow keys move the selection at once.
/// A click, Command-F (`FleetStore.focusFilter`) or Tab from the fleet turns the focus on for good.
final class FilterSearchField: NSSearchField {
    /// `false` until the user asks for the field.
    var acceptsFocus = false

    override var acceptsFirstResponder: Bool {
        guard acceptsFocus || FilterSearchField.isUserRequest(NSApp?.currentEvent) else { return false }
        acceptsFocus = true
        return super.acceptsFirstResponder
    }

    override func mouseDown(with event: NSEvent) {
        acceptsFocus = true
        super.mouseDown(with: event)
    }

    /// `true` for an event of the user that moves the focus: a click or the Tab key.
    static func isUserRequest(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return true
        case .keyDown: return event.keyCode == tabKeyCode
        default: return false
        }
    }

    /// The virtual key code of Tab (kVK_Tab of the Carbon headers).
    static let tabKeyCode: UInt16 = 48
}

/// The 3 columns of the window with no toolbar, for a picture off screen.
/// It uses the same layout as the window, so the picture shows the real column widths.
public struct FleetSnapshotView: View {
    let store: FleetStore

    /// Creates the view.
    public init(store: FleetStore) {
        self.store = store
    }

    public var body: some View {
        FleetColumnsView(store: store, showsSidebar: !store.isSidebarHidden)
            // The palette as the window shows it.
            .overlay { FleetPaletteHost(store: store) }
            .environment(\.offscreenPicture, true)
    }
}

/// An empty view that gives its window's display link to the frame driver.
/// The display link follows the screen of the window, so the frames match its refresh rate.
struct FrameClockView: NSViewRepresentable {
    let frames: FleetFrameDriver

    func makeNSView(context: Context) -> FrameClockNSView {
        FrameClockNSView(frames: frames)
    }

    func updateNSView(_ view: FrameClockNSView, context: Context) {}

    static func dismantleNSView(_ view: FrameClockNSView, coordinator: ()) {
        view.frames.detach()
    }
}

/// The view of `FrameClockView`. It attaches the display link when it enters a window.
final class FrameClockNSView: NSView {
    let frames: FleetFrameDriver

    init(frames: FleetFrameDriver) {
        self.frames = frames
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            frames.attach(to: self)
        } else {
            frames.detach()
        }
    }
}
