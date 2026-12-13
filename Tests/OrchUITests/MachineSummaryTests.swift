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
        #expect(live.providers.count == 1)
        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, silentMs: 10_000)), from: .local)
        let stale = MachineSummary(device: device, agents: fleet.store.agents)
        #expect(stale.working == 0 && stale.attention == 0 && stale.sharedTrees == 0)
        #expect(stale.providers.isEmpty)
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
