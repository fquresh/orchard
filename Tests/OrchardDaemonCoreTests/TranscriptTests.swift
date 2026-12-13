import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

// Builders of synthetic transcript lines. The shapes follow Claude Code 2.1.345 (see ClaudeTranscript.swift).

/// The ISO 8601 text of a wall time in milliseconds, as Claude Code writes it.
func isoTime(_ ms: Int64) -> String {
    let date = Date(timeIntervalSince1970: Double(ms) / 1_000)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: date)
}

/// A JSON string literal of a text.
func jsonString(_ text: String) -> String {
    String(decoding: JSONValue.string(text).encoded(), as: UTF8.self)
}

enum Line {
    static func prompt(_ text: String, at ms: Int64, sidechain: Bool = false) -> String {
        """
        {"type":"user","uuid":"u-\(ms)","timestamp":"\(isoTime(ms))","isSidechain":\(sidechain),"gitBranch":"feature/login",\
        "version":"2.1.345","message":{"role":"user","content":\(jsonString(text))}}
        """
    }

    static func assistantText(
        _ text: String, at ms: Int64, message: String, request: String = "req-1", stop: String? = "end_turn",
        usage: (Int64, Int64, Int64, Int64)? = (10, 20, 30, 40), sidechain: Bool = false, model: String = "claude-test-1"
    ) -> String {
        assistant(
            block: "{\"type\":\"text\",\"text\":\(jsonString(text))}", at: ms, message: message, request: request, stop: stop,
            usage: usage, sidechain: sidechain, model: model)
    }

    static func toolUse(
        _ name: String, id: String, input: String, at ms: Int64, message: String, request: String = "req-1",
        usage: (Int64, Int64, Int64, Int64)? = (10, 20, 30, 40)
    ) -> String {
        assistant(
            block: "{\"type\":\"tool_use\",\"id\":\"\(id)\",\"name\":\"\(name)\",\"input\":\(input)}", at: ms, message: message,
            request: request, stop: "tool_use", usage: usage, sidechain: false, model: "claude-test-1")
    }

    static func assistant(
        block: String, at ms: Int64, message: String, request: String, stop: String?, usage: (Int64, Int64, Int64, Int64)?,
        sidechain: Bool, model: String
    ) -> String {
        let stopText = stop.map { "\"\($0)\"" } ?? "null"
        let usageText =
            usage.map {
                ",\"usage\":{\"input_tokens\":\($0.0),\"output_tokens\":\($0.1),\"cache_read_input_tokens\":\($0.2),"
                    + "\"cache_creation_input_tokens\":\($0.3)}"
            } ?? ""
        return """
            {"type":"assistant","uuid":"a-\(ms)-\(message)","timestamp":"\(isoTime(ms))","isSidechain":\(sidechain),\
            "requestId":"\(request)","effort":"high","gitBranch":"feature/login","version":"2.1.345",\
            "message":{"id":"\(message)","model":"\(model)","role":"assistant","content":[\(block)],"stop_reason":\(stopText)\(usageText)}}
            """
    }

    static func toolResult(id: String, at ms: Int64, isError: Bool = false) -> String {
        """
        {"type":"user","uuid":"r-\(ms)","timestamp":"\(isoTime(ms))","isSidechain":false,\
        "message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\(id)","is_error":\(isError),"content":"ok"}]}}
        """
    }
}

/// Parses and applies lines to a fresh state.
func fold(_ lines: [String]) -> ClaudeTranscriptState {
    var state = ClaudeTranscriptState()
    for line in lines {
        guard let value = try? JSONValue.parse(line) else {
            Issue.record("a fixture line does not parse: \(line.prefix(80))")
            continue
        }
        state.apply(ClaudeTranscriptParser.parse(value))
    }
    return state
}

private let t: Int64 = 1_796_904_000_000

@Suite("Transcript")
struct TranscriptTests {
    // MARK: - BoundedJSONLines

