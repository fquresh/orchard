// The pane model: the stream request, the phases, the input rules, the security rules and the credit.
import AppKit
import OrchCore
import Testing

@testable import OrchUI

/// A model with a fake provider, a manual scheduler and a recording sink.
@MainActor
final class ModelRig {
    let provider = FakeTerminalProvider()
    let scheduler = ManualScheduler()
    let sink = RecordingSink()
    let model: TerminalPaneModel

    init(access: TerminalAccess = .interactive) {
        let scheduler = scheduler
        model = TerminalPaneModel(
            target: testAgent, access: access, provider: provider,
            makePump: { feed, consumed in
                TerminalPump(feed: feed, consumed: consumed, now: { 0 }, schedule: { scheduler.schedule($0, $1) })
            })
        model.bind(sink)
    }

    var control: FakeTerminalControl { provider.last! }

    func open(snapshot: SnapshotKind = .screen, resumed: Bool = false) {
        model.start(cols: 100, rows: 30)
        control.emit(
            .opened(StreamInfo(stream: "s1", resumed: resumed, cols: 100, rows: 30, snapshot: snapshot)))
    }
}

@MainActor
@Suite("Terminal pane model")
struct TerminalPaneModelTests {
    @Test("the stream request has the target, the size, the window and the mode")
    func request() {
        let rig = ModelRig()
        rig.model.start(cols: 120, rows: 40)
        let request = rig.provider.requests.first
        #expect(rig.provider.requests.count == 1)
        #expect(request?.kind == .term)
        #expect(request?.target == testAgent)
        #expect(request?.cols == 120 && request?.rows == 40)
        #expect(request?.mode == .readWrite)
        #expect(request?.window == 65_536)
        #expect(rig.model.phase == .connecting)
    }

    @Test("a read-only pane asks for a read-only stream")
    func readOnlyMode() {
        let rig = ModelRig(access: .readOnly)
        rig.model.start(cols: 80, rows: 24)
        #expect(rig.provider.requests.first?.mode == .readOnly)
    }

    @Test("an agent with no attach capability gets a read-only pane")
    func accessFromCapabilities() {
        #expect(TerminalAccess.access(for: [.attach, .prompt]) == .interactive)
        #expect(TerminalAccess.access(for: [.prompt, .interrupt]) == .readOnly)
        #expect(TerminalAccess.access(for: []) == .readOnly)
    }

    @Test("the first size opens the stream and a later size sends one resize")
    func viewSized() {
        let rig = ModelRig()
        rig.model.viewSized(cols: 0, rows: 10)
        #expect(rig.provider.controls.isEmpty)
        rig.model.viewSized(cols: 90, rows: 30)
        #expect(rig.provider.controls.count == 1)
        rig.model.viewSized(cols: 90, rows: 30)
        rig.model.viewSized(cols: 100, rows: 30)
        rig.model.viewSized(cols: 100, rows: 30)
        #expect(rig.control.resizes.count == 1)
        #expect(rig.control.resizes.first?.cols == 100)
    }

    @Test("a closed stream stays closed when the view changes size, and reopen uses the new size")
    func closedStaysClosed() {
        let rig = ModelRig()
        rig.open()
        rig.control.emit(.closed(.forbidden))
        rig.model.viewSized(cols: 110, rows: 35)
        #expect(rig.provider.controls.count == 1)
        #expect(rig.model.phase == .closed(.forbidden))
        rig.model.reopen()
        #expect(rig.provider.controls.count == 2)
        #expect(rig.provider.requests.last?.cols == 110)
    }

    @Test("start twice opens one stream")
    func startTwice() {
        let rig = ModelRig()
        rig.model.start(cols: 80, rows: 24)
        rig.model.start(cols: 80, rows: 24)
        #expect(rig.provider.controls.count == 1)
    }

    @Test("the phases follow the events")
    func phases() {
        let rig = ModelRig()
        rig.open()
        #expect(rig.model.phase == .loading)
        #expect(rig.model.remoteSize?.cols == 100)
        rig.control.emit(.snapshotComplete)
        #expect(rig.model.phase == .live)
        rig.control.emit(.size(cols: 120, rows: 50))
        #expect(rig.model.remoteSize?.cols == 120 && rig.model.remoteSize?.rows == 50)
        rig.control.emit(.interrupted(inputMayBeLost: true))
        #expect(rig.model.phase == .interrupted(inputMayBeLost: true))
        rig.control.emit(.opened(StreamInfo(stream: "s1", resumed: true, cols: 120, rows: 50, snapshot: .none)))
        #expect(rig.model.phase == .live)
        rig.control.emit(.reset)
        #expect(rig.model.phase == .loading)
        #expect(rig.sink.clears == 1)
    }

