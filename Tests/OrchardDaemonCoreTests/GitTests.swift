import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// The environment of git in a test: no global config and no system config, so the result does not depend on the machine.
private let gitEnvironment = ProcessEnvironment.child(
    base: ProcessInfo.processInfo.environment,
    extra: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_DATE": "2026-12-10T12:00:00Z",
        "GIT_COMMITTER_DATE": "2026-12-10T12:00:00Z"])

/// Runs git for the setup of a test and fails the test on an error.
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

extension GitPoller {
    /// Calls `poll` until no work is due now, as the daemon does. Returns `true` when a call changed something.
    @discardableResult
    func pollAll(clock: FakeClock) -> Bool {
        var changed = false
        var calls = 0
        repeat {
            if poll() { changed = true }
            calls += 1
        } while (nextDue().map { $0 <= clock.now() } ?? false) && calls < 50
        #expect(calls < 50)
        return changed
    }
}

@Suite("Git parsers")
struct GitParserTests {
    @Test("a status with an upstream, each entry kind and unknown lines")
    func fullStatus() {
        let text = """
            # branch.oid 0123456789abcdef0123456789abcdef01234567
            # branch.head feature/login
            # branch.upstream origin/feature/login
            # branch.ab +3 -2
            # stash 4
            1 M. N... 100644 100644 100644 aaaa bbbb src/a.swift
            1 .M N... 100644 100644 100644 aaaa bbbb src/b.swift
            1 MM N... 100644 100644 100644 aaaa bbbb src/c.swift
            2 R. N... 100644 100644 100644 aaaa bbbb R100 src/new.swift\tsrc/old.swift
            u UU N... 100644 100644 100644 100644 aaaa bbbb cccc src/conflict.swift
            ? notes.txt
            ? "quoted name.txt"
            ! build/
            9 a future kind
            1 damaged
            """
        let status = GitStatusParser.parse(Array(text.utf8))
        #expect(status.oid == "0123456789abcdef0123456789abcdef01234567")
        #expect(status.branch == "feature/login")
        #expect(status.upstream == "origin/feature/login")
        #expect(status.ahead == 3)
        #expect(status.behind == 2)
        #expect(status.staged == 3)
        #expect(status.unstaged == 3)
        #expect(status.untracked == 2)
    }

    @Test("a detached head, a repo with no commit, and damaged headers")
    func edgeStatus() {
        let detached = GitStatusParser.parse(Array("# branch.oid abc1234\n# branch.head (detached)\n".utf8))
        #expect(detached.branch == nil)
        #expect(detached.oid == "abc1234")
        let initial = GitStatusParser.parse(Array("# branch.oid (initial)\n# branch.head main\n? a\n".utf8))
        #expect(initial.oid == nil)
        #expect(initial.branch == "main")
        #expect(initial.untracked == 1)
        let damaged = GitStatusParser.parse(Array("# branch.ab 3 2\n# branch.ab +x -1\n#\n\n\u{0}\u{1}".utf8))
        #expect(damaged == GitStatus())
        #expect(GitStatusParser.parse([]) == GitStatus())
    }

    @Test("the location parser finds the repo root of a worktree and of a bare repo")
    func location() {
        #expect(
            GitLocationParser.parse(Array("/home/dev/api\n/home/dev/api/.git\n".utf8))
                == GitLocation(worktree: "/home/dev/api", repoRoot: "/home/dev/api"))
        #expect(
            GitLocationParser.parse(Array("/home/dev/api-wt/lane-a\n/home/dev/api/.git/\n".utf8))
                == GitLocation(worktree: "/home/dev/api-wt/lane-a", repoRoot: "/home/dev/api"))
        #expect(
            GitLocationParser.parse(Array("/home/dev/wt/a\n/home/dev/repo.git\n".utf8))
                == GitLocation(worktree: "/home/dev/wt/a", repoRoot: "/home/dev/repo.git"))
        #expect(GitLocationParser.parse(Array("relative\n.git\n".utf8)) == nil)
        #expect(GitLocationParser.parse(Array("/only/one/line\n".utf8)) == nil)
        #expect(GitLocationParser.parse([]) == nil)
    }

    @Test("the commit parser reads hash, time and subject")
    func commit() {
        let text = "0123456789abcdef0123456789abcdef01234567\u{1F}1796904000\u{1F}Fix the login test\n"
        #expect(
            GitCommitParser.parse(Array(text.utf8))
                == CommitInfo(hash: "0123456789abcdef0123456789abcdef01234567", subject: "Fix the login test", tsMs: 1_796_904_000_000))
        #expect(GitCommitParser.parse(Array("zz\u{1F}1\u{1F}x".utf8)) == nil)
        #expect(GitCommitParser.parse(Array("no separators".utf8)) == nil)
    }
}

