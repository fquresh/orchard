// The timeline view: an AppKit NSTableView on a ring buffer of 10,000 lines.
// The stream fills a TimelineFeed off the main actor. The table takes the feed one time for each display frame.
import AppKit
import OrchCore
import SwiftUI

/// The table side of a timeline. The controller calls it after each change of the buffer.
protocol TimelineTableDriver: AnyObject {
    /// Updates the rows. `isFollowing` asks for a scroll to the newest line.
    func apply(_ change: TimelineBuffer.Change, isFollowing: Bool)
    /// Entries wait in the feed. The driver takes them at the next display frame.
    /// - Returns: `false` when the driver has no display frame to wait for. The controller then takes them at once.
    func requestFrame() -> Bool
    /// Scrolls to the newest line.
    func scrollToEnd()
}

/// The state of one timeline view: the lines, the follow rule and the stream of the agent that it shows.
///
/// Guarantees:
/// - The view holds at most `capacity` lines.
/// - `flush` is the one place that moves entries from the feed to the table.
/// - One stream is open at most. `attach` closes the stream of the agent before.
@Observable
public final class TimelineController {
    /// The entry point of the stream. Safe to fill from each thread.
    public let feed: TimelineFeed
    /// The count of lines in the view.
    public private(set) var lineCount = 0
    /// The count of lines that arrived while the user reads older lines.
    public private(set) var unseen = 0
    /// `true` while the view scrolls to each new line.
    public private(set) var isFollowing = true

    @ObservationIgnored public private(set) var buffer: TimelineBuffer
    @ObservationIgnored private var follow = TimelineFollow()
    @ObservationIgnored weak var driver: (any TimelineTableDriver)?
    @ObservationIgnored private var source: (any TimelineSource)?
    @ObservationIgnored private var token: TimelineToken?
    @ObservationIgnored private var key: AgentKey?

    /// Creates a controller with an empty view.
    public init(capacity: Int = TimelineFeed.defaultCapacity) {
        feed = TimelineFeed(capacity: capacity)
        buffer = TimelineBuffer(capacity: capacity)
        feed.setWakeHandler { [weak self] in
            Task { @MainActor in self?.pendingArrived() }
        }
    }

    /// Shows the timeline of an agent: closes the stream that is open, clears the view, and opens the new stream.
    /// A second call for the same agent and the same source changes nothing.
    public func attach(to source: (any TimelineSource)?, key: AgentKey) {
        if self.key == key, self.source === source, token != nil || source == nil { return }
        detach()
        self.key = key
        self.source = source
        feed.reset()
        token = source?.openTimeline(for: key, into: feed)
        flush()
    }

    /// Closes the stream. The lines stay until the next `attach`.
    public func detach() {
        if let token { source?.closeTimeline(token) }
        token = nil
        source = nil
        key = nil
    }

    /// Moves each entry that waits from the feed to the view. The display link calls it one time for each frame.
    public func flush() {
        let pending = feed.take()
        guard !pending.isEmpty else { return }
        if pending.cleared { follow.reset() }
        let change = buffer.apply(pending)
        if !pending.cleared { follow.appended(pending.entries.count) }
        driver?.apply(change, isFollowing: follow.isFollowing)
        publish()
    }

    /// The user scrolled the table.
    func userScrolled(distanceFromBottom: CGFloat) {
        follow.userScrolled(distanceFromBottom: distanceFromBottom)
        publish()
    }

    /// The user asked for the newest line.
    public func resumeFollowing() {
        follow.resume()
        driver?.scrollToEnd()
        publish()
    }

    private func pendingArrived() {
        if driver?.requestFrame() != true { flush() }
    }

    private func publish() {
        if lineCount != buffer.count { lineCount = buffer.count }
        if unseen != follow.unseen { unseen = follow.unseen }
        if isFollowing != follow.isFollowing { isFollowing = follow.isFollowing }
    }
}

