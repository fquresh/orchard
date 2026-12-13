// The popover model: order, selection, keys, commands and the follow of the source.
import Foundation
import Testing

@testable import OrchUI

@MainActor
@Suite("Attention queue model")
struct AttentionQueueModelTests {
    @Test("the tally counts Needs you, failed and suspect apart")
    func tallyCounts() {
        let items = [
            entry("1"), entry("2", reason: .question), entry("3", reason: .failure), entry("4", reason: .suspect),
            entry("5", reason: .password),
        ]
        #expect(AttentionTally(counting: items) == AttentionTally(needsYou: 3, failed: 1, suspect: 1))
        #expect(AttentionTally(needsYou: -2).needsYou == 0)
    }

    @Test("the queue puts Needs you first, then failed, then suspect, and the oldest first in each group")
    func queueOrder() {
        let items = [
            entry("f-new", reason: .failure, age: 10), entry("n-new", age: 30), entry("s", reason: .suspect, age: 900),
            entry("n-old", age: 600), entry("f-old", reason: .failure, age: 500),
        ]
        #expect(items.sorted(by: AttentionEntry.queueOrder).map(\.id) == ["n-old", "n-new", "f-old", "f-new", "s"])
    }

    @Test("a tie in kind and age breaks by id, so the order is stable")
    func tieBreak() {
        let items = [entry("b"), entry("a"), entry("c")]
        #expect(items.sorted(by: AttentionEntry.queueOrder).map(\.id) == ["a", "b", "c"])
        #expect(items.reversed().sorted(by: AttentionEntry.queueOrder).map(\.id) == ["a", "b", "c"])
    }

    @Test("start reads the source, selects the first row, and follows later changes")
    func follows() async {
        let source = FakeAttentionSource(items: [entry("1", age: 100), entry("2", age: 50)])
        let model = AttentionQueueModel(source: source)
        model.start()
        #expect(model.rows.map(\.id) == ["1", "2"])
        #expect(model.selectedID == "1")
        #expect(model.tally.needsYou == 2)

        source.items.append(entry("3", reason: .failure))
        await settle()
        #expect(model.rows.map(\.id) == ["1", "2", "3"])
        #expect(model.tally == AttentionTally(needsYou: 2, failed: 1))

        model.stop()
        source.items.removeAll()
        await settle()
        #expect(model.rows.count == 3, "a stopped model does not read again")
    }

    @Test("the selection stays on its item when another item arrives before it")
    func selectionStays() async {
        let source = FakeAttentionSource(items: [entry("b", age: 100)])
        let model = AttentionQueueModel(source: source)
        model.start()
        model.select("b")
        source.items.append(entry("a", age: 500))
        await settle()
        #expect(model.rows.map(\.id) == ["a", "b"])
        #expect(model.selectedID == "b")
    }

    @Test("when the selected item is gone, the selection moves to the row at the same place")
    func selectionMoves() async {
        let source = FakeAttentionSource(items: [entry("1", age: 300), entry("2", age: 200), entry("3", age: 100)])
        let model = AttentionQueueModel(source: source)
        model.start()
        model.select("2")
        source.items.removeAll { $0.id == "2" }
        await settle()
        #expect(model.selectedID == "3")
        source.items.removeAll { $0.id == "3" }
        await settle()
        #expect(model.selectedID == "1", "the last row, when the place is gone")
        source.items.removeAll()
        await settle()
        #expect(model.selectedID == nil)
    }

    @Test("the arrows move the selection and stop at both ends")
    func arrows() {
        let source = FakeAttentionSource(items: [entry("1", age: 300), entry("2", age: 200), entry("3", age: 100)])
        let model = AttentionQueueModel(source: source)
        model.start()
        #expect(model.handle(.up))
        #expect(model.selectedID == "1")
        model.handle(.down)
        model.handle(.down)
        model.handle(.down)
        #expect(model.selectedID == "3")
    }

    @Test("arrows on an empty list do nothing")
    func arrowsEmpty() {
        let model = AttentionQueueModel(source: FakeAttentionSource())
        model.start()
        model.handle(.down)
        #expect(model.selectedID == nil)
        #expect(!model.handle(.open))
    }

    @Test("Escape closes the popover")
    func escapeCloses() {
        let model = AttentionQueueModel(source: FakeAttentionSource())
        var closed = 0
        model.closePopover = { closed += 1 }
        #expect(model.handle(.close))
        #expect(closed == 1)
    }

    @Test("Return opens the selected item and closes the popover when it worked")
    func returnOpens() async {
        let source = FakeAttentionSource(items: [entry("1"), entry("2", age: 10)])
        let model = AttentionQueueModel(source: source)
        var closed = 0
        model.closePopover = { closed += 1 }
        model.start()
        model.handle(.down)
        model.handle(.open)
        await settle()
        #expect(source.commands.map(\.id) == ["2"])
        #expect(source.commands.map(\.command) == [.open])
        #expect(closed == 1)
    }

    @Test("a failed Open keeps the popover and shows the reason on the row")
    func failedOpen() async {
        let source = FakeAttentionSource(items: [entry("1")])
        source.outcome = .failed("The agent is gone.")
        let model = AttentionQueueModel(source: source)
        var closed = 0
        model.closePopover = { closed += 1 }
        model.start()
        model.handle(.open)
        await settle()
        #expect(closed == 0)
        #expect(model.failures["1"] == "The agent is gone.")
        #expect(model.busy.isEmpty)
        // The next command clears the text.
        source.outcome = .done
        model.handle(.open)
        #expect(model.failures["1"] == nil)
    }

    @Test("A and D act on a permission item and the item leaves the list")
    func approveDeny() async {
        let source = FakeAttentionSource(items: [entry("1", age: 20), entry("2", age: 10)])
        let model = AttentionQueueModel(source: source)
        model.start()
        model.handle(.approve)
        await settle()
        #expect(source.commands.map(\.command) == [.approve])
        #expect(model.rows.map(\.id) == ["2"])
        #expect(model.selectedID == "2")
        model.handle(.deny)
        await settle()
        #expect(source.commands.map(\.command) == [.approve, .deny])
        #expect(model.rows.isEmpty)
    }

    @Test("A and D do nothing for an item that is no decision")
    func approveNeedsDecision() async {
        let source = FakeAttentionSource(items: [entry("q", reason: .question), entry("f", reason: .failure, age: 1)])
        let model = AttentionQueueModel(source: source)
        model.start()
        #expect(!model.handle(.approve))
        model.handle(.down)
        #expect(!model.handle(.deny))
        model.run(.approve, on: entry("q", reason: .question))
        await settle()
        #expect(source.commands.isEmpty)
    }

    @Test("a command in flight blocks a second command on the same item")
    func busyBlocksSecond() async {
        let source = FakeAttentionSource(items: [entry("1")])
        let model = AttentionQueueModel(source: source)
        model.start()
        model.handle(.approve)
        #expect(model.busy == ["1"])
        model.handle(.deny)
        await settle()
        #expect(source.commands.map(\.command) == [.approve])
        #expect(model.busy.isEmpty)
    }

    @Test("a failed text of an untrusted source is one clean line")
    func failureTextIsClean() async {
        let source = FakeAttentionSource(items: [entry("1")])
        source.outcome = .failed("line one\n\u{202E}line two")
        let model = AttentionQueueModel(source: source)
        model.start()
        model.handle(.open)
        await settle()
        #expect(model.failures["1"] == "line one line two")
    }
}
