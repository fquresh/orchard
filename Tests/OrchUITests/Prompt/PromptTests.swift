// The prompt input: availability, history, caret rules, send, interrupt with a confirm, and the failure texts.
import OrchCore
import Testing

@testable import OrchUI

@Suite("Prompt availability")
struct PromptAvailabilityTests {
    @Test("an agent with the prompt capability and a live link is ready")
    func ready() {
        #expect(PromptAvailability.evaluate(capabilities: [.prompt], state: .idle, linkLive: true) == .ready)
    }

    @Test("an agent with no prompt capability is off, with a reason")
    func noCapability() {
        let result = PromptAvailability.evaluate(capabilities: [.approve, .attach], state: .working, linkLive: true)
        #expect(!result.isReady)
        #expect(result.reason?.contains("cannot take a prompt") == true)
    }

    @Test("a link that is not live turns the input off with a reason")
    func linkDown() {
        let result = PromptAvailability.evaluate(capabilities: [.prompt], state: .idle, linkLive: false)
        #expect(result.reason?.contains("not live") == true)
    }

    @Test("an ended session takes no prompt")
    func ended() {
        let result = PromptAvailability.evaluate(capabilities: [.prompt], state: .ended, linkLive: true)
        #expect(result.reason?.contains("ended") == true)
    }

    @Test("the reason of the first failed rule wins")
    func order() {
        let result = PromptAvailability.evaluate(capabilities: [], state: .ended, linkLive: false)
        #expect(result.reason?.contains("ended") == true)
    }

    @Test("an interrupt needs the capability, a live link and a session that has not ended")
    func interrupt() {
        #expect(PromptAvailability.canInterrupt(capabilities: [.interrupt], state: .working, linkLive: true))
        #expect(!PromptAvailability.canInterrupt(capabilities: [.prompt], state: .working, linkLive: true))
        #expect(!PromptAvailability.canInterrupt(capabilities: [.interrupt], state: .working, linkLive: false))
        #expect(!PromptAvailability.canInterrupt(capabilities: [.interrupt], state: .ended, linkLive: true))
    }
}

@Suite("Prompt history")
struct PromptHistoryTests {
    @Test("older walks back, newer walks forward, and the draft comes back at the end")
    func walk() {
        var history = PromptHistory(entries: ["one", "two", "three"])
        #expect(history.older(current: "draft") == "three")
        #expect(history.older(current: "three") == "two")
        #expect(history.older(current: "two") == "one")
        #expect(history.older(current: "one") == nil)
        #expect(history.newer() == "two")
        #expect(history.newer() == "three")
        #expect(history.newer() == "draft")
        #expect(history.newer() == nil)
        #expect(history.position == nil)
    }

    @Test("an empty history gives nothing")
    func empty() {
        var history = PromptHistory()
        #expect(history.older(current: "x") == nil)
        #expect(history.newer() == nil)
    }

    @Test("record skips empty text and a repeat, and keeps text as typed")
    func record() {
        var history = PromptHistory()
        history.record("  ")
        history.record("")
        history.record("run the tests\nthen the linter")
        history.record("run the tests\nthen the linter")
        history.record("again")
        #expect(history.entries == ["run the tests\nthen the linter", "again"])
    }

    @Test("it keeps the newest entries only")
    func capacity() {
        var history = PromptHistory()
        for index in 0..<(PromptHistory.capacity + 25) { history.record("prompt \(index)") }
        #expect(history.entries.count == PromptHistory.capacity)
        #expect(history.entries.first == "prompt 25")
        #expect(history.entries.last == "prompt \(PromptHistory.capacity + 24)")
    }

    @Test("record leaves the walk and forgets the draft")
    func recordResets() {
        var history = PromptHistory(entries: ["a", "b"])
        _ = history.older(current: "draft")
        history.record("c")
        #expect(history.position == nil)
        #expect(history.older(current: "") == "c")
    }

    @Test("detach leaves the walk")
    func detach() {
        var history = PromptHistory(entries: ["a", "b"])
        _ = history.older(current: "draft")
        history.detach()
        #expect(history.newer() == nil)
        #expect(history.older(current: "new draft") == "b")
    }
}

