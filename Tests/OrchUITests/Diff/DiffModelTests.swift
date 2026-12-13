// The diff model: load phases, a stale load, collapse and scroll requests. A fake source gives the diff.
import Foundation
import Testing

@testable import OrchUI

private final class FakeDiffSource: DiffSource, @unchecked Sendable {
    var payloads: [String: DiffPayload] = [:]
    var failing: Set<String> = []
    var delays: [String: Duration] = [:]
    struct Failure: Error {}

    func loadDiff(agentID: String) async throws -> DiffPayload {
        if let delay = delays[agentID] { try await Task.sleep(for: delay) }
        if failing.contains(agentID) { throw Failure() }
        return payloads[agentID] ?? DiffPayload(text: "")
    }
}

@MainActor @Suite("DiffModel")
struct DiffModelTests {
    @Test("a load goes from idle to loaded and builds the layout")
    func load() async {
        let source = FakeDiffSource()
        source.payloads["a"] = DiffPayload(text: DiffFixtures.threeFiles)
        let model = DiffModel(source: source)
        #expect(model.phase == .idle)
        await model.load(agentID: "a")
        #expect(model.phase == .loaded)
        #expect(model.document.files.count == 3)
        #expect(model.layoutVersion == 1)
        #expect(!model.layout.rows.isEmpty)
    }

    @Test("a failed load gives a plain message, not the raw error")
    func failure() async {
        let source = FakeDiffSource()
        source.failing = ["a"]
        let model = DiffModel(source: source)
        await model.load(agentID: "a")
        #expect(model.phase == .failed("The diff could not load."))
    }

    @Test("an empty diff is loaded with no file")
    func empty() async {
        let model = DiffModel(source: FakeDiffSource())
        await model.load(agentID: "none")
        #expect(model.phase == .loaded)
        #expect(model.document.isEmpty)
    }

    @Test("a cut by the sender reaches the document")
    func truncated() async {
        let source = FakeDiffSource()
        source.payloads["a"] = DiffPayload(text: DiffFixtures.threeFiles, isTruncated: true)
        let model = DiffModel(source: source)
        await model.load(agentID: "a")
        #expect(model.document.truncation == .source)
    }

    @Test("an older load never replaces a newer one")
    func staleLoad() async {
        let source = FakeDiffSource()
        source.payloads["slow"] = DiffPayload(text: DiffFixtures.threeFiles)
        source.payloads["fast"] = DiffPayload(text: "diff --git a/x b/x\nnew file mode 100644\n")
        source.delays["slow"] = .milliseconds(150)
        let model = DiffModel(source: source)
        async let slow: Void = model.load(agentID: "slow")
        // The fast load starts after the slow one and ends first. The slow one then must not win.
        try? await Task.sleep(for: .milliseconds(30))
        await model.load(agentID: "fast")
        await slow
        #expect(model.document.files.map(\.path) == ["x"])
    }

    @Test("toggle, collapse all and expand all rebuild the layout once each")
    func collapse() {
        let model = DiffModel(text: DiffFixtures.threeFiles)
        let version = model.layoutVersion
        model.toggle(file: 1)
        #expect(model.collapsed == [1])
        #expect(model.layoutVersion == version + 1)
        model.collapseAll()
        #expect(model.isAllCollapsed)
        #expect(model.layout.rows.count == 3)
        model.expandAll()
        #expect(model.collapsed.isEmpty)
        model.toggle(file: 99)
        #expect(model.layoutVersion == version + 3)
    }

    @Test("focus expands a collapsed file and asks for a scroll")
    func focus() {
        let model = DiffModel(text: DiffFixtures.threeFiles)
        model.collapseAll()
        model.focus(file: 2)
        #expect(!model.collapsed.contains(2))
        #expect(model.scrollRequest == DiffModel.ScrollRequest(file: 2, serial: 1))
        model.focus(file: 2)
        #expect(model.scrollRequest?.serial == 2)
        #expect(model.focus(path: "Tests/LinkTests/ReconnectTests.swift"))
        #expect(model.scrollRequest?.file == 1)
        #expect(!model.focus(path: "missing.txt"))
        #expect(model.scrollRequest?.file == 1)
    }
}