    /// Feeds bytes in pieces of a fixed size and collects the lines.
    private func cut(_ bytes: [UInt8], piece: Int) -> (lines: [[UInt8]], dropped: Int) {
        var cutter = BoundedJSONLines()
        var lines: [[UInt8]] = []
        var dropped = 0
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + piece)
            bytes[start..<end].withUnsafeBytes { raw in
                cutter.feed(raw, onLine: { line, _ in lines.append(line) }, onDropped: { _ in dropped += 1 })
            }
            start = end
        }
        return (lines, dropped)
    }

    @Test("short lines pass whole, and the piece size does not matter")
    func shortLines() throws {
        let text = "{\"a\": 1, \"b\": \"x y\"}\n\n[1, 2]\n"
        for piece in [1, 2, 7, 1_000] {
            let result = cut(Array(text.utf8), piece: piece)
            #expect(result.lines.count == 2)
            #expect(result.dropped == 0)
            let first = try JSONValue.parse(result.lines[0])
            #expect(first["b"]?.stringValue == "x y")
        }
    }

    @Test("a long string is cut, and the line stays valid JSON")
    func longString() throws {
        let long = String(repeating: "é", count: 10_000)
        let text = "{\"type\":\"user\",\"text\":\(jsonString(long)),\"after\":\"kept\"}\n"
        for piece in [1, 3, 4_096] {
            let result = cut(Array(text.utf8), piece: piece)
            #expect(result.lines.count == 1)
            let value = try JSONValue.parse(result.lines[0])
            #expect(value["after"]?.stringValue == "kept")
            let kept = value["text"]?.stringValue ?? ""
            #expect(kept.utf8.count <= BoundedJSONLines.maxStringBytes)
            #expect(kept.utf8.count >= BoundedJSONLines.maxStringBytes - 4)
            #expect(kept.allSatisfy { $0 == "é" })
        }
    }

    @Test("a cut never splits an escape sequence or a surrogate pair")
    func escapes() throws {
        // Each emoji is one surrogate pair of 12 bytes as an escape.
        for padding in 0..<14 {
            let body = String(repeating: "a", count: BoundedJSONLines.maxStringBytes - padding)
                + String(repeating: "\\ud83d\\ude00", count: 20) + String(repeating: "\\n\\\"", count: 20)
            let text = "{\"s\":\"\(body)\",\"t\":true}\n"
            let result = cut(Array(text.utf8), piece: 5)
            #expect(result.lines.count == 1)
            let value = try JSONValue.parse(result.lines[0])
            #expect(value["t"]?.boolValue == true)
        }
    }

    @Test("a line of 5 MB costs a bounded line, and a line with too many strings is dropped")
    func hugeLines() throws {
        let big = String(repeating: "x", count: 5 * 1_048_576)
        let text = "{\"type\":\"user\",\"content\":\(jsonString(big))}\n{\"next\":1}\n"
        let result = cut(Array(text.utf8), piece: 65_536)
        #expect(result.lines.count == 2)
        #expect(result.lines[0].count < BoundedJSONLines.maxStringBytes + 64)
        // 200,000 strings: the shortened line passes the hard limit.
        let many = "[" + Array(repeating: "\"abcdefgh\"", count: 200_000).joined(separator: ",") + "]\n{\"ok\":1}\n"
        let second = cut(Array(many.utf8), piece: 65_536)
        #expect(second.dropped == 1)
        #expect(second.lines.count == 1)
    }

    // MARK: - TranscriptTail

    private func readAll(_ tail: inout TranscriptTail, maxBytes: Int = 1 << 30) -> (values: [JSONValue], restarted: Bool, step: TranscriptTail.Step) {
        var values: [JSONValue] = []
        var restarted = false
        let step = tail.step(maxBytes: maxBytes, onRestart: { restarted = true }, onLine: { values.append($0) })
        return (values, restarted, step)
    }

    @Test("the tail reads appended lines and keeps a partial last line")
    func tailAppend() {
        let dir = TempDir()
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        #expect(readAll(&tail).step == .missing)
        dir.write("t.jsonl", "{\"n\":1}\n{\"n\":2}\n{\"n\":")
        var result = readAll(&tail)
        #expect(result.values.map { $0["n"]?.intValue } == [1, 2])
        #expect(result.step == .caughtUp)
        dir.append("t.jsonl", "3}\n{\"n\":4}\n")
        result = readAll(&tail)
        #expect(result.values.map { $0["n"]?.intValue } == [3, 4])
        #expect(!result.restarted)
        result = readAll(&tail)
        #expect(result.values.isEmpty)
        #expect(result.step == .caughtUp)
    }

    @Test("a damaged line is counted and skipped")
    func tailDamaged() {
        let dir = TempDir()
        dir.write("t.jsonl", "{\"n\":1}\nnot json\n{\"n\":2}\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        #expect(readAll(&tail).values.count == 2)
        #expect(tail.stats.damaged == 1)
        #expect(tail.stats.lines == 2)
    }

    @Test("a truncated file starts the read again from byte 0")
    func tailTruncate() {
        let dir = TempDir()
        dir.write("t.jsonl", "{\"n\":1}\n{\"n\":2}\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        _ = readAll(&tail)
        dir.write("t.jsonl", "{\"n\":9}\n")
        let result = readAll(&tail)
        #expect(result.restarted)
        #expect(result.values.map { $0["n"]?.intValue } == [9])
        #expect(tail.stats.restarts == 1)
    }

    @Test("a rewrite with the same size or more starts again from byte 0")
    func tailRewrite() {
        let dir = TempDir()
        dir.write("t.jsonl", "{\"n\":1}\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        _ = readAll(&tail)
        dir.write("t.jsonl", "{\"n\":7}\n{\"n\":8}\n")
        let result = readAll(&tail)
        #expect(result.restarted)
        #expect(result.values.map { $0["n"]?.intValue } == [7, 8])
    }

    @Test("a rotation to a new inode starts again from byte 0")
    func tailRotate() throws {
        let dir = TempDir()
        dir.write("t.jsonl", "{\"n\":1}\n{\"n\":2}\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        _ = readAll(&tail)
        dir.write("new.jsonl", "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n")
        try FileManager.default.removeItem(atPath: dir.sub("t.jsonl"))
        try FileManager.default.moveItem(atPath: dir.sub("new.jsonl"), toPath: dir.sub("t.jsonl"))
        let result = readAll(&tail)
        #expect(result.restarted)
        #expect(result.values.count == 3)
    }

    @Test("a deleted file gives missing, and the offset stays for the return of the file")
    func tailMissing() {
        let dir = TempDir()
        dir.write("t.jsonl", "{\"n\":1}\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        _ = readAll(&tail)
        dir.remove("t.jsonl")
        #expect(readAll(&tail).step == .missing)
    }

    @Test("the byte budget stops a step, and the next step goes on")
    func tailBudget() {
        let dir = TempDir()
        let lines = (1...1_000).map { "{\"n\":\($0),\"pad\":\"\(String(repeating: "p", count: 200))\"}" }
        dir.write("t.jsonl", lines.joined(separator: "\n") + "\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        var all: [Int64] = []
        var steps = 0
        while true {
            let result = readAll(&tail, maxBytes: 70_000)
            all += result.values.compactMap { $0["n"]?.intValue }
            steps += 1
            if result.step == .caughtUp { break }
            #expect(steps < 100)
        }
        #expect(all == Array(1...1_000))
        #expect(steps > 3)
    }

    @Test("a line of 5 MB passes through the tail with bounded memory")
    func tailHugeLine() {
        let dir = TempDir()
        let big = String(repeating: "z", count: 5 * 1_048_576)
        dir.write("t.jsonl", Line.prompt("first", at: t) + "\n" + "{\"type\":\"user\",\"x\":\(jsonString(big))}\n" + Line.prompt("last", at: t + 1) + "\n")
        var tail = TranscriptTail(path: dir.sub("t.jsonl"))
        let result = readAll(&tail)
        #expect(result.values.count == 3)
        #expect(tail.stats.longestLine > 5 * 1_048_576)
        let last = ClaudeTranscriptParser.parse(result.values[2])
        #expect(last.body == .userPrompt("last"))
    }

    // MARK: - The line parser

    @Test("the parser reads each known line shape")
    func parserShapes() throws {
        let prompt = ClaudeTranscriptParser.parse(try JSONValue.parse(Line.prompt("fix the login test", at: t)))
        #expect(prompt.body == .userPrompt("fix the login test"))
        #expect(prompt.timestampMs == t)
        #expect(prompt.gitBranch == "feature/login")
        #expect(prompt.version == "2.1.345")

        let tool = ClaudeTranscriptParser.parse(
            try JSONValue.parse(Line.toolUse("Bash", id: "call-1", input: "{\"command\":\"make test\\nmore\"}", at: t, message: "m1")))
        guard case .assistant(let line) = tool.body else {
            Issue.record("not an assistant line")
            return
        }
        #expect(line.blocks == [.toolUse(id: "call-1", name: "Bash", argument: "make test")])
        #expect(line.messageID == "m1")
        #expect(line.requestID == "req-1")
        #expect(line.model == "claude-test-1")
        #expect(line.stopReason == "tool_use")
        #expect(line.usage == ClaudeUsage(input: 10, output: 20, cacheRead: 30, cacheCreation: 40))

        let result = ClaudeTranscriptParser.parse(try JSONValue.parse(Line.toolResult(id: "call-1", at: t, isError: true)))
        #expect(result.body == .toolResults([ClaudeToolResult(callID: "call-1", isError: true)]))

        let title = ClaudeTranscriptParser.parse(try JSONValue.parse("{\"type\":\"custom-title\",\"customTitle\":\"auth-fixes\"}"))
        #expect(title.body == .title("auth-fixes", custom: true))
        let name = ClaudeTranscriptParser.parse(try JSONValue.parse("{\"type\":\"agent-name\",\"agentName\":\"api-tests\"}"))
        #expect(name.body == .title("api-tests", custom: false))
    }

    @Test("synthetic user lines, meta lines and unknown shapes are not prompts")
    func parserSynthetic() throws {
        let interrupt = ClaudeTranscriptParser.parse(try JSONValue.parse(Line.prompt("[Request interrupted by user]", at: t)))
        #expect(interrupt.body == .interrupt)
        let command = ClaudeTranscriptParser.parse(try JSONValue.parse(Line.prompt("<command-name>/clear</command-name>", at: t)))
        #expect(command.body == .other)
        let meta = ClaudeTranscriptParser.parse(
            try JSONValue.parse("{\"type\":\"user\",\"isMeta\":true,\"message\":{\"content\":\"caveat\"}}"))
        #expect(meta.body == .other)
        for text in ["{}", "[]", "{\"type\":7}", "{\"type\":\"api-request-blob\",\"message\":{\"content\":\"x\"}}",
            "{\"type\":\"assistant\",\"message\":[1]}", "{\"type\":\"user\"}", "{\"type\":\"future-kind\",\"a\":1}"]
        {
            #expect(ClaudeTranscriptParser.parse(try JSONValue.parse(text)).body == .other)
        }
        let blocks = ClaudeTranscriptParser.parse(
            try JSONValue.parse("{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"from blocks\"}]}}"))
        #expect(blocks.body == .userPrompt("from blocks"))
    }

    @Test("the main argument of a tool call follows the key order, and AskUserQuestion gives its question")
    func mainArgument() throws {
        func argument(_ tool: String, _ input: String) throws -> String? {
            let entry = ClaudeTranscriptParser.parse(try JSONValue.parse(Line.toolUse(tool, id: "c", input: input, at: t, message: "m")))
            guard case .assistant(let line) = entry.body, case .toolUse(_, _, let argument)? = line.blocks.first else { return nil }
            return argument
        }
        #expect(try argument("Read", "{\"file_path\":\"/home/dev/a.swift\",\"limit\":10}") == "/home/dev/a.swift")
        #expect(try argument("Agent", "{\"description\":\"find the bug\",\"prompt\":\"long\"}") == "find the bug")
        #expect(try argument("Grep", "{\"pattern\":\"func main\"}") == "func main")
        #expect(try argument("Custom", "{\"other\":1}") == nil)
        #expect(
            try argument("AskUserQuestion", "{\"questions\":[{\"question\":\"Which database?\",\"options\":[]}]}") == "Which database?")
        let long = try argument("Bash", "{\"command\":\(jsonString(String(repeating: "c", count: 900)))}")
        #expect(long?.count == TimelineEvent.maxArgumentLength)
    }

    // MARK: - The summary

    @Test("a turn opens with a prompt, runs a tool and ends with end_turn")
    func turnPhases() {
        var lines = [Line.prompt("fix the login test", at: t)]
        #expect(fold(lines).summary.phase == .open)
        lines.append(Line.toolUse("Bash", id: "c1", input: "{\"command\":\"make test\"}", at: t + 1_000, message: "m1"))
        var state = fold(lines)
        #expect(state.summary.phase == .open)
        #expect(state.summary.openTools.map(\.name) == ["Bash"])
        #expect(state.activityLine == "Bash: make test")
        lines.append(Line.toolResult(id: "c1", at: t + 2_000))
        state = fold(lines)
        #expect(state.summary.openTools.isEmpty)
        lines.append(Line.assistantText("The test passes now.\nDetails follow.", at: t + 3_000, message: "m2", request: "req-2"))
        state = fold(lines)
        #expect(state.summary.phase == .ended(atMs: t + 3_000, how: .endTurn))
        #expect(state.activityLine == "The test passes now.")
        #expect(state.summary.turnStartedMs == t)
        #expect(state.summary.lastEventMs == t + 3_000)
        #expect(state.summary.model == "claude-test-1")
        #expect(state.summary.effort == "high")
        #expect(state.summary.gitBranch == "feature/login")
        #expect(state.timeline.map(\.kind) == [.userPrompt, .toolCall, .toolResult, .assistantText])
        #expect(state.timeline.map(\.seq) == [1, 2, 3, 4])
        #expect(state.timeline[2].tool == "Bash")
        #expect(state.timeline[2].isError == false)
    }

    @Test("an interrupt and an API error end the turn")
    func turnEnds() {
        let interrupted = fold([Line.prompt("go", at: t), Line.prompt("[Request interrupted by user for tool use]", at: t + 5)])
        #expect(interrupted.summary.phase == .ended(atMs: t + 5, how: .interrupted))
        let errorLine = """
            {"type":"assistant","isApiErrorMessage":true,"timestamp":"\(isoTime(t + 9))","message":{"id":"e1","model":"<synthetic>",\
            "content":[{"type":"text","text":"API Error: overloaded"}],"stop_reason":"stop_sequence"}}
            """
        let failed = fold([Line.prompt("go", at: t), errorLine])
        #expect(failed.summary.phase == .ended(atMs: t + 9, how: .apiError))
        #expect(failed.summary.model == nil)
    }

    @Test("a response counts once in the tokens, also when a resume writes its lines again")
    func tokenDedupe() {
        // Two lines of one response share the usage, and the second line has the final output count.
        let first = Line.toolUse("Read", id: "c1", input: "{\"file_path\":\"/a\"}", at: t, message: "m1", usage: (100, 5, 1_000, 50))
        let second = Line.assistantText("done", at: t + 1, message: "m1", usage: (100, 80, 1_000, 50))
        let other = Line.assistantText("more", at: t + 2, message: "m2", request: "req-2", usage: (10, 20, 0, 0))
        let state = fold([Line.prompt("go", at: t - 1), first, second, other])
        #expect(state.summary.tokens == TokenUsage(input: 110, output: 100, cache: 1_050, context: 30))
        // A resume copies the old lines into the transcript again, after many newer responses.
        var lines = [Line.prompt("go", at: t - 1), first, second]
        for index in 0..<100 {
            lines.append(Line.assistantText("x", at: t + 10 + Int64(index), message: "n\(index)", request: "r\(index)", usage: (1, 1, 0, 0)))
        }
        lines += [first, second]
        let resumed = fold(lines)
        // 100 from the first response and 1 from each newer one. The copies add nothing.
        #expect(resumed.summary.tokens?.input == 200)
        #expect(resumed.summary.tokens?.output == 180)
    }

    @Test("a subagent line adds tokens and does not change the main turn")
    func sidechain() {
        let state = fold([
            Line.prompt("go", at: t),
            Line.toolUse("Agent", id: "c1", input: "{\"description\":\"scan the repo\"}", at: t + 1, message: "m1", usage: (1, 1, 0, 0)),
            Line.assistantText("sub result", at: t + 2, message: "s1", request: "rs", usage: (7, 7, 0, 0), sidechain: true),
        ])
        #expect(state.summary.phase == .open)
        #expect(state.summary.openTools.map(\.name) == ["Agent"])
        #expect(state.summary.tokens?.input == 8)
        #expect(state.summary.tokens?.context == 2)
        #expect(state.timeline.count == 2)
    }

    @Test("the timeline keeps the newest 200 events, and the open calls stay bounded")
    func bounds() {
        var lines = [Line.prompt("go", at: t)]
        for index in 0..<300 {
            lines.append(
                Line.toolUse("Bash", id: "c\(index)", input: "{\"command\":\"step \(index)\"}", at: t + Int64(index), message: "m\(index)"))
        }
        let state = fold(lines)
        #expect(state.timeline.count == ClaudeTranscriptState.timelineCapacity)
        #expect(state.timeline.first?.seq == 102)
        #expect(state.timeline.last?.seq == 301)
        #expect(state.nextSeq == 302)
        #expect(state.summary.openTools.count == ClaudeTranscriptState.maxOpenTools)
        #expect(state.activityLine == "Bash: step 299")
    }

    @Test("the title prefers a title of the user to the agent name")
    func titles() {
        let state = fold([
            "{\"type\":\"agent-name\",\"agentName\":\"api-tests\"}", "{\"type\":\"custom-title\",\"customTitle\":\"auth-fixes\"}",
            "{\"type\":\"agent-name\",\"agentName\":\"later-name\"}",
        ])
        #expect(state.summary.title == "auth-fixes")
    }
}
