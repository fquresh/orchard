import Foundation
@testable import OrchardDaemonCore
import Synchronization
import Testing

private let pane = PaneKey(session: "", pane: "w1:p2")
private let esc = "\u{1B}"

/// A herdr that plays a script of screens. It records each call, and it never starts a real process.
private final class FakeHerdrPane: @unchecked Sendable {
    let runner = FakeProcessRunner()
    private let screens = Mutex<[ProcessResult]>([])

    init() {
        runner.on { [self] request in
            guard request.arguments.contains("read") else {
                return request.arguments.contains("send-keys") || request.arguments.contains("send-text") ? .ok("{}") : nil
            }
            return screens.withLock { $0.count > 1 ? $0.removeFirst() : $0.first }
        }
    }

    func script(_ results: [ProcessResult]) { screens.withLock { $0 = results } }
    static func screen(_ text: String, revision: Int? = nil) -> ProcessResult {
        let revisionText = revision.map { ",\"revision\":\($0)" } ?? ""
        return .ok("{\"result\":{\"type\":\"pane_read\",\"read\":{\"text\":\(jsonString(text))\(revisionText)}}}")
    }

    var requests: [ProcessRequest] { runner.requests }
    func source(sleep: @escaping @Sendable (Duration) async -> Void = { _ in await Task.yield() }) -> HerdrPaneSource {
        HerdrPaneSource(executable: "/opt/test/herdr", runner: runner, environment: ["HOME": "/home/test", "HERDR_PANE_ID": "x"], sleep: sleep)
    }
}

@Suite("herdr pane source")
struct HerdrPaneSourceTests {
    @Test("a screen text keeps its colors and loses every other escape sequence")
    func cleaning() {
        let text = "\(esc)[31mred\(esc)[0m ok\(esc)]52;c;SGVsbG8=\u{07}\(esc)[2J\(esc)[10;5H\(esc)]0;title\(esc)\\end\(esc)Pdcs\(esc)\\\u{07}\ttab"
        #expect(AnsiScreen.lines(from: text) == ["\(esc)[31mred\(esc)[0m okend tab"])
        #expect(AnsiScreen.lines(from: "a\r\nb\n") == ["a", "b"])
        // A truncated sequence at the end is dropped, not sent.
        #expect(AnsiScreen.lines(from: "x\(esc)[3") == ["x"])
        // The limits hold.
        #expect(AnsiScreen.lines(from: String(repeating: "x\n", count: 900)).count == AnsiScreen.maxRows)
        #expect(AnsiScreen.lines(from: String(repeating: "y", count: 10_000))[0].utf8.count == AnsiScreen.maxLineBytes)
        #expect(AnsiScreen.lines(from: "\(esc)[" + String(repeating: "1;", count: 100) + "mz") == ["z"])
    }

    @Test("repaint draws each row, and a delta rewrites only the changed rows")
    func encoding() {
        let old = ["one", "two", "three", "four"]
        let text = { (bytes: [UInt8]?) in bytes.map { String(decoding: $0, as: UTF8.self) } }
        #expect(AnsiScreen.delta(from: old, to: old) == nil)
        #expect(text(AnsiScreen.repaint(old))?.hasPrefix("\(esc)[0m\(esc)[H\(esc)[2J\(esc)[1;1Hone") == true)
        #expect(text(AnsiScreen.delta(from: old, to: ["one", "two", "THREE", "four"])) == "\(esc)[3;1HTHREE\(esc)[0m\(esc)[K")
        // More than half of the rows change: a full repaint.
        #expect(AnsiScreen.delta(from: old, to: ["a", "b", "c", "four"]) == AnsiScreen.repaint(["a", "b", "c", "four"]))
        // A new row count: a full repaint.
        #expect(AnsiScreen.delta(from: old, to: ["one"]) == AnsiScreen.repaint(["one"]))
    }

    @Test("the reply of pane read: JSON with a revision, a plain text, or a fault")
    func parsing() {
        let json = Array("{\"result\":{\"type\":\"pane_read\",\"read\":{\"text\":\"hi\\nthere\",\"revision\":7,\"truncated\":false}}}".utf8)
        #expect(HerdrPaneCLI.parseRead(json) == .screen(text: "hi\nthere", revision: 7))
        #expect(HerdrPaneCLI.parseRead(Array("{\"read\":{\"text\":\"a\"}}".utf8)) == .screen(text: "a", revision: nil))
        #expect(HerdrPaneCLI.parseRead(Array("plain screen".utf8)) == .screen(text: "plain screen", revision: nil))
        #expect(HerdrPaneCLI.parseRead(Array("{\"broken".utf8)) == .failed("herdr gave a reply that is not JSON"))
        #expect(HerdrPaneCLI.parseRead(Array("{\"result\":{}}".utf8)) == .failed("herdr gave a reply with no screen text"))
        #expect(HerdrPaneCLI.isMissing(Array("{\"error\":{\"code\":\"pane_not_found\"}}".utf8)))
        #expect(!HerdrPaneCLI.isMissing(Array("{\"error\":{\"code\":\"busy\"}}".utf8)))
    }

