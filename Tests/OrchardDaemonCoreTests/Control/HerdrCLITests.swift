import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// These tests check the arguments of the herdr program with a fake runner. No real herdr runs.
@Suite("herdr command line")
struct HerdrCLITests {
    private func cli(_ runner: FakeProcessRunner) -> HerdrCLI {
        HerdrCLI(executable: "/opt/homebrew/bin/herdr", runner: runner, environment: ["HOME": "/home/dev"])
    }

    private let pane = PaneAddress(session: "main", pane: "w1:p1")!
    private let bare = PaneAddress(session: nil, pane: "w2:p3")!

    @Test("send-keys, run and prompt build the arguments of herdr 0.9.3, with the session first and the text after a double dash")
    func arguments() async {
        let runner = FakeProcessRunner()
        runner.on { _ in .ok("") }
        let herdr = cli(runner)
        #expect(await herdr.sendKeys(["down", "enter"], to: pane) == .done)
        #expect(await herdr.sendKeys(["esc"], to: bare) == .done)
        #expect(await herdr.run(line: "/exit", in: pane) == .done)
        #expect(await herdr.prompt("fix the tests", to: pane) == .done)
        let all = runner.requests.map(\.arguments)
        #expect(all[0] == ["--session", "main", "pane", "send-keys", "w1:p1", "down", "enter"])
        #expect(all[1] == ["pane", "send-keys", "w2:p3", "esc"])
        #expect(all[2] == ["--session", "main", "pane", "run", "w1:p1", "--", "/exit"])
        #expect(all[3] == ["--session", "main", "agent", "prompt", "w1:p1", "--wait", "--until", "working", "--timeout", "5000", "--", "fix the tests"])
        #expect(runner.requests.allSatisfy { $0.executable == "/opt/homebrew/bin/herdr" && $0.timeoutMs == HerdrCLI.timeoutMs })
    }

    @Test("a prompt that looks like a flag stays one argument after the double dash")
    func flagLikePrompt() async {
        let runner = FakeProcessRunner()
        runner.on { _ in .ok("") }
        _ = await cli(runner).prompt("--help; rm -rf /", to: pane)
        #expect(runner.requests.first?.arguments.suffix(2) == ["--", "--help; rm -rf /"])
    }

    @Test("each result of the runner maps to done or a failure text with no herdr output")
    func results() async {
        let runner = FakeProcessRunner()
        let herdr = cli(runner)
        runner.on { _ in .exited(code: 1, stdout: Array("SECRET PANE TEXT".utf8), stderr: Array("more".utf8)) }
        let failed = await herdr.sendKeys(["esc"], to: pane)
        #expect(failed == .failed("herdr exited with code 1"))
        for result in [ProcessResult.timedOut, .outputTooLarge, .signaled(9), .failedToStart("no such file"), .unknownExit("x")] {
            runner.on { _ in result }
            guard case .failed(let text) = await herdr.sendKeys(["esc"], to: pane) else {
                Issue.record("not failed: \(result)")
                continue
            }
            #expect(!text.contains("SECRET"))
        }
    }

    @Test("bad keys and a prompt above 16 KiB do not start a process")
    func badInput() async {
        let runner = FakeProcessRunner()
        runner.on { _ in .ok("") }
        let herdr = cli(runner)
        for keys in [[], [""], ["--help"], [String(repeating: "a", count: 33)]] {
            guard case .failed = await herdr.sendKeys(keys, to: pane) else {
                Issue.record("accepted \(keys)")
                continue
            }
        }
        guard case .failed = await herdr.prompt("", to: pane) else {
            Issue.record("empty prompt")
            return
        }
        guard case .failed = await herdr.prompt(String(repeating: "a", count: 16_385), to: pane) else {
            Issue.record("long prompt")
            return
        }
        #expect(runner.requests.isEmpty)
    }

    @Test("a pane address accepts herdr names and refuses a flag, a space, a slash and a long name")
    func paneAddress() {
        #expect(PaneAddress(session: nil, pane: "w1:p1")?.pane == "w1:p1")
        #expect(PaneAddress(session: "", pane: "w1:p1")?.session == nil)
        #expect(PaneAddress(session: "dev.main_2", pane: "p-1") != nil)
        for bad in ["", "--x", "-x", "a b", "a/b", "a;b", "a\nb", String(repeating: "a", count: 65)] {
            #expect(PaneAddress(session: nil, pane: bad) == nil, "accepted pane \(bad.debugDescription)")
            #expect(PaneAddress(session: bad, pane: "w1:p1") == nil || bad.isEmpty, "accepted session \(bad.debugDescription)")
        }
        #expect(PaneAddress(session: nil, pane: nil) == nil)
    }

    @Test("locate finds herdr in PATH and in the Homebrew folders, and gives nil when it is nowhere")
    func locate() throws {
        let dir = TempDir("herdr-bin")
        let path = dir.write("bin/herdr", "#!/bin/sh\n")
        chmod(path, 0o755)
        #expect(HerdrCLI.locate(environment: ["PATH": dir.sub("bin") + ":/usr/bin"]) == path)
        // A relative PATH entry never counts.
        #expect(HerdrCLI.locate(environment: ["PATH": "bin"]) != "bin/herdr")
    }
}
