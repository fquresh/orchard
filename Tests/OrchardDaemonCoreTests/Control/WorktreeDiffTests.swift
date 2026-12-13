import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

private let gitEnvironment = ProcessEnvironment.child(
    base: ProcessInfo.processInfo.environment,
    extra: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_DATE": "2026-12-10T12:00:00Z",
        "GIT_COMMITTER_DATE": "2026-12-10T12:00:00Z"])

@discardableResult
private func git(_ arguments: [String], in folder: String) -> String {
    let result = SystemProcessRunner().run(
        ProcessRequest(
            executable: "/usr/bin/git",
            arguments: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "init.defaultBranch=main", "-C", folder]
                + arguments, environment: gitEnvironment, timeoutMs: 20_000, maxOutputBytes: 1_048_576))
    guard case .exited(0, let stdout, _) = result else {
        Issue.record("git \(arguments.joined(separator: " ")) failed: \(result)")
        return ""
    }
    return String(decoding: stdout, as: UTF8.self)
}

/// A scripted git: it answers each command of `WorktreeDiff` with fixed bytes.
private func scriptedGit(tracked: [UInt8], untracked: [String: [UInt8]] = [:], head: Bool = true, trackedResult: ProcessResult? = nil) -> FakeProcessRunner {
    let runner = FakeProcessRunner()
    runner.on { request in
        let arguments = request.arguments
        func has(_ word: String) -> Bool { arguments.contains(word) }
        if has("rev-parse") { return head ? .ok("abc\n") : .exited(code: 1, stdout: [], stderr: []) }
        if has("hash-object") { return .ok("4b825dc642cb6eb9a060e54bf8d69288fbee4904\n") }
        if has("merge-base") { return .exited(code: 1, stdout: [], stderr: []) }
        if has("ls-files") { return .exited(code: 0, stdout: Array(untracked.keys.sorted().joined(separator: "\0").utf8) + (untracked.isEmpty ? [] : [0]), stderr: []) }
        if has("--no-index") {
            let name = arguments.last ?? ""
            return .exited(code: 1, stdout: untracked[name] ?? [], stderr: [])
        }
        if has("diff") { return trackedResult ?? .exited(code: 0, stdout: tracked, stderr: []) }
        return nil
    }
    return runner
}

private func maker(_ runner: any ProcessRunner) -> WorktreeDiff {
    WorktreeDiff(gitPath: "/usr/bin/git", environment: [:], runner: runner)
}

@Suite("worktree diff with a scripted git")
struct WorktreeDiffScriptedTests {
    @Test("the diff is the tracked diff and the untracked files, in that order")
    func combines() async throws {
        let runner = scriptedGit(tracked: Array("diff --git a/a b/a\n".utf8), untracked: ["new.txt": Array("diff --git a/new.txt b/new.txt\n".utf8)])
        let result = try await maker(runner).diff(path: "/work/api-tests", scope: .upstream).get()
        #expect(String(decoding: result.bytes, as: UTF8.self) == "diff --git a/a b/a\ndiff --git a/new.txt b/new.txt\n")
        #expect(!result.truncated)
        #expect(result.base == "head")
        #expect(result.etag.count == 16)
    }

    @Test("a diff above 2 MB is cut at a line end, and truncated is true")
    func capped() async throws {
        let line = [UInt8](repeating: 0x41, count: 99) + [0x0A]
        let big = Array([[UInt8]](repeating: line, count: 30_000).joined())
        #expect(big.count > WorktreeDiff.maxBytes)
        let result = try await maker(scriptedGit(tracked: big)).diff(path: "/w", scope: .head).get()
        #expect(result.truncated)
        #expect(result.bytes.count <= WorktreeDiff.maxBytes)
        #expect(result.bytes.count > WorktreeDiff.maxBytes - 100)
        #expect(result.bytes.last == 0x0A, "the cut is at a line end")
        #expect(WorktreeDiff.maxBytes == 2 * 1_048_576)
    }

    @Test("a diff of exactly 2 MB is not truncated")
    func exactCap() async throws {
        let line = [UInt8](repeating: 0x41, count: 1_023) + [0x0A]
        let exact = Array([[UInt8]](repeating: line, count: 2_048).joined())
        #expect(exact.count == WorktreeDiff.maxBytes)
        let result = try await maker(scriptedGit(tracked: exact)).diff(path: "/w", scope: .head).get()
        #expect(!result.truncated)
        #expect(result.bytes.count == exact.count)
    }

    @Test("output that git writes beyond its limit gives an empty truncated diff")
    func gitTooLarge() async throws {
        let result = try await maker(scriptedGit(tracked: [], trackedResult: .outputTooLarge)).diff(path: "/w", scope: .head).get()
        #expect(result.truncated)
        #expect(result.bytes.isEmpty)
    }

    @Test("more than 200 untracked files give a truncated diff of the first 200")
    func manyUntracked() async throws {
        var files: [String: [UInt8]] = [:]
        for number in 0..<250 { files[String(format: "f%03d.txt", number)] = Array("+\(number)\n".utf8) }
        let result = try await maker(scriptedGit(tracked: [], untracked: files)).diff(path: "/w", scope: .head).get()
        #expect(result.truncated)
        #expect(String(decoding: result.bytes, as: UTF8.self).split(separator: "\n").count == WorktreeDiff.maxUntrackedFiles)
    }

    @Test("a repo with no commit compares with the empty tree")
    func noCommit() async throws {
        let runner = scriptedGit(tracked: Array("x\n".utf8), head: false)
        _ = try await maker(runner).diff(path: "/w", scope: .head).get()
        let diffs = runner.requests.filter { $0.arguments.contains("diff") && !$0.arguments.contains("--no-index") }
        #expect(diffs.first?.arguments.contains("4b825dc642cb6eb9a060e54bf8d69288fbee4904") == true)
    }

