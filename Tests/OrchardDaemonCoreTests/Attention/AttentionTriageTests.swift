import OrchCore
import Testing

@testable import OrchardDaemonCore

/// Seen, snooze and mute are pure state. Each test gives the time.
@Suite("Attention triage")
struct AttentionTriageTests {
    private func item(
        _ id: String = "att:1", agent: String = "cc:a1", kind: AttentionReason = .suspect, confidence: Confidence = .medium,
        openedMs: Int64 = attentionT0, revision: Int = 0
    ) -> AttentionItem {
        AttentionItem(
            id: id, agent: agent, kind: kind, reason: "Loop? `swift test` 5x", openedMs: openedMs, confidence: confidence,
            revision: revision)
    }

    @Test("a fresh item is active")
    func active() {
        let triage = AttentionTriage()
        #expect(triage.visibility(of: item(), nowMs: attentionT0) == .active)
    }

    @Test("seen: a suspect item becomes seen, and a change of the item makes it active again")
    func seen() {
        var triage = AttentionTriage()
        let first = item()
        let applied1 = triage.markSeen(first)
        #expect(applied1)
        #expect(triage.visibility(of: first, nowMs: attentionT0) == .seen)
        var changed = first
        changed.revision = 1
        #expect(triage.visibility(of: changed, nowMs: attentionT0) == .active)
        triage.clearSeen(itemID: first.id)
        #expect(triage.visibility(of: first, nowMs: attentionT0) == .active)
    }

    @Test("seen: a blocked item cannot be marked seen")
    func seenBlocked() {
        var triage = AttentionTriage()
        let request = item(kind: .permission, confidence: .high)
        let applied2 = triage.markSeen(request)
        #expect(!applied2)
        #expect(triage.visibility(of: request, nowMs: attentionT0) == .active)
    }

    @Test("snooze 15 min: snoozed until the time, active at the time")
    func snooze15() {
        var triage = AttentionTriage()
        let it = item()
        let applied3 = triage.snooze(it, span: .fifteenMinutes, nowMs: attentionT0)
        #expect(applied3)
        let until = attentionT0 + 15 * attentionMinute
        #expect(triage.visibility(of: it, nowMs: attentionT0) == .snoozed(untilMs: until))
        #expect(triage.visibility(of: it, nowMs: until - 1) == .snoozed(untilMs: until))
        #expect(triage.visibility(of: it, nowMs: until) == .active)
    }

    @Test("snooze 1 h: snoozed until the time, active at the time")
    func snooze1h() {
        var triage = AttentionTriage()
        let it = item()
        let applied4 = triage.snooze(it, span: .oneHour, nowMs: attentionT0)
        #expect(applied4)
        let until = attentionT0 + 60 * attentionMinute
        #expect(triage.visibility(of: it, nowMs: until - 1) == .snoozed(untilMs: until))
        #expect(triage.visibility(of: it, nowMs: until) == .active)
    }

    @Test("snooze until next change: the item returns when its revision changes")
    func snoozeUntilChange() {
        var triage = AttentionTriage()
        let it = item()
        let applied5 = triage.snooze(it, span: .untilChange, nowMs: attentionT0)
        #expect(applied5)
        #expect(triage.visibility(of: it, nowMs: attentionT0 + 5 * 60 * attentionMinute) == .snoozed(untilMs: nil))
        var changed = it
        changed.revision = 1
        #expect(triage.visibility(of: changed, nowMs: attentionT0 + attentionMinute) == .active)
    }

    @Test("snooze until next change: a blocked item returns after 24 h")
    func snoozeBlockedCap() {
        var triage = AttentionTriage()
        let request = item(kind: .permission, confidence: .high)
        let applied6 = triage.snooze(request, span: .untilChange, nowMs: attentionT0)
        #expect(applied6)
        let cap = attentionT0 + AttentionThresholds.maxBlockedSnoozeMs
        #expect(triage.visibility(of: request, nowMs: cap - 1) == .snoozed(untilMs: cap))
        #expect(triage.visibility(of: request, nowMs: cap) == .active)
    }

    @Test("snooze: a higher tier wakes the item at once")
    func snoozeEscalation() {
        var triage = AttentionTriage()
        let medium = item(confidence: .medium)
        #expect(medium.priority == .review)
        let applied7 = triage.snooze(medium, span: .oneHour, nowMs: attentionT0)
        #expect(applied7)
        var high = medium
        high.confidence = .high
        high.priority = .broken
        high.revision = 1
        #expect(triage.visibility(of: high, nowMs: attentionT0 + attentionMinute) == .active)
        // The same tier with a new revision stays snoozed for a timed snooze.
        var same = medium
        same.revision = 1
        #expect(triage.visibility(of: same, nowMs: attentionT0 + attentionMinute) != .active)
    }

    @Test("snooze: an unknown span changes nothing")
    func snoozeUnknown() {
        var triage = AttentionTriage()
        let it = item()
        let applied8 = triage.snooze(it, span: .unrecognized("2d"), nowMs: attentionT0)
        #expect(!applied8)
        #expect(triage.visibility(of: it, nowMs: attentionT0) == .active)
    }

    @Test("mute: each item of the agent is muted, and unmute brings them back")
    func mute() {
        var triage = AttentionTriage()
        let it = item()
        let other = item("att:2", agent: "cc:b2")
        triage.setMuted(agent: "cc:a1", true)
        #expect(triage.isMuted(agent: "cc:a1"))
        #expect(triage.visibility(of: it, nowMs: attentionT0) == .muted)
        #expect(triage.visibility(of: other, nowMs: attentionT0) == .active)
        triage.setMuted(agent: "cc:a1", false)
        #expect(triage.visibility(of: it, nowMs: attentionT0) == .active)
    }

    @Test("mute: a muted agent also hides a blocked item")
    func muteBlocked() {
        var triage = AttentionTriage()
        triage.setMuted(agent: "cc:a1", true)
        #expect(triage.visibility(of: item(kind: .permission, confidence: .high), nowMs: attentionT0) == .muted)
    }

    @Test("the flags of the agent record count as a second source")
    func recordFlags() {
        let triage = AttentionTriage()
        let it = item()
        #expect(triage.visibility(of: it, nowMs: attentionT0, flags: AgentFlags(muted: true)) == .muted)
        let snoozed = AgentFlags(snoozedUntilMs: attentionT0 + attentionMinute)
        #expect(triage.visibility(of: it, nowMs: attentionT0, flags: snoozed) == .snoozed(untilMs: attentionT0 + attentionMinute))
        #expect(triage.visibility(of: it, nowMs: attentionT0 + attentionMinute, flags: snoozed) == .active)
    }

    @Test("prune forgets the state of an item that is gone")
    func prune() {
        var triage = AttentionTriage()
        let it = item()
        _ = triage.snooze(it, span: .oneHour, nowMs: attentionT0)
        _ = triage.markSeen(item("att:2"))
        triage.prune(keeping: [])
        #expect(triage.visibility(of: it, nowMs: attentionT0) == .active)
        #expect(triage.visibility(of: item("att:2"), nowMs: attentionT0) == .active)
    }
}