    @Test("input becomes one send-keys call for each run of keys and one send-text call for each text")
    func inputCalls() async {
        let herdr = FakeHerdrPane()
        let source = herdr.source()
        let ok = await source.send(
            pane: PaneKey(session: "work", pane: "w1:p2"),
            inputs: [.key("ctrl+c"), .key("esc"), .text("-rf now"), .text("go"), .key("enter")])
        #expect(ok)
        let calls = herdr.requests.map(\.arguments)
        #expect(calls == [
            ["--session", "work", "pane", "send-keys", "w1:p2", "ctrl+c", "esc"],
            ["--session", "work", "pane", "send-text", "w1:p2", "--", "-rf now"],
            ["--session", "work", "pane", "send-text", "w1:p2", "go"],
            ["--session", "work", "pane", "send-keys", "w1:p2", "enter"],
        ])
        #expect(herdr.requests.allSatisfy { $0.executable == "/opt/test/herdr" })
        // The child gets no herdr variable of the daemon.
        #expect(herdr.requests.allSatisfy { $0.environment["HERDR_PANE_ID"] == nil && $0.environment["HOME"] == "/home/test" })
    }

    @Test("a failed send reports false")
    func sendFails() async {
        let runner = FakeProcessRunner()
        runner.on { _ in .exited(code: 1, stdout: [], stderr: Array("{\"error\":{\"code\":\"invalid_key\"}}".utf8)) }
        let source = HerdrPaneSource(executable: "/opt/test/herdr", runner: runner, environment: [:])
        #expect(await source.send(pane: pane, inputs: [.key("nonsense")]) == false)
    }

    @Test("resize is ignored with a note and calls no process")
    func resize() async {
        let herdr = FakeHerdrPane()
        let outcome = await herdr.source().resize(pane: pane, cols: 100, rows: 30)
        guard case .ignored(let note) = outcome else { Issue.record("the resize was not ignored"); return }
        #expect(note.contains("splits"))
        #expect(herdr.requests.isEmpty)
    }

    @Test("attach: the screen gives a size, a missing pane gives notFound, a fault gives failed")
    func attach() async {
        let herdr = FakeHerdrPane()
        herdr.script([FakeHerdrPane.screen("hello\nworld wide line\n")])
        guard case .success(let attachment) = await herdr.source().attach(pane: pane, cols: 80, rows: 24) else {
            Issue.record("attach failed")
            return
        }
        #expect(attachment.rows == 2)
        #expect(attachment.cols == 20)
        // The only calls are reads of the screen.
        #expect(herdr.requests.map(\.arguments) == [["pane", "read", "w1:p2", "--source", "visible", "--format", "ansi"]])

        herdr.script([.exited(code: 1, stdout: [], stderr: Array("pane_not_found".utf8))])
        #expect(await herdr.source().attach(pane: pane, cols: 80, rows: 24).failureValue == .notFound)
        herdr.script([.timedOut])
        #expect(await herdr.source().attach(pane: pane, cols: 80, rows: 24).failureValue == .failed("herdr did not answer in time"))
    }

    @Test("the feed: screen on request, deltas on change, nothing on the same revision, exit when the pane is gone")
    func feed() async throws {
        let herdr = FakeHerdrPane()
        herdr.script([
            FakeHerdrPane.screen("alpha\nbeta", revision: 1),  // attach
            FakeHerdrPane.screen("alpha\nbeta", revision: 1),  // the same revision: no event
            FakeHerdrPane.screen("alpha\nBETA", revision: 2),  // one row changed
            .exited(code: 1, stdout: [], stderr: Array("pane_not_found".utf8)),
        ])
        guard case .success(let attachment) = await herdr.source().attach(pane: pane, cols: 80, rows: 24) else {
            Issue.record("attach failed")
            return
        }
        let feed = attachment.feed
        await feed.requestScreen()
        let first = await feed.next()
        #expect(first == .screen(AnsiScreen.repaint(["alpha", "beta"])))
        let second = await feed.next()
        #expect(second == .bytes(Array("\(esc)[2;1HBETA\(esc)[0m\(esc)[K".utf8)))
        // A screen request now shows the state after that delta.
        await feed.requestScreen()
        #expect(await feed.next() == .screen(AnsiScreen.repaint(["alpha", "BETA"])))
        #expect(await feed.next() == .exited)
        #expect(await feed.next() == nil)
    }

    @Test("the feed ends after 5 failed reads in a row, and a good read resets the count")
    func feedFaults() async {
        let herdr = FakeHerdrPane()
        herdr.script([FakeHerdrPane.screen("a", revision: 1)] + [ProcessResult](repeating: .timedOut, count: 4) + [FakeHerdrPane.screen("b", revision: 2)]
            + [ProcessResult](repeating: .timedOut, count: 5))
        guard case .success(let attachment) = await herdr.source().attach(pane: pane, cols: 80, rows: 24) else {
            Issue.record("attach failed")
            return
        }
        // One row of one changed: more than half, so a full repaint.
        #expect(await attachment.feed.next() == .bytes(AnsiScreen.repaint(["b"])))
        #expect(await attachment.feed.next() == nil)
    }

    @Test("close stops a waiting feed")
    func closeFeed() async {
        let herdr = FakeHerdrPane()
        herdr.script([FakeHerdrPane.screen("a", revision: 1)])
        guard case .success(let attachment) = await herdr.source().attach(pane: pane, cols: 80, rows: 24) else {
            Issue.record("attach failed")
            return
        }
        let reader = Task { await attachment.feed.next() }
        await attachment.feed.close()
        #expect(await reader.value == nil)
    }
}

extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
