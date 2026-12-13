// The fake source and the item builder of the menu bar and notification tests.
import Foundation
import Observation

@testable import OrchUI

/// A source with plain data. It records each command. `outcome` decides the result.
@MainActor
@Observable
final class FakeAttentionSource: AttentionSource {
    var items: [AttentionEntry]
    var tally: AttentionTally { AttentionTally(counting: items) }

    @ObservationIgnored var commands: [(command: AttentionCommand, id: String)] = []
    @ObservationIgnored var outcome: AttentionOutcome = .done
    /// With `true` a successful approve or deny removes the item, as the daemon does.
    @ObservationIgnored var removesOnDecision = true

    init(items: [AttentionEntry] = []) {
        self.items = items
    }

    func perform(_ command: AttentionCommand, on itemID: String) async -> AttentionOutcome {
        commands.append((command, itemID))
        if outcome == .done, removesOnDecision, command != .open {
            items.removeAll { $0.id == itemID }
        }
        return outcome
    }
}

/// A fixed time for the ages of the tests. Not a real date of a real event.
let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)

/// Builds an item that opened `age` seconds before `referenceDate`.
func entry(
    _ id: String, agent: String? = nil, name: String = "auth-fixes", harness: String = "Claude Code",
    reason: AttentionEntry.Reason = .permission, detail: String = "Bash: swift test", age: TimeInterval = 240
) -> AttentionEntry {
    AttentionEntry(
        id: id, agentID: agent ?? "agent-\(id)", agentName: name, harness: harness, reason: reason, detail: detail,
        since: referenceDate.addingTimeInterval(-age))
}

/// Lets the main actor run the tasks that the observation loops and the commands queued.
@MainActor
func settle() async {
    for _ in 0..<8 { await Task.yield() }
}