@Suite("Prompt caret rule")
struct PromptCaretRuleTests {
    @Test("up recalls at the start of the text or in an empty field")
    func up() {
        #expect(PromptCaretRule.shouldRecallOlder(caret: 0, selectionLength: 0, textLength: 10))
        #expect(PromptCaretRule.shouldRecallOlder(caret: 0, selectionLength: 0, textLength: 0))
        #expect(!PromptCaretRule.shouldRecallOlder(caret: 4, selectionLength: 0, textLength: 10))
        #expect(!PromptCaretRule.shouldRecallOlder(caret: 0, selectionLength: 3, textLength: 10))
    }

    @Test("down recalls at the end of the text or in an empty field")
    func down() {
        #expect(PromptCaretRule.shouldRecallNewer(caret: 10, selectionLength: 0, textLength: 10))
        #expect(PromptCaretRule.shouldRecallNewer(caret: 0, selectionLength: 0, textLength: 0))
        #expect(!PromptCaretRule.shouldRecallNewer(caret: 4, selectionLength: 0, textLength: 10))
        #expect(!PromptCaretRule.shouldRecallNewer(caret: 10, selectionLength: 2, textLength: 10))
    }
}

@MainActor
@Suite("Prompt input model")
struct PromptInputModelTests {
    let ready = PromptAvailability.ready