    @Test("every git call has the safety flags: no optional locks, no external diff, no text conversion, no fsmonitor")
    func safetyFlags() async throws {
        let runner = scriptedGit(tracked: [], untracked: ["a": Array("x\n".utf8)])
        _ = try await maker(runner).diff(path: "/w", scope: .head).get()
        #expect(!runner.requests.isEmpty)
        for request in runner.requests {
            #expect(request.arguments.starts(with: ["--no-optional-locks", "-c", "core.fsmonitor=false"]))
            #expect(request.environment["GIT_OPTIONAL_LOCKS"] == "0")
            #expect(request.timeoutMs == WorktreeDiff.timeoutMs)
            if request.arguments.contains("diff") {
                #expect(request.arguments.contains("--no-ext-diff") && request.arguments.contains("--no-textconv"))
            }
        }
    }

    @Test("a folder that is not a repo gives a failure")
    func notARepo() async {
        let runner = FakeProcessRunner()
        runner.on { _ in .exited(code: 128, stdout: [], stderr: Array("fatal: not a git repository".utf8)) }
        let result = await maker(runner).diff(path: "/w", scope: .head)
        guard case .failure = result else {
            Issue.record("a failure was expected")
            return
        }
    }
}

@Suite("worktree diff on a real repo")
struct WorktreeDiffRealGitTests {
    private func makeRepo(_ dir: TempDir) -> String {
        let remote = dir.makeDir("remote.git")
        git(["init", "-q", "--bare"], in: remote)
        let repo = dir.makeDir("api-tests")
        git(["init", "-q"], in: repo)
        dir.write("api-tests/a.txt", "one\n")
        git(["add", "."], in: repo)
        git(["commit", "-q", "-m", "First commit"], in: repo)
        git(["remote", "add", "origin", remote], in: repo)
        git(["push", "-q", "-u", "origin", "main"], in: repo)
        return repo
    }

    private func real() -> WorktreeDiff {
        WorktreeDiff(gitPath: "/usr/bin/git", environment: gitEnvironment, runner: SystemProcessRunner())
    }

    @Test("an edit, a staged file, an untracked file and a binary file all show")
    func realChanges() async throws {
        let dir = TempDir("diff")
        let repo = makeRepo(dir)
        dir.write("api-tests/a.txt", "one\ntwo\n")
        dir.write("api-tests/staged.txt", "staged\n")
        git(["add", "staged.txt"], in: repo)
        dir.write("api-tests/untracked.txt", "fresh\n")
        dir.write("api-tests/blob.bin", bytes: [0, 1, 2, 3, 0, 255])
        let result = try await real().diff(path: repo, scope: .head).get()
        let text = String(decoding: result.bytes, as: UTF8.self)
        #expect(text.contains("diff --git a/a.txt b/a.txt"))
        #expect(text.contains("+two"))
        #expect(text.contains("diff --git a/staged.txt b/staged.txt"))
        #expect(text.contains("+++ b/untracked.txt"))
        #expect(text.contains("+fresh"))
        #expect(text.contains("Binary files /dev/null and b/blob.bin differ"))
        #expect(!result.truncated)
    }

    @Test("the upstream scope shows a commit that is not pushed, and the head scope does not")
    func realBase() async throws {
        let dir = TempDir("diff")
        let repo = makeRepo(dir)
        dir.write("api-tests/local.txt", "committed, not pushed\n")
        git(["add", "."], in: repo)
        git(["commit", "-q", "-m", "Local commit"], in: repo)
        let upstream = try await real().diff(path: repo, scope: .upstream).get()
        #expect(upstream.base == "upstream")
        #expect(String(decoding: upstream.bytes, as: UTF8.self).contains("+committed, not pushed"))
        let head = try await real().diff(path: repo, scope: .head).get()
        #expect(head.base == "head")
        #expect(head.bytes.isEmpty)
        #expect(head.etag != upstream.etag)
    }

    @Test("a repo with no commit still gives the diff of its files")
    func realNoCommit() async throws {
        let dir = TempDir("diff")
        let repo = dir.makeDir("fresh")
        git(["init", "-q"], in: repo)
        dir.write("fresh/a.txt", "hello\n")
        git(["add", "a.txt"], in: repo)
        let result = try await real().diff(path: repo, scope: .head).get()
        #expect(String(decoding: result.bytes, as: UTF8.self).contains("+hello"))
    }

    @Test("a repo config that names an external diff program or a text filter does not run it")
    func hostileConfig() async throws {
        let dir = TempDir("diff")
        let repo = makeRepo(dir)
        let marker = dir.sub("marker-ran")
        let script = dir.write("tool.sh", "#!/bin/sh\ntouch \(marker)\n")
        chmod(script, 0o755)
        git(["config", "diff.external", script], in: repo)
        git(["config", "diff.evil.textconv", script], in: repo)
        dir.write("api-tests/.gitattributes", "*.txt diff=evil\n")
        dir.write("api-tests/a.txt", "changed\n")
        let result = try await real().diff(path: repo, scope: .head).get()
        #expect(String(decoding: result.bytes, as: UTF8.self).contains("+changed"))
        #expect(!FileManager.default.fileExists(atPath: marker), "the diff ran a program of the repo config")
    }

    @Test("a folder that is not a repo gives a failure")
    func notARepo() async {
        let dir = TempDir("diff")
        let result = await real().diff(path: dir.makeDir("plain"), scope: .head)
        guard case .failure = result else {
            Issue.record("a failure was expected")
            return
        }
    }
}