    @Test("a stream with no snapshot is live at once")
    func noSnapshot() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        #expect(rig.model.phase == .live)
    }

    @Test("closed ends the stream and reopen opens a new one with the last size")
    func closedAndReopen() {
        let rig = ModelRig()
        rig.open()
        rig.control.emit(.closed(.targetGone))
        #expect(rig.model.phase == .closed(.targetGone))
        rig.model.reopen()
        #expect(rig.provider.controls.count == 2)
        #expect(rig.provider.requests.last?.cols == 100)
        #expect(rig.model.phase == .connecting)
    }

    @Test("output reaches the sink in slices and the credit returns after the sink took it")
    func outputAndCredit() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        rig.control.emit(.output([1, 2, 3]))
        // Nothing is fed and nothing is returned before the slice runs.
        #expect(rig.sink.received.isEmpty)
        #expect(rig.control.consumedTotal == 0)
        _ = rig.scheduler.runAll()
        #expect(rig.sink.received == [1, 2, 3])
        #expect(rig.control.consumedTotal == 3)
    }

    @Test("a reset drops the output that waits and returns its credit")
    func resetReturnsCredit() {
        let rig = ModelRig()
        rig.open()
        rig.control.emit(.output(Array(repeating: 1, count: 40_000)))
        rig.control.emit(.reset)
        #expect(rig.control.consumedTotal == 40_000)
        rig.control.emit(.output([5]))
        _ = rig.scheduler.runAll()
        #expect(rig.sink.received == [5])
    }

    @Test("stop closes the stream, drops the waiting bytes and reports no credit to a closed stream")
    func stopCloses() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        rig.control.emit(.output([1, 2, 3, 4]))
        rig.model.stop()
        #expect(rig.control.closeCount == 1)
        #expect(rig.control.consumedTotal == 0)
        _ = rig.scheduler.runAll()
        #expect(rig.sink.received.isEmpty)
        #expect(rig.model.phase == .idle)
    }

    // MARK: input

    @Test("typed bytes go to the stream of an interactive pane")
    func inputGoes() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        rig.model.userInput([0x61, 0x0D][...])
        #expect(rig.control.inputs == [[0x61, 0x0D]])
        #expect(rig.model.notice == nil)
    }

    @Test("a read-only pane sends no byte and shows no notice")
    func readOnlyInput() {
        let rig = ModelRig(access: .readOnly)
        rig.open(snapshot: .none)
        rig.model.userInput([0x61][...])
        #expect(rig.control.inputs.isEmpty)
        #expect(rig.model.notice == nil)
    }

    @Test("bytes that the terminal makes while it parses output are dropped")
    func replyBytesDropped() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        let model = rig.model
        // The sink answers a report request the way a terminal does: with bytes, during the feed.
        rig.sink.onFeed = { _ in model.userInput(Array("\u{1b}[12;40R".utf8)[...]) }
        rig.control.emit(.output(Array("\u{1b}[6n".utf8)))
        _ = rig.scheduler.runAll()
        #expect(rig.control.inputs.isEmpty)
        // After the feed, a typed key goes out again.
        rig.sink.onFeed = nil
        rig.model.userInput([0x78][...])
        #expect(rig.control.inputs == [[0x78]])
    }

    @Test("input with no live stream gives a notice and sends nothing")
    func inputWhenNotConnected() {
        let rig = ModelRig()
        rig.model.userInput([0x61][...])
        #expect(rig.model.notice != nil)
        rig.open(snapshot: .none)
        rig.control.emit(.interrupted(inputMayBeLost: false))
        rig.model.userInput([0x61][...])
        #expect(rig.control.inputs.isEmpty)
        #expect(rig.model.notice?.contains("not sent") == true)
    }

    @Test("a paste above the limit is refused with a notice")
    func pasteTooLarge() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        let big = [UInt8](repeating: 0x41, count: TerminalPaneModel.maxInputBytes + 1)
        rig.model.userInput(big[...])
        #expect(rig.control.inputs.isEmpty)
        #expect(rig.model.notice?.contains("prompt box") == true)
        let fits = [UInt8](repeating: 0x41, count: TerminalPaneModel.maxInputBytes)
        rig.model.userInput(fits[...])
        #expect(rig.control.inputs.count == 1)
        #expect(rig.model.notice == nil)
    }

    @Test("a refused send gives a notice and the next accepted send clears it")
    func inputRefused() {
        let rig = ModelRig()
        rig.open(snapshot: .none)
        rig.control.acceptsInput = false
        rig.model.userInput([0x61][...])
        #expect(rig.model.notice != nil)
        rig.control.acceptsInput = true
        rig.model.userInput([0x62][...])
        #expect(rig.model.notice == nil)
    }

    @Test("each close code has a reason text")
    func closeTexts() {
        for code in StreamCloseCode.knownCases + [.unrecognized("x")] {
            #expect(!TerminalPaneText.closedReason(code).isEmpty)
            #expect(!TerminalPaneText.status(.closed(code)).isEmpty)
        }
        #expect(TerminalPaneText.status(.interrupted(inputMayBeLost: true)).contains("Input may be lost"))
    }
}

