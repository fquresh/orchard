// The menu bar item: an NSStatusItem with the count of "Needs you", and a popover with the queue.
import AppKit
import SwiftUI

/// Owns the status item and its popover.
///
/// The popover content is built once at `start()` and kept. A click only shows it, so the open time does not
@MainActor
public final class MenuBarController: NSObject, NSPopoverDelegate {
    private let source: any AttentionSource
    private let openFleet: (() -> Void)?
    private(set) var statusItem: NSStatusItem?
    private(set) var popover: NSPopover?
    private var hostingView: PopoverHostingView<AttentionPopoverView>?
    private var loop: ObservationLoop<AttentionTally>?
    private var sizeLoop: ObservationLoop<Int>?
    private var lastAppearance: StatusItemAppearance?
    /// The model of the popover. It stays alive for the life of the controller.
    public let model: AttentionQueueModel

    /// Creates the controller. `openFleet` shows the fleet window; the footer button of the popover calls it.
    public init(source: any AttentionSource, openFleet: (() -> Void)? = nil) {
        self.source = source
        self.openFleet = openFleet
        model = AttentionQueueModel(source: source)
        super.init()
        model.closePopover = { [weak self] in self?.closePopover() }
    }

    /// Adds the status item and starts to follow the source.
    public func start() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.behavior = []
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.imagePosition = .imageLeading
        }
        statusItem = item

        model.start()
        let view = PopoverHostingView(rootView: AttentionPopoverView(model: model, openFleet: openFleet.map { open in
            { [weak self] in
                self?.closePopover()
                open()
            }
        }))
        view.model = model
        hostingView = view
        let controller = NSViewController()
        controller.view = view
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = controller
        popover.delegate = self
        self.popover = popover

        let source = self.source
        loop = ObservationLoop(
            read: { source.tally },
            apply: { [weak self] tally in self?.update(StatusItemAppearance(tally)) })
        // The popover is as tall as its rows. The height changes only when the count of rows changes.
        let model = self.model
        sizeLoop = ObservationLoop(
            read: { model.rows.count },
            apply: { [weak self] count in
                self?.popover?.contentSize = NSSize(width: PopoverMetrics.width, height: PopoverMetrics.height(rows: count))
            })
    }

    /// Removes the status item and stops.
    public func stop() {
        loop?.cancel()
        loop = nil
        sizeLoop?.cancel()
        sizeLoop = nil
        model.stop()
        closePopover()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        popover = nil
        hostingView = nil
        lastAppearance = nil
    }

    /// Shows the popover below the status item. A second call closes it.
    public func togglePopover() {
        if popover?.isShown == true { closePopover() } else { showPopover() }
    }

    @objc private func togglePopover(_ sender: Any?) {
        togglePopover()
    }

    private func showPopover() {
        guard let popover, let button = statusItem?.button, let hostingView else { return }
        let saved = UserDefaults.standard.string(forKey: OrchardTheme.key) ?? ""
        let currentTheme = OrchardTheme(rawValue: saved) ?? .orchard
        popover.appearance = NSAppearance(named: currentTheme == .light ? .aqua : .darkAqua)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // The keys go to the list, not to a button.
        hostingView.window?.makeFirstResponder(hostingView)
    }

    private func closePopover() {
        popover?.performClose(nil)
    }

    /// Updates the image and the title of the item, when the look changed.
    private func update(_ appearance: StatusItemAppearance) {
        guard appearance != lastAppearance, let button = statusItem?.button else { return }
        lastAppearance = appearance
        button.image = StatusItemImage.make(appearance)
        button.attributedTitle = NSAttributedString(
            string: appearance.title.map { " " + $0 } ?? "",
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)])
        button.setAccessibilityLabel(appearance.accessibilityLabel)
        button.toolTip = appearance.accessibilityLabel
    }
}