/// The AppKit table of a timeline.
struct TimelineTableView: NSViewRepresentable {
    let controller: TimelineController
    let timeZone: TimeZone

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller, timeZone: timeZone)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Tokens.Size.timelineRowHeight
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = false
        table.selectionHighlightStyle = .none
        table.allowsColumnResizing = false
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.backgroundColor = Tokens.Palette.bgWindow.nsColor
        table.gridStyleMask = []
        table.setAccessibilityLabel("Timeline")
        let column = NSTableColumn(identifier: TimelineRowView.columnID)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Tokens.Palette.bgWindow.nsColor
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.install(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(timeZone: timeZone)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    /// The data source of the table and the owner of the display link.
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, TimelineTableDriver {
        private let controller: TimelineController
        private var timeZone: TimeZone
        private weak var table: NSTableView?
        private weak var scroll: NSScrollView?
        private var link: CADisplayLink?
        private var boundsObserver: (any NSObjectProtocol)?
        /// `true` while this object scrolls the table. Such a scroll is not a scroll of the user.
        private var isProgrammaticScroll = false
        private var lastClipSize = CGSize.zero

        init(controller: TimelineController, timeZone: TimeZone) {
            self.controller = controller
            self.timeZone = timeZone
        }

        func install(table: NSTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            controller.driver = self
            // The display link follows the display of the view. It runs only while entries wait.
            let link = scroll.displayLink(target: self, selector: #selector(displayFrame(_:)))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            self.link = link
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.clipBoundsChanged() }
            }
            controller.flush()
            table.reloadData()
            scrollToEnd()
        }

        func uninstall() {
            link?.invalidate()
            link = nil
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            boundsObserver = nil
            if controller.driver === self { controller.driver = nil }
        }

        func update(timeZone: TimeZone) {
            if timeZone != self.timeZone {
                self.timeZone = timeZone
                table?.reloadData()
            }
            controller.flush()
            if controller.isFollowing { scrollToEnd() }
        }

        @objc private func displayFrame(_ link: CADisplayLink) {
            controller.flush()
            if !controller.feed.hasPending { link.isPaused = true }
        }

        // MARK: TimelineTableDriver

        func requestFrame() -> Bool {
            // A view with no window gets no display frame. A picture off screen is such a view.
            guard let link, let window = scroll?.window, window.isVisible else { return false }
            link.isPaused = false
            return true
        }

        func apply(_ change: TimelineBuffer.Change, isFollowing: Bool) {
            guard let table, let scroll else { return }
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }
            if change.reloadAll {
                table.reloadData()
            } else if !change.isEmpty {
                let clip = scroll.contentView
                let offset = clip.bounds.origin.y
                let count = controller.buffer.count
                table.beginUpdates()
                if change.removedFromTop > 0 {
                    table.removeRows(at: IndexSet(integersIn: 0..<change.removedFromTop), withAnimation: [])
                }
                if change.appended > 0 {
                    table.insertRows(at: IndexSet(integersIn: (count - change.appended)..<count), withAnimation: [])
                }
                table.endUpdates()
                if !isFollowing, change.removedFromTop > 0 {
                    // The user reads older lines. Keep these lines at the same place on the screen.
                    let y = max(0, offset - CGFloat(change.removedFromTop) * table.rowHeight)
                    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                    scroll.reflectScrolledClipView(clip)
                }
            }
            if isFollowing { scrollToEndNow() }
        }

        func scrollToEnd() {
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }
            scrollToEndNow()
        }

        private func scrollToEndNow() {
            guard let table, table.numberOfRows > 0 else { return }
            table.scrollRowToVisible(table.numberOfRows - 1)
        }

        private func clipBoundsChanged() {
            guard let scroll, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            if clip.bounds.size != lastClipSize {
                // A new size of the view is not a scroll of the user. Keep the newest line in view.
                lastClipSize = clip.bounds.size
                if controller.isFollowing { scrollToEnd() }
                return
            }
            guard !isProgrammaticScroll else { return }
            controller.userScrolled(distanceFromBottom: document.frame.height - clip.bounds.maxY)
        }

        // MARK: NSTableViewDataSource, NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            controller.buffer.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let entry = controller.buffer.entry(at: row) else { return nil }
            let view =
                tableView.makeView(withIdentifier: TimelineRowView.viewID, owner: nil) as? TimelineRowView ?? TimelineRowView()
            view.show(entry, timeZone: timeZone)
            return view
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            false
        }
    }
}

/// One row of the timeline table: the time, the kind and the text of the event.
final class TimelineRowView: NSView {
    static let columnID = NSUserInterfaceItemIdentifier("timeline.column")
    static let viewID = NSUserInterfaceItemIdentifier("timeline.row")

