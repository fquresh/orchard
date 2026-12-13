// The command and stream path of the app on a real daemon server: a DaemonServer on a unix socket in a temporary
// directory, a DaemonLink with a real DaemonClient, the FleetStore and FleetActions. A loopback test on the real clock.
import Foundation
import OrchCore
import OrchTransport
import Synchronization
import Testing

@testable import OrchUI

/// The longest wait of one step. Reason: the same bound as `DaemonLinkTests`; it detects a hang only.
private let waitBound: Duration = .seconds(120)

@MainActor
@discardableResult
private func waitUntil(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: waitBound)
    while clock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("no success in \(waitBound): \(what)", sourceLocation: sourceLocation)
    return false
}

/// A synthetic daemon: it records each command, answers `worktree.diff` in 2 pages, and serves 2 kinds of stream.
/// A `term` stream echoes its input; a `timeline` stream writes one JSON line.
private final class FakeDaemon: StreamProvider {
    let commands = Mutex<[ServerHub.CommandRequest]>([])
    let sinks = Mutex<[String: StreamSink]>([:])
    static let diffText = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n"

    func command(_ request: ServerHub.CommandRequest) -> CommandReply {
        commands.withLock { $0.append(request) }
        guard request.action == CommandAction.worktreeDiff else { return .ok }
        // Two pages: the cut is after the first line.
        let bytes = Array(Self.diffText.utf8)
        let cut = bytes.firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? bytes.count
        let offset = Int(request.args["offset"]?.intValue ?? 0)
        let end = offset == 0 ? cut : bytes.count
        var detail: [String: JSONValue] = [
            "diff": .string(String(decoding: bytes[offset..<end], as: UTF8.self)), "offset": .int(Int64(offset)),
            "more": .bool(end < bytes.count), "truncated": false, "etag": "e1",
        ]
        if end < bytes.count { detail["next_offset"] = .int(Int64(end)) }
        return CommandReply(status: .ok, detail: .object(detail))
    }

    func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        sinks.withLock { $0[request.stream] = sink }
        if request.kind == .timeline {
            await sink.write(Array(#"{"seq":1,"kind":"user","text":"Fix the login test"}"#.utf8) + [10])
            return .opened(cols: 0, rows: 0, snapshot: .none)
        }
        return .opened(cols: request.cols, rows: request.rows, snapshot: .none)
    }

    func input(stream: String, bytes: [UInt8]) async {
        let sink = sinks.withLock { $0[stream] }
        await sink?.write(bytes)
    }

    func resize(stream: String, cols: Int, rows: Int) async {}
    func snapshot(stream: String) async {}
    func close(stream: String) async {
        sinks.withLock { $0[stream] = nil }
    }
}

@MainActor
@Suite("FleetActions on a loopback daemon")
struct FleetActionsLinkTests {
    @Test("a replaced request must not receive the old decision")
    func staleDecision() async throws {
        let name = "orch-act-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socket = directory + "/d.sock"
        let fake = FakeDaemon()
        let info = DaemonInfo(
            version: "0.1.0", machineID: "m-test", epoch: UUID().uuidString, os: "macOS 26.5", startedMs: FleetFixtures.nowMs)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(command: { fake.command($0) }, streams: fake))
        let listener = try await NIOListener.bind(.unixSocket(path: socket))
        Task { await server.serve(listener) }
        await server.publish([
            .put(
                id: "a1",
                AgentRecord(
                    title: "fix login", harness: "claude-code", worktree: "wt1", state: .needsInput, confidence: .high,
                    capabilities: [.attach, .prompt, .interrupt])),
            .put(id: "wt1", WorktreeRecord(repoRoot: "/w/web-app", branch: "main")),
            .put(
                id: "att:1",
                AttentionRecord(
                    agent: "a1", reason: .permission, sinceMs: FleetFixtures.nowMs,
                    request: ["request_id": "r-1", "tool": "Bash", "command": "ls"], confidence: .high)),
        ])

        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let link = DaemonLink(id: .local, socketPath: socket, version: "0.1.0", instance: "test-app", store: store)
        let client = link.client
        let actions = FleetActions(store: store) { $0 == .local ? client : nil }
        store.actions = actions
        link.start()
        defer { link.stop() }
        await waitUntil("the agent with its attention item") { store.agents.first?.attention.count == 1 }

