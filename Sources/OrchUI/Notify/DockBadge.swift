// The Dock badge: the count of "Needs you", the same number as the menu bar item.
import AppKit

/// The place that shows a badge text. The Dock tile is the real one; a test gives a fake.
@MainActor
public protocol DockBadgeTarget: AnyObject {
    /// The badge text, or `nil` for no badge.
    var badgeLabel: String? { get set }
}

extension NSDockTile: DockBadgeTarget {}

/// The text of the Dock badge.
public nonisolated enum DockBadge {
    /// The largest count that the badge shows as a number. Reason: the Dock tile has little room.
    public static let maxShownCount = 99

    /// The badge text for a count. 0 gives `nil`, so the badge disappears.
    public static func label(needsYou count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > maxShownCount ? "\(maxShownCount)+" : "\(count)"
    }
}

/// Keeps the Dock badge equal to the count of "Needs you" of a source.
@MainActor
public final class DockBadgeController {
    private let source: any AttentionSource
    private let target: any DockBadgeTarget
    private var loop: ObservationLoop<Int>?

    /// Creates the controller. Use `NSApplication.shared.dockTile` as `target` in the app.
    public init(source: any AttentionSource, target: any DockBadgeTarget) {
        self.source = source
        self.target = target
    }

    /// Starts to follow the source.
    public func start() {
        guard loop == nil else { return }
        let source = self.source
        loop = ObservationLoop(
            read: { source.tally.needsYou },
            apply: { [weak self] count in
                guard let self else { return }
                let label = DockBadge.label(needsYou: count)
                if self.target.badgeLabel != label { self.target.badgeLabel = label }
            })
    }

    /// Stops and removes the badge.
    public func stop() {
        loop?.cancel()
        loop = nil
        target.badgeLabel = nil
    }
}