    /// The width of the time field. Reason: fits "16:27:51" in 11 pt monospaced digits.
    static let timeWidth: CGFloat = 58
    /// The width of the kind field. Reason: fits "Permission" in 11 pt semibold text.
    static let kindWidth: CGFloat = 68

    private let time = NSTextField(labelWithString: "")
    private let kind = NSTextField(labelWithString: "")
    private let text = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = TimelineRowView.viewID
        time.font = .monospacedDigitSystemFont(ofSize: Tokens.TypeSize.sub, weight: .regular)
        time.textColor = Tokens.Palette.textSecondary.nsColor
        kind.font = .systemFont(ofSize: Tokens.TypeSize.sub, weight: .semibold)
        kind.textColor = Tokens.Palette.textSecondary.nsColor
        text.font = .systemFont(ofSize: Tokens.TypeSize.callout)
        text.textColor = Tokens.Palette.textPrimary.nsColor
        for field in [time, kind, text] {
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(field)
        }
        NSLayoutConstraint.activate([
            time.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Tokens.Space.s4),
            time.widthAnchor.constraint(equalToConstant: TimelineRowView.timeWidth),
            time.centerYAnchor.constraint(equalTo: centerYAnchor),
            kind.leadingAnchor.constraint(equalTo: time.trailingAnchor, constant: Tokens.Space.s3),
            kind.widthAnchor.constraint(equalToConstant: TimelineRowView.kindWidth),
            kind.firstBaselineAnchor.constraint(equalTo: time.firstBaselineAnchor),
            text.leadingAnchor.constraint(equalTo: kind.trailingAnchor, constant: Tokens.Space.s3),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Tokens.Space.s4),
            text.firstBaselineAnchor.constraint(equalTo: time.firstBaselineAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    /// Shows one entry.
    func show(_ entry: TimelineEntry, timeZone: TimeZone) {
        let clock = entry.tsMs.map { Format.clockSeconds(ms: $0, timeZone: timeZone) } ?? ""
        time.stringValue = clock
        kind.stringValue = entry.kind
        text.stringValue = entry.text
        toolTip = entry.text
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel([clock, entry.kind, entry.text].filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

/// The Timeline tab of the inspector: the table, and a footer with the line count and the follow state.
struct TimelinePane: View {
    let agent: AgentModel
    let store: FleetStore
    @State private var controller = TimelineController()

    /// The height of the footer. Reason: the smallest click target of the app.
    static let footerHeight = Tokens.Size.clickTarget + Tokens.Space.s2

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                TimelineTableView(controller: controller, timeZone: store.clock.timeZone)
                if controller.lineCount == 0 {
                    Text(TimelinePane.emptyText(hasSource: store.timelineSource != nil, isStale: agent.isStale))
                        .font(Typeface.callout)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .multilineTextAlignment(.center)
                        .padding(Tokens.Space.s5)
                }
            }
            Hairline()
            HStack(spacing: Tokens.Space.s3) {
                Text(controller.lineCount == 1 ? "1 line" : "\(controller.lineCount) lines")
                    .font(Typeface.subDigits)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                Spacer(minLength: Tokens.Space.s3)
                if controller.isFollowing {
                    Text("Follows new lines")
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textTertiary.color)
                } else {
                    Button(TimelinePane.jumpTitle(unseen: controller.unseen)) { controller.resumeFollowing() }
                        .buttonStyle(.link)
                        .font(Typeface.sub)
                        .accessibilityHint("Scrolls to the newest line and follows new lines")
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Tokens.Space.s4)
            .frame(height: TimelinePane.footerHeight)
            .background(Tokens.Palette.bgWindow.color)
        }
        .onChange(of: agent.key, initial: true) { _, key in
            controller.attach(to: store.timelineSource, key: key)
        }
        .onDisappear { controller.detach() }
    }

    static func emptyText(hasSource: Bool, isStale: Bool) -> String {
        if !hasSource { return "No timeline source.\nThe app has no link to a daemon." }
        if isStale { return "The link is not live.\nThe timeline shows when the link is live again." }
        return "No timeline lines yet."
    }

    static func jumpTitle(unseen: Int) -> String {
        switch unseen {
        case 0: return "Jump to Latest"
        case 1: return "1 new line - Jump to Latest"
        default: return "\(unseen) new lines - Jump to Latest"
        }
    }
}