@Suite("GitPoller on real repos")
struct GitPollerTests {
    /// Creates a repo with one commit and a remote with the same commit, in a temporary folder.
    private func makeRepo(_ dir: TempDir) -> (repo: String, remote: String) {
        let remote = dir.makeDir("remote.git")
        git(["init", "-q", "--bare"], in: remote)
        let repo = dir.makeDir("api-tests")
        git(["init", "-q"], in: repo)
        dir.write("api-tests/a.txt", "one\n")
        dir.write("api-tests/b.txt", "two\n")
        git(["add", "."], in: repo)
        git(["commit", "-q", "-m", "First commit"], in: repo)
        git(["remote", "add", "origin", remote], in: repo)
        git(["push", "-q", "-u", "origin", "main"], in: repo)
        return (repo, remote)
    }

    private func poller(_ clock: FakeClock) -> GitPoller {
        GitPoller(options: GitPollerOptions(environment: gitEnvironment), runner: SystemProcessRunner(), clock: clock)
    }

    @Test("a worktree with an upstream gives branch, ahead, behind, counts and the last commit")
    func repoWithUpstream() {
        let dir = TempDir()
        let (repo, remote) = makeRepo(dir)
        // One commit ahead of the remote, and one commit of another clone behind.
        let other = dir.sub("other")
        git(["clone", "-q", remote, other], in: dir.path)
        dir.write("other/c.txt", "three\n")
        git(["add", "."], in: other)
        git(["commit", "-q", "-m", "Remote work"], in: other)
        git(["push", "-q"], in: other)
        git(["fetch", "-q"], in: repo)
        dir.write("api-tests/d.txt", "four\n")
        git(["add", "d.txt"], in: repo)
        git(["commit", "-q", "-m", "Local work"], in: repo)
        // One staged change, one change that is not staged, one untracked file.
        dir.write("api-tests/a.txt", "one changed\n")
        git(["add", "a.txt"], in: repo)
        dir.write("api-tests/b.txt", "two changed\n")
        dir.write("api-tests/new.txt", "new\n")
        dir.makeDir("api-tests/sub")

        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([repo, repo + "/sub"], active: [])
        #expect(poller.pollAll(clock: clock))
        #expect(poller.worktrees.count == 1)
        #expect(poller.worktreeID(cwd: repo) == repo)
        #expect(poller.worktreeID(cwd: repo + "/sub") == repo)
        guard let record = poller.worktrees[repo] else {
            Issue.record("no record")
            return
        }
        #expect(record.repoRoot == repo)
        #expect(record.branch == "main")
        #expect(record.upstream == "origin/main")
        #expect(record.ahead == 1)
        #expect(record.behind == 1)
        #expect(record.staged == 1)
        #expect(record.unstaged == 1)
        #expect(record.untracked == 1)
        #expect(record.lastCommit?.subject == "Local work")
        #expect(record.lastCommit?.tsMs == 1_796_904_000_000)
        #expect(poller.health.health == .ok)
    }

    @Test("no repo, a deleted folder and a bare repo give no worktree")
    func noWorktree() {
        let dir = TempDir()
        let plain = dir.makeDir("plain")
        let bare = dir.makeDir("bare.git")
        git(["init", "-q", "--bare"], in: bare)
        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([plain, bare, dir.sub("deleted")], active: [])
        poller.pollAll(clock: clock)
        #expect(poller.worktrees.isEmpty)
        #expect(poller.worktreeID(cwd: plain) == nil)
        #expect(poller.worktreeID(cwd: bare) == nil)
        #expect(poller.health.health == .ok)
    }

