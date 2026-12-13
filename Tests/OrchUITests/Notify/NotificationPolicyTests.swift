// The notification rules: one for each new item, at most one each 10 s for one agent, none for old items.
import Foundation
import Testing

@testable import OrchUI

@Suite("Notification policy")
struct NotificationPolicyTests {
    let now = referenceDate

    @Test("a new item posts once, and the same item never posts again")
    func newItemOnce() {
        var policy = NotificationPolicy()
        let item = entry("1", age: 5)
        #expect(policy.evaluate(items: [item], now: now, enabled: true).post == [item])
        #expect(policy.evaluate(items: [item], now: now.addingTimeInterval(60), enabled: true).post.isEmpty)
    }

    @Test("a second item of one agent inside 10 s waits, and posts when the gap has passed")
    func rateLimit() {
        var policy = NotificationPolicy()
        let first = entry("1", agent: "a", age: 2)
        let second = AttentionEntry(
            id: "2", agentID: "a", agentName: "auth-fixes", harness: "Claude Code", reason: .question, detail: "Which port?",
            since: now.addingTimeInterval(1))
        #expect(policy.evaluate(items: [first], now: now, enabled: true).post == [first])

        let early = policy.evaluate(items: [first, second], now: now.addingTimeInterval(3), enabled: true)
        #expect(early.post.isEmpty)
        #expect(early.wakeAt == now.addingTimeInterval(NotificationPolicy.minGap))

        let justBefore = policy.evaluate(items: [first, second], now: now.addingTimeInterval(9.9), enabled: true)
        #expect(justBefore.post.isEmpty)

        let onTime = policy.evaluate(items: [first, second], now: now.addingTimeInterval(10), enabled: true)
        #expect(onTime.post == [second])
        #expect(onTime.wakeAt == nil)
    }

    @Test("2 new items of one agent in one look post one now and one 10 s later")
    func burstOfOneAgent() {
        var policy = NotificationPolicy()
        let a = AttentionEntry(id: "a", agentID: "x", agentName: "n", harness: "", reason: .permission, detail: "", since: now.addingTimeInterval(-5))
        let b = AttentionEntry(id: "b", agentID: "x", agentName: "n", harness: "", reason: .permission, detail: "", since: now.addingTimeInterval(-4))
        let plan = policy.evaluate(items: [b, a], now: now, enabled: true)
        #expect(plan.post == [a], "the oldest first")
        #expect(plan.wakeAt == now.addingTimeInterval(NotificationPolicy.minGap))
        let later = policy.evaluate(items: [a, b], now: now.addingTimeInterval(10), enabled: true)
        #expect(later.post == [b])
    }

    @Test("the limit counts each agent apart")
    func agentsApart() {
        var policy = NotificationPolicy()
        let a = entry("1", agent: "a", age: 1), b = entry("2", agent: "b", age: 1)
        #expect(Set(policy.evaluate(items: [a, b], now: now, enabled: true).post.map(\.id)) == ["1", "2"])
    }

    @Test("an item that waited long before the first look gets no notification")
    func oldItemSkipped() {
        var policy = NotificationPolicy()
        let old = entry("1", age: NotificationPolicy.maxItemAge + 1)
        let edge = entry("2", age: NotificationPolicy.maxItemAge)
        let plan = policy.evaluate(items: [old, edge], now: now, enabled: true)
        #expect(plan.post == [edge])
        #expect(policy.evaluate(items: [old], now: now.addingTimeInterval(1), enabled: true).post.isEmpty, "never later")
    }

    @Test("with the preference off nothing posts, and the items stay handled after the switch")
    func disabled() {
        var policy = NotificationPolicy()
        let item = entry("1", age: 1)
        #expect(policy.evaluate(items: [item], now: now, enabled: false).post.isEmpty)
        #expect(policy.evaluate(items: [item], now: now.addingTimeInterval(1), enabled: true).post.isEmpty)
        let fresh = entry("2", age: 1)
        #expect(policy.evaluate(items: [item, fresh], now: now.addingTimeInterval(1), enabled: true).post == [fresh])
    }

    @Test("an item that is gone is withdrawn once, and a new request with a new id posts again")
    func withdrawAndReopen() {
        var policy = NotificationPolicy()
        let item = entry("1", agent: "a", age: 1)
        _ = policy.evaluate(items: [item], now: now, enabled: true)
        let gone = policy.evaluate(items: [], now: now.addingTimeInterval(1), enabled: true)
        #expect(gone.withdraw == ["1"])
        #expect(policy.evaluate(items: [], now: now.addingTimeInterval(2), enabled: true).withdraw.isEmpty)
        let next = entry("2", agent: "a", age: 1)
        let plan = policy.evaluate(items: [next], now: now.addingTimeInterval(20), enabled: true)
        #expect(plan.post == [next])
    }

    @Test("an item that was never posted is not withdrawn")
    func noWithdrawForSkipped() {
        var policy = NotificationPolicy()
        _ = policy.evaluate(items: [entry("1", age: 1_000)], now: now, enabled: true)
        #expect(policy.evaluate(items: [], now: now.addingTimeInterval(1), enabled: true).withdraw.isEmpty)
    }
}
