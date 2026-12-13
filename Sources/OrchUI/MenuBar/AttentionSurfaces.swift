// The three attention surfaces as one object: the app creates it once and calls `start()`.
import AppKit

/// The menu bar item, the notifications and the Dock badge, all on one `AttentionSource`.
@MainActor
public final class AttentionSurfaces {
    private let menuBar: MenuBarController
    private let notifier: AttentionNotifier
    private let dockBadge: DockBadgeController

    /// Creates the surfaces. Nothing shows until `start()`.
    ///
    /// - Parameters:
    ///   - source: the data and the actions.
    ///   - openFleet: shows the fleet window. The popover footer calls it.
    ///   - defaults: holds the notification preference.
    public init(source: any AttentionSource, openFleet: (() -> Void)? = nil, defaults: UserDefaults = .standard) {
        menuBar = MenuBarController(source: source, openFleet: openFleet)
        notifier = AttentionNotifier(source: source, client: SystemNotificationClient(), defaults: defaults)
        dockBadge = DockBadgeController(source: source, target: NSApplication.shared.dockTile)
    }

    /// Starts the status item, the notifier and the Dock badge. The permission prompt does not show here.
    public func start() {
        menuBar.start()
        notifier.start()
        dockBadge.start()
    }

    /// Stops the 3 surfaces and removes the status item and the badge.
    public func stop() {
        dockBadge.stop()
        notifier.stop()
        menuBar.stop()
    }

    /// Opens or closes the popover. A menu command or a key can call it.
    public func togglePopover() {
        menuBar.togglePopover()
    }
}