        // The menu bar source shows the item and approves it with the request id.
        let source = FleetStoreAttentionSource(store: store, actions: actions)
        #expect(source.items.map(\.detail) == ["ls"])
        #expect(source.tally.needsYou == 1)
        let entry = try #require(source.items.first)
        await server.publish([.put(id: "att:1", AttentionRecord(
            agent: "a1", reason: .permission, sinceMs: FleetFixtures.nowMs,
            request: ["request_id": "r-2", "tool": "Bash", "command": "pwd"], confidence: .high))])
        let refreshed = await waitUntil("replacement visible") { source.items.first?.detail == "pwd" }
        try #require(refreshed)
        let replacement = try #require(source.items.first)
        #expect(entry.id != replacement.id)
        let agent = try #require(store.agents.first)
        let stale = await actions.decide(.deny, for: agent.key, item: entry.id)
        #expect(stale.status == .rejected)
        let missing = await actions.decide(.approve, for: agent.key)
        #expect(missing.status == .rejected)
        _ = await source.perform(.approve, on: entry.id)
        let captured = fake.commands.withLock { $0.last?.args["request"]?.stringValue }
        #expect(captured == nil, "a stale response must send no decision")
        agent.daemon.link = .stale
        #expect(agent.decisionID == nil)
        agent.daemon.link = .live
        #expect(agent.decisionID != replacement.id)
        _ = await source.perform(.approve, on: replacement.id)
        let renewed = try #require(source.items.first)
        agent.attention = []
        _ = await source.perform(.deny, on: renewed.id)
        #expect(fake.commands.withLock { $0.isEmpty })
        await server.shutdown()
        await listener.close()
    }

    @Test("a decision, a prompt, a diff in 2 pages, a terminal echo and a timeline line reach the daemon and come back")
    func commandPath() async throws {
        let name = "orch-act-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socket = directory + "/d.sock"
        let fake = FakeDaemon()
        let info = DaemonInfo(
            version: "0.1.0", machineID: "m-test", epoch: UUID().uuidString, os: "macOS 26.5", startedMs: FleetFixtures.nowMs)
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(command: { fake.command($0) }, streams: fake))
        let listener = try await NIOListener.bind(.unixSocket(path: socket))
        Task { await server.serve(listener) }
        await server.publish([
            .put(
                id: "a1",
                AgentRecord(
                    title: "fix login", harness: "claude-code", worktree: "wt1", state: .needsInput, confidence: .high,
                    capabilities: [.attach, .prompt, .interrupt])),
            .put(id: "wt1", WorktreeRecord(repoRoot: "/w/web-app", branch: "main")),
            .put(
                id: "att:1",
                AttentionRecord(
                    agent: "a1", reason: .permission, sinceMs: FleetFixtures.nowMs,
                    request: ["request_id": "r-1", "tool": "Bash", "command": "ls"], confidence: .high)),
        ])

        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs, timeZone: FleetFixtures.timeZone))
        store.addDaemon(id: .local, endpoint: "~/.orchard/orchard.sock", fallbackName: "This Mac")
        let link = DaemonLink(id: .local, socketPath: socket, version: "0.1.0", instance: "test-app", store: store)
        let client = link.client
        let actions = FleetActions(store: store) { $0 == .local ? client : nil }
        store.actions = actions
        link.start()
        defer { link.stop() }
        await waitUntil("the agent with its attention item") { store.agents.first?.attention.count == 1 }
        let agent = try #require(store.agents.first)

        // The menu bar source shows the item and approves it with the request id.
        let source = FleetStoreAttentionSource(store: store, actions: actions)
        #expect(source.items.map(\.detail) == ["ls"])
        #expect(source.tally.needsYou == 1)
        let entry = try #require(source.items.first)
        #expect(await source.perform(.approve, on: entry.id) == .done)
        let approve = try #require(fake.commands.withLock { $0.last })
        #expect(approve.action == CommandAction.agentApprove)
        #expect(approve.target == EntityKey(kind: EntityKind.agent, id: "a1"))
        #expect(approve.args["request"]?.stringValue == "r-1")

        // Deny and Not Stuck from the inspector path.
        #expect(await actions.decide(.deny, for: agent.key, item: entry.id).status == .ok)
        #expect(fake.commands.withLock { $0.last?.action } == CommandAction.agentDeny)
        #expect(await actions.decide(.notStuck, for: agent.key).status == .ok)
        let seen = try #require(fake.commands.withLock { $0.last })
        #expect(seen.action == CommandAction.agentSeen && seen.args["not_stuck"]?.boolValue == true)

        // The prompt input sends agent.prompt with the text.
        let prompt = actions.prompt(for: agent)
        #expect(actions.prompt(for: agent) === prompt)
        prompt.text = "run the tests"
        await prompt.send(availability: .ready)
        let sent = try #require(fake.commands.withLock { $0.last })
        #expect(sent.action == CommandAction.agentPrompt && sent.args["text"]?.stringValue == "run the tests")

        // The diff joins 2 pages of the worktree of the agent.
        let diff = try await WorktreeDiffSource(actions: actions, key: agent.key).loadDiff(agentID: agent.key.id)
        #expect(diff.text == FakeDaemon.diffText)
        let pages = fake.commands.withLock { $0.filter { $0.action == CommandAction.worktreeDiff } }
        #expect(pages.map { $0.target?.id } == ["wt1", "wt1"])
        #expect(pages.map { $0.args["offset"]?.intValue ?? 0 } == [0, 27])

        // The terminal stream echoes the input.
        let received = Mutex<[UInt8]>([])
        let opened = Mutex(false)
        let control = LinkTerminalStreams(actions: actions, key: agent.key).openTerminalStream(
            StreamRequest(kind: .term, target: EntityKey(kind: EntityKind.agent, id: "a1"), cols: 80, rows: 24, mode: .readWrite)
        ) { event in
            switch event {
            case .opened: opened.withLock { $0 = true }
            case .output(let bytes):
                received.withLock { $0 += bytes }
            default: break
            }
        }
        await waitUntil("the open terminal stream") { opened.withLock { $0 } }
        #expect(control.sendInput(Array("echo hi\r".utf8)))
        await waitUntil("the echo") { String(decoding: received.withLock { $0 }, as: UTF8.self).contains("echo hi") }
        control.close()

        // The timeline stream fills the feed.
        let feed = TimelineFeed()
        let token = actions.timelineSource.openTimeline(for: agent.key, into: feed)
        var lines: [TimelineEntry] = []
        await waitUntil("the timeline line") {
            lines += feed.take().entries
            return !lines.isEmpty
        }
        #expect(lines.first?.text == "Fix the login test")
        actions.timelineSource.closeTimeline(token)

        // The daemon stops: a decision fails at once, and the failure lands in the failures of the agent.
        await server.shutdown()
        await listener.close()
        await waitUntil("a link that is not live") { !(store.daemon(.local)?.link.isLive ?? true) }
        let refused = await actions.decide(.approve, for: agent.key)
        #expect(refused.status == .rejected && refused.code == FleetActions.notLive)
        #expect(actions.failures[agent.key] == "The daemon is not connected.")
    }
}

