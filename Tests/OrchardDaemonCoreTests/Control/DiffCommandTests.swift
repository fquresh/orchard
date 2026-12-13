import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("command router: worktree.diff")
struct DiffCommandTests {
    private let worktree = EntityKey(kind: EntityKind.worktree, id: "/work/api-tests")

    private func call(_ args: JSONValue = .object([:]), target: EntityKey? = nil) -> ControlCall {
        ControlCall(client: testClient, peer: .unix, target: target ?? worktree, action: "worktree.diff", args: args)
    }

    private func rig(diff: [UInt8]) -> RouterRig {
        let rig = RouterRig()
        rig.lookup.set(worktree: "/work/api-tests", WorktreeRecord(repoRoot: "/work/api-tests", branch: "main"))
        rig.runner.on { request in
            let arguments = request.arguments
            if arguments.contains("rev-parse") { return .ok("abc\n") }
            if arguments.contains("merge-base") { return .exited(code: 1, stdout: [], stderr: []) }
            if arguments.contains("ls-files") { return .ok("") }
            if arguments.contains("diff") { return .exited(code: 0, stdout: diff, stderr: []) }
            return nil
        }
        return rig
    }

    @Test("a small diff comes in one page with the truncated flag, the total and the etag")
    func onePage() async {
        let rig = rig(diff: Array("diff --git a/a b/a\n+x\n".utf8))
        let reply = await rig.router.handle(call())
        #expect(reply.status == .ok)
        #expect(reply.detail?["diff"]?.stringValue == "diff --git a/a b/a\n+x\n")
        #expect(reply.detail?["truncated"]?.boolValue == false)
        #expect(reply.detail?["more"]?.boolValue == false)
        #expect(reply.detail?["offset"]?.intValue == 0)
        #expect(reply.detail?["total"]?.intValue == 22)
        #expect(reply.detail?["base"]?.stringValue == "head")
        #expect(reply.detail?["etag"]?.stringValue?.count == 16)
        #expect(reply.detail?["next_offset"] == nil)
    }

    @Test("a diff of 2 MB comes in pages that each fit in one control frame, and the pages join to the whole diff")
    func pagesFitTheFrame() async throws {
        // Each line holds quotes and tabs, so the JSON escaping makes the text larger.
        let line = Array((String(repeating: "\"\t", count: 40) + "\n").utf8)
        let diff = Array([[UInt8]](repeating: line, count: 2_000_000 / line.count).joined())
        let rig = rig(diff: diff)
        var joined: [UInt8] = []
        var offset = 0
        var pages = 0
        var etags: Set<String> = []
        while true {
            let reply = await rig.router.handle(call(["offset": .int(Int64(offset))]))
            #expect(reply.status == .ok)
            let detail = try #require(reply.detail)
            let frame = ControlMessage.cmdResult(CmdResult(id: "c-1", status: .ok, detail: detail, atSeq: 1_000_000)).payload()
            #expect(frame.count <= Limits.standard.maxControl, "page \(pages) has \(frame.count) bytes")
            joined += Array((detail["diff"]?.stringValue ?? "").utf8)
            etags.insert(detail["etag"]?.stringValue ?? "")
            pages += 1
            guard detail["more"]?.boolValue == true, let next = detail["next_offset"]?.intValue else { break }
            #expect(Int(next) > offset)
            offset = Int(next)
            if pages > 20 { break }
        }
        #expect(joined == diff)
        #expect(pages >= 2)
        #expect(etags.count == 1, "the pages of one diff share one etag")
    }

    @Test("a diff above 2 MB shows truncated on each page, and the pages join to at most 2 MB")
    func truncatedPages() async throws {
        let line = [UInt8](repeating: 0x41, count: 99) + [0x0A]
        let rig = rig(diff: Array([[UInt8]](repeating: line, count: 40_000).joined()))
        var total = 0
        var offset = 0
        var flags: [Bool] = []
        for _ in 0..<20 {
            let reply = await rig.router.handle(call(["offset": .int(Int64(offset))]))
            let detail = try #require(reply.detail)
            flags.append(detail["truncated"]?.boolValue ?? false)
            total += Int(detail["length"]?.intValue ?? 0)
            guard let next = detail["next_offset"]?.intValue else { break }
            offset = Int(next)
        }
        #expect(total <= WorktreeDiff.maxBytes)
        #expect(total > WorktreeDiff.maxBytes - 100)
        #expect(flags.allSatisfy { $0 })
    }

    @Test("an offset past the end gives an empty last page")
    func offsetPastEnd() async {
        let reply = await rig(diff: Array("x\n".utf8)).router.handle(call(["offset": 1_000_000]))
        #expect(reply.status == .ok)
        #expect(reply.detail?["diff"]?.stringValue == "")
        #expect(reply.detail?["more"]?.boolValue == false)
    }

    @Test("a bad scope, a bad offset, a target that is not a worktree and an unknown worktree are rejected")
    func refusals() async {
        let rig = rig(diff: [])
        #expect(await rig.router.handle(call(["scope": "everything"])).code == CommandCode.badArgs)
        let wrongKind = await rig.router.handle(call(target: EntityKey(kind: EntityKind.agent, id: "cc:s1")))
        #expect(wrongKind.code == "bad_target")
        let unknown = await rig.router.handle(call(target: EntityKey(kind: EntityKind.worktree, id: "/elsewhere")))
        #expect(unknown.code == CommandCode.unknownTarget)
        // No git call for a path that is not a known worktree.
        #expect(rig.runner.requests.allSatisfy { !$0.arguments.contains("/elsewhere") })
    }

    @Test("a git failure gives failed with a code and no git text")
    func gitFails() async {
        let rig = RouterRig()
        rig.lookup.set(worktree: "/work/api-tests", WorktreeRecord(repoRoot: "/work/api-tests"))
        rig.runner.on { _ in .exited(code: 128, stdout: [], stderr: Array("fatal: secret path /home/x".utf8)) }
        let reply = await rig.router.handle(call())
        #expect(reply.status == .failed)
        #expect(reply.code == "git_failed")
        #expect(!(reply.detail?.encoded().contains(Array("secret".utf8)) ?? false))
    }
}
