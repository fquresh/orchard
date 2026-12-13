// The rules that decide when a notification posts: one for each new item, at most one each 10 s for one agent.
// The policy is a pure value type. The caller gives it the time, so a test needs no clock and no sleep.
import Foundation

/// What the notifier does after one look at the open items.
public nonisolated struct NotificationPlan: Sendable, Equatable {
    /// The items that get a notification now, in queue order.
    public var post: [AttentionEntry] = []
    /// The ids of the items that are gone. Their delivered notifications leave the notification center.
    public var withdraw: [String] = []
    /// The time of the next look, when an item waits for the rate limit. `nil` when nothing waits.
    public var wakeAt: Date?
}

/// The notification rules as a state machine.
public nonisolated struct NotificationPolicy: Sendable {
    /// The shortest time between 2 notifications of one agent, in seconds.
    ///
    public static let minGap: TimeInterval = 10
    /// The oldest item that still gets a notification, in seconds.
    /// Reason: at launch the first sync lists items that waited long. The user knows them or sees them in the
    /// menu bar. A notification of an old item is noise. The menu bar and the Dock badge still count it.
    public static let maxItemAge: TimeInterval = 120

    /// The items that the policy has handled: posted, or skipped as old, or skipped while notifications were off.
    private var handled: Set<String> = []
    /// The items with a delivered notification.
    private var delivered: Set<String> = []
    /// The time of the last notification of each agent.
    private var lastPost: [String: Date] = [:]

    /// Creates a policy with no history.
    public init() {}

    /// Looks at the open items at `now` and returns what to do.
    ///
    /// - Parameter enabled: with `false` the policy posts nothing and marks each item as handled,
    ///   so a later switch to `true` does not post the items of the time in between.
    public mutating func evaluate(items: [AttentionEntry], now: Date, enabled: Bool) -> NotificationPlan {
        var plan = NotificationPlan()
        let open = Set(items.map(\.id))

        plan.withdraw = delivered.subtracting(open).sorted()
        delivered.subtract(plan.withdraw)
        handled.formIntersection(open)
        lastPost = lastPost.filter { now.timeIntervalSince($0.value) < Self.minGap }

        var agentsPostedNow: Set<String> = []
        for item in items.sorted(by: AttentionEntry.queueOrder) where !handled.contains(item.id) {
            guard enabled, now.timeIntervalSince(item.since) <= Self.maxItemAge else {
                handled.insert(item.id)
                continue
            }
            // One notification for each agent in one look, and none inside the gap. The item waits.
            if agentsPostedNow.contains(item.agentID) {
                plan.wakeAt = earliest(plan.wakeAt, now.addingTimeInterval(Self.minGap))
            } else if let last = lastPost[item.agentID] {
                plan.wakeAt = earliest(plan.wakeAt, last.addingTimeInterval(Self.minGap))
            } else {
                plan.post.append(item)
                agentsPostedNow.insert(item.agentID)
                lastPost[item.agentID] = now
                handled.insert(item.id)
                delivered.insert(item.id)
            }
        }
        return plan
    }

    private func earliest(_ current: Date?, _ candidate: Date) -> Date {
        current.map { min($0, candidate) } ?? candidate
    }
}
