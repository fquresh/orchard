import Foundation
import OrchCore
import Testing
@testable import OrchUI

@MainActor
struct CatchUpBriefingTests {
    @Test func boundedHistory() {
        var buffer = ChangeHistoryBuffer()
        func event(_ id: String, _ time: Int64) -> ChangeEvent {
            ChangeEvent(kind: .stateTransition, machine: "m", agentID: id, provider: "codex",
                        before: .working, after: .ready, atMs: time)
        }
        let first = event("a", 0)
        buffer.record(first)
        buffer.record(event("b", 100))
        buffer.record(event("a", 5_000))
        #expect(buffer.events.count == 2)
        #expect(buffer.events(sinceMs: 5_000).map(\.id) == [first.id])
        buffer.record(event("a", 10_001))
        #expect(buffer.events(sinceMs: nil).count == 3)
        for i in 0...200 { buffer.record(event(String(i), 11_000 + Int64(i))) }
        #expect(buffer.events.count == 200)
        #expect(buffer.events.first?.agentID == "1")
        buffer.markReviewed(atMs: 12_000)
        #expect(buffer.events.isEmpty)
        #expect(buffer.reviewedAtMs == 12_000)
    }

    @Test func privateHistoryFile() throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: dir) }
        let file = ChangeHistoryPersistence.fileURL(environment: ["ORCHARD_HOME": dir.path], home: "/unused")
        #expect(file.path == dir.appending(path: "history.json").path)
        #expect(ChangeHistoryPersistence.fileURL(environment: ["ORCHARD_HOME": ""], home: "/home").path
                == "/home/.orchard/history.json")
        var fleet = Fleet()
        var record = Fleet.agent("private-title")
        record.harness = "private-provider"
        record.cwd = "/private-repo"
        record.progress = .init(request: "private-prompt", files: ["/private-file"])
        try fleet.laptop.publish([.put(id: "a", record)])
        try fleet.laptopConnect()
        record.state = .ready
        record.progress?.check = .init(command: "private-command", status: .passed)
        try fleet.laptopPublish([.put(id: "a", record)])
        let snapshot = fleet.store.changeHistory.snapshot
        #expect(snapshot.events.count == 2)
        #expect(snapshot.events.first?.provider == "other")
        try ChangeHistoryPersistence.save(.init(), to: file)
        try ChangeHistoryPersistence.save(snapshot, to: file)
        #expect(ChangeHistoryPersistence.load(from: file) == snapshot)
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(!contents.contains("private-"))
        let attributes = try manager.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let directory = try manager.attributesOfItem(atPath: dir.path)
        #expect(directory[.posixPermissions] as? Int == 0o700)
        let files = try manager.contentsOfDirectory(atPath: dir.path)
        #expect(files == ["history.json"])
        let alias = dir.appending(path: "alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: file)
        #expect(ChangeHistoryPersistence.load(from: alias) == nil)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(ChangeHistoryPersistence.load(from: file) == nil)
    }

    @Test func emptyReplicaBeforeSync() throws {
        var fleet = Fleet()
        fleet.store.apply(DaemonBatch(content: []), from: .local)
        try fleet.laptop.publish([.put(id: "a", Fleet.agent("First", .failed))])
        let update = try fleet.laptop.sync()
        let batch = DaemonBatch(status: fleet.laptop.status(.live), content: [], updates: [update])
        fleet.store.apply(batch, from: .local)
        #expect(fleet.store.changeHistory.events.isEmpty)
        try fleet.laptopPublish([.put(id: "b", Fleet.agent("Second", .failed))])
        #expect(fleet.store.changeHistory.events.map(\.agentID) == ["b"])
    }

    @Test func awayAndReview() throws {
        var fleet = Fleet()
        let store = fleet.store
        let now = store.clock.nowMs
        var saved: ChangeHistorySnapshot?
        store.historyPersistHandler = { saved = $0 }
        try fleet.laptop.publish([.put(id: "a", Fleet.agent("A", .needsInput))])
        try fleet.laptopConnect()
        #expect(store.changeHistory.events.isEmpty)
        store.noteAwayStarted(atMs: now)
        store.noteReturned(atMs: now + 59_999)
        #expect(!store.hasUnreadBriefing)
        #expect(store.awaySinceMs == nil)
        store.noteAwayStarted(atMs: now)
        store.noteAwayStarted(atMs: now + 30_000)
        store.noteReturned(atMs: now + 60_000)
        #expect(store.hasUnreadBriefing)
        store.dismissBriefingBadge()
        #expect(!store.hasUnreadBriefing && store.awaySinceMs == now)
        try fleet.laptopPublish([.put(id: "a", Fleet.agent("A", .ready))])
        store.noteReturned(atMs: now + 60_001)
        #expect(store.hasUnreadBriefing)
        #expect(saved?.events.map(\.kind) == [.stateTransition])
        #expect(store.recentChanges.count == 1)
        store.markChangesReviewed()
        #expect(saved?.reviewedAtMs == now)
        #expect(saved?.events.isEmpty == true)
        #expect(store.recentChanges.isEmpty && !store.hasUnreadBriefing && store.awaySinceMs == nil)

        store.noteAwayStarted(atMs: now)
        try fleet.laptopPublish([.put(id: "b", Fleet.agent("B", .suspect))])
        store.noteReturned(atMs: now + 20_000)
        #expect(!store.hasUnreadBriefing && store.awaySinceMs == now)
        try fleet.laptopPublish([.delete(kind: EntityKind.agent, id: "b")])
        store.removeDaemon(id: .local)
        #expect(store.changeHistory.events.map(\.kind) == [.sessionArrived, .sessionEnded])
    }

    @Test func checkEvidenceAndPressure() throws {
        var fleet = Fleet()
        let store = fleet.store
        let now = store.clock.nowMs
        var a = Fleet.agent("A")
        a.turnStartedMs = now
        try fleet.laptop.publish([.put(id: "a", a)])
        try fleet.laptopConnect()
        a.state = .ready
        try fleet.laptopPublish([.put(id: "a", a)])
        func finished() -> [String] {
            CatchUpBriefing.build(store: store, window: .all).finished.map(\.detail)
        }
        #expect(finished() == ["Turn finished — verify checks"])
        a.progress = .init(check: .init(command: "test", status: .passed, atMs: now - 1),
                           context: .init(tokens: 82, limit: 100))
        try fleet.laptopPublish([.put(id: "a", a)])
        #expect(finished() == ["Turn finished — verify checks"])
        #expect(CatchUpBriefing.build(store: store, window: .all).watch.first?.detail == "Context at 82%")
        store.tick(nowMs: now + 6_000)
        a.progress?.check?.atMs = now + 1
        a.progress?.context?.tokens = 94
        try fleet.laptopPublish([.put(id: "a", a)])
        #expect(finished() == ["Checks passed"])
        #expect(CatchUpBriefing.build(store: store, window: .all).watch.first?.detail == "Context at 94%")
        a.progress?.check?.status = .failed
        a.progress?.context?.tokens = 85
        try fleet.laptopPublish([.put(id: "a", a)])
        #expect(finished() == ["Turn finished — verify checks"])
        #expect(store.changeHistory.events.map(\.kind) == [
            .stateTransition, .checkPassed, .contextPressure, .checkPassed, .contextPressure, .checkFailed,
        ])
        #expect(store.changeHistory.events.compactMap(\.pressure) == [.high, .critical])
        store.tick(nowMs: now + 1_000_000)
        #expect(CatchUpBriefing.build(store: store, window: .minutes15).finished.isEmpty)
        #expect(CatchUpBriefing.build(store: store, window: .hour1).finished.count == 1)
    }

    @Test func liveSectionsAndOfflineExclusion() throws {
        var fleet = Fleet()
        let store = fleet.store
        var a = Fleet.agent("A", worktree: "/w")
        a.progress = .init(step: .init(text: "Editing"), files: ["one.swift"])
        try fleet.laptop.publish([
            .put(id: "/w", WorktreeRecord(repoRoot: "/repo", branch: "main")),
            .put(id: "a", a), .put(id: "b", Fleet.agent("B", worktree: "/w")),
            .put(id: "c", Fleet.agent("C", .failed)), .put(id: "d", Fleet.agent("D", .needsInput)),
            .put(id: "e", Fleet.agent("E", .needsInput, ageSeconds: 120)),
        ])
        var remote = Fleet.agent("Remote", .needsInput)
        remote.cwd = "/remote"
        remote.progress = .init(context: .init(tokens: 93, limit: 100))
        try fleet.worker.publish([.put(id: "a", remote)])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        store.apply(DaemonBatch(status: fleet.worker.status(.stale, silentMs: 10_000)), from: fleet.workerID)
        let briefing = CatchUpBriefing.build(store: store, window: .sinceAway)
        #expect(briefing.liveDeviceCount == 1 && briefing.liveSessionCount == 5 && briefing.projectCount == 1)
        #expect(briefing.offlineDevices.map(\.id) == [fleet.workerID])
        #expect(briefing.needsYou.map(\.title) == ["E", "D", "C"])
        #expect(briefing.stillWorking.map(\.title) == ["A", "B"])
        #expect(briefing.stillWorking.first?.detail == "Editing")
        #expect(briefing.watch.map(\.detail) == ["Shared worktree", "Shared worktree"])
        try fleet.laptopPublish([.put(id: "b", a)])
        #expect(CatchUpBriefing.build(store: store, window: .hours4).watch.map(\.detail) == ["File conflict", "File conflict"])
        store.apply(DaemonBatch(status: fleet.laptop.status(.stale)), from: .local)
        store.noteAwayStarted(atMs: store.clock.nowMs)
        store.noteReturned(atMs: store.clock.nowMs + 60_000)
        #expect(!store.hasUnreadBriefing)
        let offline = CatchUpBriefing.build(store: store, window: .all)
        #expect(offline.liveSessionCount == 0 && offline.liveDeviceCount == 0 && offline.projectCount == 0)
        #expect(offline.needsYou.isEmpty && offline.watch.isEmpty && offline.stillWorking.isEmpty)
    }
}
