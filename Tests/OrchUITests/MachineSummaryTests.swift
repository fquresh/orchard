import Foundation
import OrchCore
import Testing
@testable import OrchUI

@MainActor
struct MachineSummaryTests {
    @Test func offlineAndSharedWorktrees() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([
            .put(id: "w", WorktreeRecord(repoRoot: "/sample", branch: "main", staged: 0, unstaged: 0, untracked: 0)),
            .put(id: "a", Fleet.agent("First", .working, worktree: "w")),
            .put(id: "b", Fleet.agent("Second", .working, worktree: "w")),
            .put(id: "c", Fleet.agent("Third", .needsInput)),
        ])
        try fleet.laptopConnect()
        let device = try #require(fleet.store.daemon(.local))
        let live = MachineSummary(device: device, agents: fleet.store.agents)
        #expect(live.working == 2)
        #expect(live.attention == 1)
        #expect(live.sharedTrees == 1)
        #expect(live.overlappingFiles == 0)
        let first = try #require(fleet.store.agent(fleet.key("a")))
        #expect(first.collision?.severity == .sharedWorkspace)
        #expect(first.card.collision == first.collision)
        #expect(live.providers.count == 1)
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, silentMs: 10_000)), from: .local)
        let stale = MachineSummary(device: device, agents: fleet.store.agents)
        #expect(stale.working == 0 && stale.attention == 0 && stale.sharedTrees == 0)
        #expect(stale.providers.isEmpty)
        #expect(stale.overlappingFiles == 0)
        #expect(first.collision == nil)
        #expect(first.card.collision == nil)
        #expect(fleet.store.collisionsByDevice.isEmpty)
    }

    @Test func liveEditChangesStayOnOneDevice() throws {
        var fleet = Fleet()
        var first = Fleet.agent("First", worktree: "/w")
        first.progress = .init(files: ["foo.swift"])
        var second = Fleet.agent("Second", worktree: "/w")
        second.progress = .init(files: ["bar.swift"])
        try fleet.laptop.publish([.put(id: "a", first), .put(id: "b", second)])
        try fleet.worker.publish([.put(id: "a", first)])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        let a = try #require(fleet.store.agent(fleet.key("a")))
        let b = try #require(fleet.store.agent(fleet.key("b")))
        let remote = try #require(fleet.store.agent(fleet.key("a", machine: "m-worker")))
        #expect(a.collision?.severity == .sharedWorkspace)
        second.progress?.files = ["/w/foo.swift"]
        try fleet.laptopPublish([.put(id: "b", second)])
        #expect(a.collision?.severity == .overlappingFiles)
        #expect(a.collision?.peerTitles == [b.title])
        #expect(a.card.collision?.overlappingFiles == ["foo.swift"])
        #expect(b.card.collision?.peerTitles == [a.title])
        #expect(remote.collision == nil)
        #expect(fleet.store.collisionsByDevice[.local]?.first?.agentIDs == ["a", "b"])
        let summary = MachineSummary(device: a.daemon, agents: fleet.store.agents)
        #expect(summary.sharedTrees == 1)
        #expect(summary.overlappingFiles == 1)

        second.progress?.files = []
        try fleet.laptopPublish([.put(id: "b", second)])
        #expect(a.card.collision?.severity == .sharedWorkspace)
        second.progress?.step = .init(text: "Editing foo.swift")
        try fleet.laptopPublish([.put(id: "b", second)])
        #expect(a.card.collision?.severity == .overlappingFiles)
        second.state = .ready
        try fleet.laptopPublish([.put(id: "b", second)])
        #expect(a.collision == nil && a.card.collision == nil)
        #expect(b.collision == nil && b.card.collision == nil)
        #expect(fleet.store.collisionsByDevice.isEmpty)
    }

    @Test func worktreeUpdatesAndSeverityPriority() throws {
        var fleet = Fleet()
        let main = WorktreeRecord(repoRoot: "/repo", branch: "main")
        try fleet.laptop.publish([
            .put(id: "/one", main), .put(id: "/two", main),
            .put(id: "a", Fleet.agent("One", worktree: "/one")),
            .put(id: "b", Fleet.agent("Two", worktree: "/one")),
            .put(id: "c", Fleet.agent("Three", worktree: "/two")),
        ])
        try fleet.laptopConnect()
        let a = try #require(fleet.store.agent(fleet.key("a")))
        let c = try #require(fleet.store.agent(fleet.key("c")))
        #expect(a.collision?.severity == .sharedWorkspace)
        #expect(c.card.collision?.severity == .sameBranch)
        #expect(c.collision?.branch == "main")
        let summary = MachineSummary(device: a.daemon, agents: fleet.store.agents)
        #expect(summary.sharedTrees == 1)
        #expect(summary.overlappingFiles == 0)
        try fleet.laptopPublish([.put(id: "/two", WorktreeRecord(repoRoot: "/repo", branch: "other"))])
        #expect(c.card.collision == nil)
        #expect(a.collision?.severity == .sharedWorkspace)
    }

    @Test func onlyRealChanges() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a", Fleet.agent("First"))])
        try fleet.laptopConnect()
        try fleet.laptopPublish([.put(id: "a", Fleet.agent("Renamed"))])
        #expect(fleet.store.recentChanges.isEmpty)
        for i in 0..<110 {
            try fleet.laptopPublish([.put(id: "a", Fleet.agent("First", i % 2 == 0 ? .failed : .working))])
        }
        #expect(fleet.store.recentChanges.count == 100)
        #expect(fleet.store.recentChanges.last?.after == .working)
        fleet.store.showMachine(.local)
        #expect(fleet.store.scope == .device(.local))
    }

    @Test func orchardPalette() throws {
        #expect(Set(OrchardTheme.colors.keys) == Set(Tokens.Palette.all.map { $0.name }))
        for surface in Tokens.Palette.surfaces {
            let background = try #require(OrchardTheme.colors[surface.name])
            for key in ["text.primary", "text.secondary"] {
                let foreground = try #require(OrchardTheme.colors[key])
                #expect(ColorToken.contrast(foreground, background) >= 4.5)
            }
        }
    }

    @Test func reportLocationAndCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fallback = LocalReport.fileURL(environment: [:], home: root.path)
        #expect(fallback.path == root.appending(path: ".orchard/fleet.json").path)
        #expect(LocalReport.fileURL(environment: ["ORCHARD_HOME": ""], home: root.path) == fallback)
        let file = LocalReport.fileURL(environment: ["ORCHARD_HOME": root.path], home: "/unused")
        #expect(file.path == root.appending(path: "fleet.json").path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try LocalReport.save(.object([:]), to: file)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.path)
        #expect(attrs[.posixPermissions] as? Int == 0o700)
        LocalReport.publish(.object([:]), to: file)
        LocalReport.removeSync(at: file)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(remaining.isEmpty)
    }

    @Test func anonymousChangeProjects() throws {
        var fleet = Fleet()
        var first = Fleet.agent("PRIVATE title", .working)
        first.cwd = "/PRIVATE/one"
        var second = Fleet.agent("PRIVATE title", .failed)
        second.cwd = "/PRIVATE/two"
        try fleet.laptop.publish([.put(id: "a", first), .put(id: "PRIVATE-id", second)])
        try fleet.worker.publish([.put(id: "PRIVATE-id", first)])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        fleet.store.loadHistory(from: .init(events: [
            ChangeEvent(kind: .contextPressure, machine: "m-laptop", agentID: "PRIVATE-id",
                        provider: "claude-code", after: .failed, pressure: .critical, atMs: 10),
            ChangeEvent(kind: .stateTransition, machine: "m-worker", agentID: "PRIVATE-id",
                        provider: "PRIVATE", before: .unrecognized("PRIVATE"), after: .working, atMs: 11),
            ChangeEvent(kind: .sessionEnded, machine: "m-worker", agentID: "gone",
                        provider: "hermes", after: .unrecognized("PRIVATE"), pressure: .normal, atMs: 12),
        ]))
        let report = fleet.store.localReport()
        let text = String(decoding: report.encoded(), as: UTF8.self)
        #expect(!text.contains("PRIVATE") && !text.contains("m-laptop") && !text.contains("m-worker"))
        let devices = try #require(report["devices"]?.arrayValue)
        let local = try #require(devices.first?["snapshot"]?["agents"]?.arrayValue)
        let failed = try #require(local.first { $0["state"]?.stringValue == "failed" })
        let project = try #require(failed["project"]?.intValue)
        let changes = try #require(report["changes"]?.arrayValue)
        #expect(changes.first == .object([
            "device": .int(1), "project": .int(project), "kind": "context_pressure", "at_ms": .int(10),
            "after": "failed", "pressure": "critical", "provider": "claude-code",
        ]))
        let remote = try #require(changes.dropFirst().first)
        #expect(remote["device"]?.intValue == 2 && remote["project"]?.intValue == 1)
        #expect(remote["before"]?.stringValue == "unknown" && remote["provider"]?.stringValue == "other")
        #expect(changes.last?["after"]?.stringValue == "unknown")
        #expect(changes.last?["project"] == nil && changes.last?["pressure"] == nil)
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, silentMs: 10_000)), from: .local)
        let offline = try #require(fleet.store.localReport()["changes"]?.arrayValue?.first)
        #expect(offline["device"]?.intValue == 1 && offline["project"] == nil)
    }

    @Test func reportHistoryLimitAndFallback() throws {
        let fleet = Fleet()
        fleet.store.recentChanges = [RecentChange(key: fleet.key("PRIVATE"), before: .working, after: .ready, time: 1)]
        let fallback = try #require(fleet.store.localReport()["changes"]?.arrayValue?.first)
        #expect(fallback["after"]?.stringValue == "ready" && fallback["device"] == nil)
        let events = (0...100).map { index in
            ChangeEvent(kind: .sessionArrived, machine: "PRIVATE", agentID: "PRIVATE",
                        provider: "hermes", after: .working, atMs: Int64(index))
        }
        fleet.store.loadHistory(from: .init(events: events))
        let changes = try #require(fleet.store.localReport()["changes"]?.arrayValue)
        #expect(changes.count == 100)
        #expect(changes.first?["at_ms"]?.intValue == 1 && changes.last?["at_ms"]?.intValue == 100)
        #expect(changes.first?["kind"]?.stringValue == "session_arrived")
    }

    @Test func privateReport() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "sensitive-id", Fleet.agent("private title"))])
        try fleet.laptopConnect()
        try fleet.laptopPublish([.put(id: "sensitive-id", Fleet.agent("private title", .failed))])
        let report = fleet.store.localReport()
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "fleet.json")
        try LocalReport.save(report, to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("private title") && !text.contains("sensitive-id") && !text.contains("laptop"))
        #expect(report["changes"]?.arrayValue?.first?["after"]?.stringValue == "failed")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
    }
}