/// A command sender with fixed replies, for the page rules of the diff.
private final class PagedSender: FleetCommandSending {
    let replies: Mutex<[CommandOutcome]>
    init(_ replies: [CommandOutcome]) { self.replies = Mutex(replies) }

    func send(_ command: Command) async throws(CommandSendError) -> CommandOutcome {
        guard let next = replies.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { throw .notLive }
        return next
    }

    static func page(_ text: String, more: Bool, next: Int64? = nil, etag: String, truncated: Bool = false) -> CommandOutcome {
        var detail: [String: JSONValue] = ["diff": .string(text), "more": .bool(more), "etag": .string(etag), "truncated": .bool(truncated)]
        if let next { detail["next_offset"] = .int(next) }
        return CommandOutcome(id: "c", status: .ok, detail: .object(detail))
    }
}

@MainActor
@Suite("WorktreeDiffSource")
struct WorktreeDiffSourceTests {
    @Test("the pages join in order, and the truncated flag of any page holds")
    func joins() async throws {
        let sender = PagedSender([
            PagedSender.page("a\n", more: true, next: 2, etag: "x"),
            PagedSender.page("b\n", more: false, etag: "x", truncated: true),
        ])
        let source = WorktreeDiffSource { (sender, "wt") }
        let payload = try await source.loadDiff(agentID: "a1")
        #expect(payload == DiffPayload(text: "a\nb\n", isTruncated: true))
    }

    @Test("a new etag between 2 pages stops the load: the worktree changed")
    func etagChange() async {
        let sender = PagedSender([
            PagedSender.page("a\n", more: true, next: 2, etag: "x"), PagedSender.page("b\n", more: false, etag: "y"),
        ])
        let source = WorktreeDiffSource { (sender, "wt") }
        await #expect(throws: DiffLoadError.self) { try await source.loadDiff(agentID: "a1") }
    }

    @Test("a peer that never ends gets at most maxPages requests, and the diff shows as truncated")
    func pageBound() async throws {
        let replies = (0..<(WorktreeDiffSource.maxPages + 4)).map { index in
            PagedSender.page("l\n", more: true, next: Int64(index + 1) * 2, etag: "x")
        }
        let sender = PagedSender(replies)
        let source = WorktreeDiffSource { (sender, "wt") }
        let payload = try await source.loadDiff(agentID: "a1")
        #expect(payload.isTruncated)
        #expect(payload.text.count == 2 * WorktreeDiffSource.maxPages)
    }

    @Test("an agent with no worktree gives a clear error, and a refused page gives the reason of the daemon")
    func errors() async {
        let none = WorktreeDiffSource { nil }
        await #expect(throws: DiffLoadError.self) { try await none.loadDiff(agentID: "a1") }
        let refused = PagedSender([
            CommandOutcome(id: "c", status: .failed, code: "git_failed", detail: ["reason": "git could not make the diff"])
        ])
        let source = WorktreeDiffSource { (refused, "wt") }
        do {
            _ = try await source.loadDiff(agentID: "a1")
            Issue.record("the load did not fail")
        } catch {
            #expect("\(error)" == "git could not make the diff")
        }
    }
}