    @Test("a detached head and a repo with no commit")
    func detachedAndEmpty() {
        let dir = TempDir()
        let (repo, _) = makeRepo(dir)
        git(["checkout", "-q", "--detach", "HEAD"], in: repo)
        let empty = dir.makeDir("empty")
        git(["init", "-q"], in: empty)
        dir.write("empty/x.txt", "x\n")
        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([repo, empty], active: [])
        poller.pollAll(clock: clock)
        #expect(poller.worktrees[repo]?.branch == nil)
        #expect(poller.worktrees[repo]?.lastCommit?.subject == "First commit")
        #expect(poller.worktrees[empty]?.branch == "main")
        #expect(poller.worktrees[empty]?.lastCommit == nil)
        #expect(poller.worktrees[empty]?.untracked == 1)
    }

    @Test("a linked worktree is its own entity with the repo root of the main worktree")
    func linkedWorktree() {
        let dir = TempDir()
        let (repo, _) = makeRepo(dir)
        let lane = dir.sub("lanes/lane-a")
        git(["worktree", "add", "-q", "-b", "lane/a", lane], in: repo)
        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([repo, lane], active: [])
        poller.pollAll(clock: clock)
        #expect(poller.worktrees.count == 2)
        #expect(poller.worktrees[lane]?.repoRoot == repo)
        #expect(poller.worktrees[lane]?.branch == "lane/a")
        #expect(poller.worktrees[repo]?.branch == "main")
    }

    @Test("the poll plan: 60 s when idle, 10 s when active, 1 s after an event, and at most one poll each 2 s")
    func schedule() {
        let dir = TempDir()
        let (repo, _) = makeRepo(dir)
        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([repo], active: [])
        let start = clock.now()
        #expect(poller.nextDue() == start)
        poller.pollAll(clock: clock)
        #expect(poller.nextDue() == start + 60_000)

        poller.setFolders([repo], active: [repo])
        clock.advance(ms: 60_000)
        poller.pollAll(clock: clock)
        #expect(poller.nextDue() == start + 70_000)

        // An event right after a poll waits for the gap of 2 s.
        clock.advance(ms: 500)
        poller.noteEvent(cwd: repo)
        #expect(poller.nextDue() == start + 62_000)
        // The change of a file shows after the poll.
        dir.write("api-tests/a.txt", "changed\n")
        #expect(!poller.pollAll(clock: clock))
        clock.advance(ms: 1_500)
        #expect(poller.pollAll(clock: clock))
        #expect(poller.worktrees[repo]?.unstaged == 1)
    }

    @Test("a worktree that goes away is dropped, and a folder that no agent names any more is dropped")
    func removal() throws {
        let dir = TempDir()
        let (repo, _) = makeRepo(dir)
        let lane = dir.sub("lanes/lane-a")
        git(["worktree", "add", "-q", "-b", "lane/a", lane], in: repo)
        let clock = FakeClock()
        let poller = poller(clock)
        poller.setFolders([repo, lane], active: [])
        poller.pollAll(clock: clock)
        #expect(poller.worktrees.count == 2)
        try FileManager.default.removeItem(atPath: lane)
        clock.advance(ms: 60_000)
        #expect(poller.pollAll(clock: clock))
        #expect(poller.worktrees.keys.sorted() == [repo])
        poller.setFolders([], active: [])
        #expect(poller.worktrees.isEmpty)
        #expect(poller.nextDue() == nil)
    }

    @Test("a failing git lowers the health and keeps the last record")
    func failure() {
        let dir = TempDir()
        let (repo, _) = makeRepo(dir)
        let clock = FakeClock()
        let runner = FakeProcessRunner()
        let real = SystemProcessRunner()
        let fail = Locked(false)
        runner.on { request in fail.value && request.arguments.contains("status") ? .timedOut : real.run(request) }
        let poller = GitPoller(options: GitPollerOptions(environment: gitEnvironment), runner: runner, clock: clock)
        poller.setFolders([repo], active: [])
        poller.pollAll(clock: clock)
        #expect(poller.worktrees[repo]?.branch == "main")
        fail.value = true
        clock.advance(ms: 60_000)
        poller.pollAll(clock: clock)
        #expect(poller.worktrees[repo]?.branch == "main")
        #expect(poller.health.health == .degraded)
        #expect(poller.health.detail == "git status failed in a worktree: no result in time")
        // Each git command has the flag and a timeout.
        for request in runner.requests {
            #expect(request.arguments.first == "--no-optional-locks")
            #expect(request.timeoutMs == 5_000)
        }
    }
}
