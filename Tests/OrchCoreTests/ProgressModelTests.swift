import Foundation
import OrchCore
import Testing

// Synthetic values only.

@Suite("AgentProgress model")
struct ProgressModelTests {
    @Test("context pressure starts at the inclusive 80% and 90% boundaries")
    func contextPressure() {
        typealias Use = AgentProgress.ContextUse
        #expect(Use(tokens: 79, limit: 100).pressure == .normal)
        #expect(Use(tokens: 80, limit: 100).pressure == .high)
        #expect(Use(tokens: 89, limit: 100).pressure == .high)
        #expect(Use(tokens: 90, limit: 100).pressure == .critical)
        #expect(Use(tokens: 110, limit: 100).pressure == .critical)
        #expect(Use(tokens: 90).pressure == nil)
        #expect(Use(tokens: 90, limit: 0).pressure == nil)
    }


    static let full = AgentProgress(
        goal: "Fix the login test", request: "Now run the tests",
        plan: AgentProgress.Plan(
            items: [
                .init(text: "Read the test", status: .done), .init(text: "Fix the bug", status: .active),
                .init(text: "Run the tests", status: .pending),
            ], source: "todo tool"),
        step: .init(text: "Running ./scripts/test.sh", sinceMs: 1_796_900_000_000),
        update: "I fixed the login test.",
        counts: .init(turns: 2, toolCalls: 7, filesEdited: 1, commands: 3, errors: 1),
        files: ["Sources/App/Login.swift"],
        check: .init(command: "./scripts/test.sh", status: .running, atMs: 1_796_900_000_000),
        context: .init(tokens: 48_000, limit: 200_000),
        milestones: [
            .init(kind: .prompt, atMs: 1_796_899_000_000, text: "Fix the login test"),
            .init(kind: .commit, atMs: 1_796_899_500_000, text: "Fix the login check"),
        ])

    @Test("the JSON form survives a round trip, and an agent record carries it")
    func jsonRoundTrip() throws {
        #expect(try AgentProgress(json: Self.full.json) == Self.full)
        #expect(try AgentProgress(json: AgentProgress().json) == AgentProgress())
        let record = AgentRecord(title: "demo-api", harness: "omp", progress: Self.full)
        #expect(try AgentRecord(data: record.data) == record)
        #expect(try AgentRecord(data: AgentRecord(progress: AgentProgress()).data).progress == AgentProgress())
        #expect(AgentRecord().data["progress"] == nil)
    }

    @Test("the JSON form uses snake_case keys and _ms for each time")
    func jsonKeys() throws {
        let json = Self.full.json
        #expect(Set(try #require(json.objectValue).keys) == [
            "goal", "request", "plan", "step", "update", "counts", "files", "check", "context", "milestones",
        ])
        #expect(Set(try #require(json["counts"]?.objectValue).keys) == ["turns", "tool_calls", "files_edited", "commands", "errors"])
        #expect(json["step"]?["since_ms"]?.intValue == 1_796_900_000_000)
        #expect(json["check"]?["status"]?.stringValue == "running")
        #expect(json["plan"]?["items"]?[1]?["status"]?.stringValue == "active")
        #expect(json["milestones"]?[1]?["kind"]?.stringValue == "commit")
        #expect(json["plan"]?["done"]?.intValue == 1)
        #expect(json["plan"]?["total"]?.intValue == 3)
    }

    @Test("Codable gives the same JSON as the entity form")
    func codable() throws {
        let data = try JSONEncoder().encode(Self.full)
        let decoded = try JSONDecoder().decode(AgentProgress.self, from: data)
        #expect(decoded == Self.full)
        let viaCodable = try JSONValue.parse(Array(data))
        #expect(viaCodable == Self.full.json)
        let milestone = try JSONDecoder().decode(AgentProgress.Milestone.self, from: Data(#"{"kind":"later_kind","text":"x"}"#.utf8))
        #expect(milestone.kind == .unrecognized("later_kind"))
    }

    @Test("an unknown enum value survives, and a wrong type is an error")
    func tolerance() throws {
        let value = try JSONValue.parse(#"{"plan":{"items":[{"text":"a","status":"blocked"}]},"extra":1}"#)
        let progress = try AgentProgress(json: value)
        #expect(progress.plan?.items.first?.status == .unrecognized("blocked"))
        #expect(progress.plan?.total == 1)
        #expect(progress.plan?.done == 0)
        #expect(throws: MessageError.self) { try AgentProgress(json: try JSONValue.parse(#"{"goal":5}"#)) }
        #expect(throws: MessageError.self) { try AgentProgress(json: try JSONValue.parse(#"{"plan":{"items":[1]}}"#)) }
        #expect(throws: MessageError.self) { try AgentProgress(json: .array([])) }
        #expect(throws: MessageError.self) { try AgentRecord(data: try JSONValue.parse(#"{"progress":"x"}"#)) }
    }

    @Test("a decoded value is cut to the limits")
    func limits() throws {
        let items = (0..<80).map { i in JSONValue.object(["text": .string("item \(i)"), "status": .string(i < 70 ? "done" : "pending")]) }
        let milestones = (0..<30).map { i in JSONValue.object(["kind": .string("error"), "text": .string("e\(i)")]) }
        let value = JSONValue.object([
            "goal": .string(String(repeating: "g", count: 500)),
            "update": .string(String(repeating: "u", count: 500)),
            "plan": .object(["items": .array(items), "done": .int(70), "total": .int(80)]),
            "files": .array((0..<25).map { .string("f\($0)") }),
            "milestones": .array(milestones),
            "counts": .object(["turns": .int(-4)]),
            "context": .object(["tokens": .int(-1), "limit": .int(1000)]),
        ])
        let progress = try AgentProgress(json: value)
        #expect(progress.goal?.count == AgentProgress.Limits.promptCharacters)
        #expect(progress.update?.count == AgentProgress.Limits.updateCharacters)
        #expect(progress.plan?.items.count == AgentProgress.Limits.planItems)
        #expect(progress.plan?.done == 70)
        #expect(progress.plan?.total == 80)
        #expect(progress.files?.count == AgentProgress.Limits.files)
        #expect(progress.milestones?.count == AgentProgress.Limits.milestones)
        #expect(progress.milestones?.last?.text == "e29")
        #expect(progress.counts?.turns == 0)
        #expect(progress.context?.tokens == 0)

        let impossible = try AgentProgress(json: try JSONValue.parse(#"{"plan":{"items":[],"done":9,"total":2}}"#))
        #expect(impossible.plan?.done == 2)
    }

    @Test("the context fraction and the active plan item")
    func derived() {
        #expect(AgentProgress.ContextUse(tokens: 50_000, limit: 200_000).fraction == 0.25)
        #expect(AgentProgress.ContextUse(tokens: 300_000, limit: 200_000).fraction == 1)
        #expect(AgentProgress.ContextUse(tokens: 5).fraction == nil)
        #expect(AgentProgress.ContextUse(tokens: 5, limit: 0).fraction == nil)
        #expect(Self.full.plan?.activeItem?.text == "Fix the bug")
        #expect(AgentProgress().isEmpty)
        #expect(!Self.full.isEmpty)
    }
}