/// The real SwiftTerm view with the delegate of the pane. These tests check the rules for untrusted output.
@MainActor
@Suite("Terminal pane with SwiftTerm")
struct TerminalPaneSwiftTermTests {
    /// A host view that feeds a model, with the coordinator as the delegate.
    final class Rig {
        let provider = FakeTerminalProvider()
        let model: TerminalPaneModel
        let host: TerminalHostView
        let coordinator: TerminalSurface.Coordinator

        @MainActor
        init(access: TerminalAccess = .interactive) {
            model = TerminalPaneModel(target: testAgent, access: access, provider: provider)
            host = TerminalHostView(terminalFont: .monospacedSystemFont(ofSize: 12, weight: .regular))
            host.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
            coordinator = TerminalSurface.Coordinator(model: model)
            host.terminalView.terminalDelegate = coordinator
            model.bind(host)
            host.layoutSubtreeIfNeeded()
            model.start(cols: host.terminalView.getTerminal().cols, rows: host.terminalView.getTerminal().rows)
            provider.last?.emit(
                .opened(StreamInfo(stream: "s", resumed: false, cols: 80, rows: 24, snapshot: .none)))
        }
    }

    @Test("a report request in the output gets no answer on the stream")
    func reportsIgnored() {
        let rig = Rig()
        // Feed through the model: the same call that the pump makes.
        let before = rig.provider.last!.inputs.count
        rig.model.feedTerminal("\u{1b}[6n\u{1b}[c\u{1b}[>c\u{1b}[5n".utf8.map { $0 }[...])
        #expect(rig.provider.last!.inputs.count == before)
    }

    @Test("a typed key goes to the stream")
    func typedKey() {
        let rig = Rig()
        rig.host.terminalView.send(txt: "a")
        #expect(rig.provider.last!.inputs == [[0x61]])
    }

    @Test("a read-only pane drops typed keys")
    func readOnlyDropsKeys() {
        let rig = Rig(access: .readOnly)
        rig.host.terminalView.send(txt: "a")
        #expect(rig.provider.last!.inputs.isEmpty)
    }

    @Test("an output that sets the clipboard or asks for it changes nothing")
    func clipboardIgnored() {
        let rig = Rig()
        let before = NSPasteboard.general.changeCount
        // OSC 52 sets the clipboard. With "?" it asks for the clipboard.
        let set = "\u{1b}]52;c;\(Data("secret".utf8).base64EncodedString())\u{07}"
        rig.model.feedTerminal(Array((set + "\u{1b}]52;c;?\u{07}").utf8)[...])
        #expect(NSPasteboard.general.changeCount == before)
        #expect(rig.provider.last!.inputs.isEmpty)
        #expect(rig.coordinator.clipboardRead(source: rig.host.terminalView) == nil)
    }

    @Test("the screen shows the text that the output wrote")
    func screenText() {
        let rig = Rig()
        rig.model.feedTerminal(Array("hello pane\r\n".utf8)[...])
        let terminal = rig.host.terminalView.getTerminal()
        let line = terminal.getLine(row: 0)?.translateToString(trimRight: true)
        #expect(line == "hello pane")
    }

    @Test("a screen reset clears the text")
    func screenReset() {
        let rig = Rig()
        rig.model.feedTerminal(Array("old text\r\n".utf8)[...])
        rig.host.clearScreen()
        let terminal = rig.host.terminalView.getTerminal()
        #expect(terminal.getLine(row: 0)?.translateToString(trimRight: true) == "")
    }
}