    @Test("send makes one agent.prompt command with the text and the target, and clears the field")
    func sendOk() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "Run the tests\nthen report"
        await model.send(availability: ready)
        #expect(sender.commands.count == 1)
        #expect(sender.commands.first?.action == "agent.prompt")
        #expect(sender.commands.first?.target == testAgent)
        #expect(sender.commands.first?.args == ["text": .string("Run the tests\nthen report")])
        #expect(model.text.isEmpty)
        #expect(model.phase == .idle)
        #expect(model.history.entries == ["Run the tests\nthen report"])
    }

    @Test("an empty or blank field sends nothing")
    func sendEmpty() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        await model.send(availability: ready)
        model.text = " \n\t "
        await model.send(availability: ready)
        #expect(sender.commands.isEmpty)
        #expect(!model.canSend(ready))
    }

    @Test("a disabled input sends nothing")
    func sendDisabled() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "hello"
        await model.send(availability: .disabled(reason: "no"))
        #expect(sender.commands.isEmpty)
        #expect(model.text == "hello")
    }

    @Test("the text stays when the command fails, and the phase says why")
    func sendFails() async {
        let sender = FakePromptSender()
        sender.status = .rejected
        sender.code = "not_live"
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "hello"
        await model.send(availability: ready)
        #expect(model.text == "hello")
        #expect(model.history.entries.isEmpty)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("not sent") && message.contains("link is not live"))
    }

    @Test("an indeterminate outcome warns that the prompt may have arrived")
    func sendIndeterminate() async {
        let sender = FakePromptSender()
        sender.status = .indeterminate
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "hello"
        await model.send(availability: ready)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("may have arrived"))
        #expect(model.text == "hello")
    }

    @Test("a failed send clears its message when the user edits the text")
    func editClearsFailure() async {
        let sender = FakePromptSender()
        sender.status = .failed
        sender.code = "send_failed"
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "hello"
        await model.send(availability: ready)
        #expect(model.phase != .idle)
        model.text = "hello again"
        #expect(model.phase == .idle)
    }

    @Test("a second send while the first waits sends nothing")
    func doubleSend() async {
        let sender = FakePromptSender()
        sender.holds = true
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "hello"
        let first = Task { await model.send(availability: ready) }
        while !sender.isWaiting { await Task.yield() }
        #expect(model.phase == .sending)
        await model.send(availability: ready)
        #expect(sender.commands.count == 1)
        sender.release()
        await first.value
        #expect(model.phase == .idle)
        #expect(model.text.isEmpty)
    }

    @Test("text that the user types while the command runs stays in the field")
    func typingDuringSend() async {
        let sender = FakePromptSender()
        sender.holds = true
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = "first"
        let task = Task { await model.send(availability: ready) }
        while !sender.isWaiting { await Task.yield() }
        model.text = "first and more"
        sender.release()
        await task.value
        #expect(model.text == "first and more")
        #expect(model.history.entries == ["first"])
    }

    // MARK: interrupt

    @Test("Esc opens the confirm, a second Esc closes it, and nothing goes out")
    func escapeToggles() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        #expect(model.escapePressed(canInterrupt: true))
        #expect(model.interruptConfirm)
        #expect(model.escapePressed(canInterrupt: true))
        #expect(!model.interruptConfirm)
        #expect(sender.commands.isEmpty)
    }

    @Test("Esc does nothing for an agent that cannot be interrupted")
    func escapeNoCapability() {
        let model = PromptInputModel(target: testAgent, sender: FakePromptSender())
        #expect(!model.escapePressed(canInterrupt: false))
        #expect(!model.interruptConfirm)
    }

    @Test("a confirmed interrupt sends agent.interrupt with the target and no args")
    func interruptSends() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.escapePressed(canInterrupt: true)
        await model.confirmInterrupt(canInterrupt: true)
        #expect(sender.commands.count == 1)
        #expect(sender.commands.first?.action == "agent.interrupt")
        #expect(sender.commands.first?.target == testAgent)
        #expect(sender.commands.first?.args.isEmpty == true)
        #expect(!model.interruptConfirm)
        #expect(model.phase == .idle)
    }

    @Test("an interrupt with no open confirm sends nothing")
    func interruptNeedsConfirm() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        await model.confirmInterrupt(canInterrupt: true)
        #expect(sender.commands.isEmpty)
    }

    @Test("an interrupt with no capability sends nothing even with an open confirm")
    func interruptNeedsCapability() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.escapePressed(canInterrupt: true)
        await model.confirmInterrupt(canInterrupt: false)
        #expect(sender.commands.isEmpty)
    }

    @Test("cancel closes the confirm, and typing closes it too")
    func cancelAndTyping() {
        let model = PromptInputModel(target: testAgent, sender: FakePromptSender())
        model.escapePressed(canInterrupt: true)
        model.cancelInterrupt()
        #expect(!model.interruptConfirm)
        model.escapePressed(canInterrupt: true)
        model.text = "x"
        #expect(!model.interruptConfirm)
    }

    @Test("a failed interrupt says so")
    func interruptFails() async {
        let sender = FakePromptSender()
        sender.status = .failed
        sender.code = "no_capability"
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.escapePressed(canInterrupt: true)
        await model.confirmInterrupt(canInterrupt: true)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected failed")
            return
        }
        #expect(message.hasPrefix("The interrupt failed"))
        #expect(message.contains("cannot do this"))
    }

    // MARK: history

    @Test("up and down walk the history at the right caret, and the draft returns")
    func historyKeys() async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender, history: PromptHistory(entries: ["one", "two"]))
        model.text = "draft"
        // The caret is in the middle: the field handles up.
        #expect(!model.historyUp(caret: 3))
        #expect(model.text == "draft")
        // The caret is at the start: up recalls.
        #expect(model.historyUp(caret: 0))
        #expect(model.text == "two")
        #expect(model.historyUp(caret: 0))
        #expect(model.text == "one")
        // The oldest entry: up has nothing more.
        #expect(!model.historyUp(caret: 0))
        #expect(!model.historyDown(caret: 1))
        #expect(model.historyDown(caret: 3))
        #expect(model.text == "two")
        #expect(model.historyDown(caret: 3))
        #expect(model.text == "draft")
        #expect(!model.historyDown(caret: 5))
    }

    @Test("an edit of a recalled prompt leaves the walk")
    func editLeavesWalk() {
        let model = PromptInputModel(target: testAgent, sender: FakePromptSender(), history: PromptHistory(entries: ["one", "two"]))
        #expect(model.historyUp(caret: 0))
        #expect(model.history.position == 1)
        model.text = "two edited"
        #expect(model.history.position == nil)
    }

    @Test("the failure texts name the reason and never print an empty one")
    func failureTexts() {
        let cases: [(String?, String)] = [
            ("not_live", "link is not live"), ("unknown_agent", "agent is gone"), ("send_failed", "send failed"),
            (nil, "no reason given"),
        ]
        for (code, expected) in cases {
            let text = PromptInputModel.failureText(CommandOutcome(id: "c", status: .failed, code: code))
            #expect(text.contains(expected), "\(text)")
        }
    }
}
