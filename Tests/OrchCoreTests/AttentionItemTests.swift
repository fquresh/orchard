import Foundation
import OrchCore
import Testing

// Synthetic values only.

@Suite("AttentionItem")
struct AttentionItemTests {
    static let loop = AttentionItem(
        id: "att:7", agent: "cc:5e55", kind: .suspect, substate: .loop, reason: "Loop? `swift test` 5x in 15 min, same input",
        openedMs: 1_800_000_000_000, confidence: .medium, rule: "loop", revision: 2,
        actions: [.interrupt, .open, .notStuck, .snooze, .mute])

    static let permission = AttentionItem(
        id: "att:8", agent: "cc:5e56", kind: .permission, reason: "Bash: swift test", openedMs: 1_800_000_060_000,
        actions: [.approve, .deny])

    private func encode(_ item: AttentionItem) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(item), as: UTF8.self)
    }

    @Test("test vector: a suspect item")
    func vectorSuspect() throws {
        let expected =
            #"{"actions":["interrupt","open","not_stuck","snooze","mute"],"agent":"cc:5e55","confidence":"medium","id":"att:7","#
            + #""kind":"suspect","opened_ms":1800000000000,"priority":3,"reason":"Loop? `swift test` 5x in 15 min, same input","#
            + #""revision":2,"rule":"loop","substate":"loop"}"#
        #expect(try encode(Self.loop) == expected)
        #expect(try JSONDecoder().decode(AttentionItem.self, from: Data(expected.utf8)) == Self.loop)
    }

    @Test("test vector: a permission item has no substate and no rule key")
    func vectorPermission() throws {
        let expected =
            #"{"actions":["approve","deny"],"agent":"cc:5e56","confidence":"high","id":"att:8","kind":"permission","#
            + #""opened_ms":1800000060000,"priority":1,"reason":"Bash: swift test","revision":0}"#
        #expect(try encode(Self.permission) == expected)
        #expect(try JSONDecoder().decode(AttentionItem.self, from: Data(expected.utf8)) == Self.permission)
    }

    @Test("a round trip keeps each field")
    func roundTrip() throws {
        for item in [Self.loop, Self.permission] {
            #expect(try JSONDecoder().decode(AttentionItem.self, from: JSONEncoder().encode(item)) == item)
        }
    }

    @Test("a decoder gives defaults for the optional keys, ignores unknown keys and keeps unknown words")
    func tolerantDecoding() throws {
        let json = #"{"id":"att:1","agent":"cc:a","kind":"hologram","opened_ms":5,"reason":"x","future":{"a":1},"actions":["approve","teleport"],"substate":"warp"}"#
        let item = try JSONDecoder().decode(AttentionItem.self, from: Data(json.utf8))
        #expect(item.kind == .unrecognized("hologram"))
        #expect(item.actions == [.approve, .unrecognized("teleport")])
        #expect(item.substate == .unrecognized("warp"))
        #expect(item.confidence == .low)
        #expect(item.revision == 0)
        #expect(item.priority == .review)
        // The unknown words survive a round trip.
        #expect(try JSONDecoder().decode(AttentionItem.self, from: JSONEncoder().encode(item)) == item)
    }

    @Test("a decoder fails when a required key is missing")
    func requiredKeys() {
        for json in [
            #"{"agent":"a","kind":"permission","opened_ms":1,"reason":"x"}"#,
            #"{"id":"att:1","kind":"permission","opened_ms":1,"reason":"x"}"#,
            #"{"id":"att:1","agent":"a","opened_ms":1,"reason":"x"}"#,
            #"{"id":"att:1","agent":"a","kind":"permission","reason":"x"}"#,
            #"{"id":"att:1","agent":"a","kind":"permission","opened_ms":1}"#,
        ] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(AttentionItem.self, from: Data(json.utf8)) }
        }
    }

    @Test("the reason is one line, and the reason and the actions are cut to their limits")
    func limits() throws {
        let long = "first\nsecond " + String(repeating: "y", count: 1_000)
        let item = AttentionItem(
            id: "att:1", agent: "a", kind: .failure, reason: long, openedMs: 1,
            actions: Array(repeating: .open, count: 100))
        #expect(item.reason.count <= AttentionItem.maxReasonCharacters)
        #expect(!item.reason.contains("\n"))
        #expect(item.actions.count == AttentionItem.maxActions)
        let json = #"{"id":"att:1","agent":"a","kind":"failure","opened_ms":1,"reason":"\#(long.replacingOccurrences(of: "\n", with: "\\n"))"}"#
        let decoded = try JSONDecoder().decode(AttentionItem.self, from: Data(json.utf8))
        #expect(decoded.reason.count <= AttentionItem.maxReasonCharacters)
        #expect(!decoded.reason.contains("\n"))
    }

    @Test("the tier follows the kind and the confidence")
    func priorities() {
        #expect(AttentionPriority.of(kind: .permission, confidence: .low) == .blocked)
        #expect(AttentionPriority.of(kind: .question, confidence: .medium) == .blocked)
        #expect(AttentionPriority.of(kind: .plan, confidence: .high) == .blocked)
        #expect(AttentionPriority.of(kind: .password, confidence: .medium) == .blocked)
        #expect(AttentionPriority.of(kind: .stdin, confidence: .medium) == .blocked)
        #expect(AttentionPriority.of(kind: .failure, confidence: .low) == .broken)
        #expect(AttentionPriority.of(kind: .suspect, confidence: .high) == .broken)
        #expect(AttentionPriority.of(kind: .suspect, confidence: .medium) == .review)
        #expect(AttentionPriority.blocked < .broken)
        #expect(AttentionPriority.broken < .review)
    }

    @Test("the entity record carries the kind, the substate, the time, the confidence and the reason")
    func entityRecord() throws {
        let record = Self.loop.asRecord()
        #expect(record.agent == "cc:5e55")
        #expect(record.reason == .suspect)
        #expect(record.substate == .loop)
        #expect(record.sinceMs == 1_800_000_000_000)
        #expect(record.confidence == .medium)
        #expect(record.request?["rule"]?.stringValue == "loop")
        #expect(record.request?["reason"]?.stringValue == Self.loop.reason)
        #expect(record.request?["priority"]?.intValue == 3)
        #expect(record.request?["revision"]?.intValue == 2)
        #expect(record.request?["actions"]?.arrayValue?.compactMap(\.stringValue) == ["interrupt", "open", "not_stuck", "snooze", "mute"])
        #expect(try AttentionRecord(data: record.data) == record)
        #expect(Self.permission.asRecord().request?["rule"] == nil)
    }

    @Test("each action has a stable wire word and a capability rule")
    func actions() {
        #expect(AttentionAction.knownCases.map(\.wireValue) == [
            "approve", "deny", "answer", "open_terminal", "interrupt", "retry", "resume", "open", "acknowledge", "not_stuck",
            "snooze", "mute",
        ])
        for action in AttentionAction.knownCases { #expect(AttentionAction(wireValue: action.wireValue) == action) }
        #expect(AttentionAction.approve.requiredCapability == .approve)
        #expect(AttentionAction.openTerminal.requiredCapability == .attach)
        #expect(AttentionAction.snooze.requiredCapability == nil)
    }

    @Test("a snooze span has a wire word and a length")
    func spans() {
        #expect(SnoozeSpan.knownCases.map(\.wireValue) == ["15m", "1h", "until_change"])
        #expect(SnoozeSpan.fifteenMinutes.durationMs == 900_000)
        #expect(SnoozeSpan.oneHour.durationMs == 3_600_000)
        #expect(SnoozeSpan.untilChange.durationMs == nil)
        #expect(SnoozeSpan(wireValue: "3h") == .unrecognized("3h"))
    }
}
