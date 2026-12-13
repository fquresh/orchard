// The one small surface that the menu bar, the notifications and the Dock badge read.
// They depend on this file only. A fake in the tests, or an adapter of the fleet store in the app, gives the data.
import Foundation
import Observation

/// One open attention item of one agent, as the menu bar, the notifications and the Dock badge need it.
public nonisolated struct AttentionEntry: Sendable, Equatable, Identifiable {
    /// Why the item is open. The cases mirror the attention reasons of the wire model.
    public enum Reason: String, Sendable, Equatable, CaseIterable {
        /// A permission request. Approve and Deny answer it.
        case permission
        /// A question of the agent.
        case question
        /// A plan approval.
        case plan
        /// A password prompt of a child process.
        case password
        /// A stdin prompt of a child process.
        case stdin
        /// A failure.
        case failure
        /// A suspect result of a heuristic.
        case suspect

        /// `true` when Approve and Deny answer the item.
        public var isDecision: Bool { self == .permission }
        /// `true` when the item counts in "Needs you". A failure and a suspect result count apart.
        public var needsYou: Bool { self != .failure && self != .suspect }
    }

    /// The identity of the item. It is unique for one request, so a new request of the same agent has a new `id`.
    public let id: String
    /// The identity of the agent. The notifications group by it, and the rate limit counts by it.
    public let agentID: String
    /// The title of the agent, already in plain text.
    public let agentName: String
    /// The full name of the harness, for example "Claude Code". An empty text means a plain process.
    public let harness: String
    /// Why the item is open.
    public let reason: Reason
    public let canDecide: Bool
    /// The request in plain text, for example `Bash: swift test`, the question, or the error.
    public let detail: String
    /// The time at which the item opened.
    public let since: Date

    /// Creates an item.
    public init(
        id: String, agentID: String, agentName: String, harness: String, reason: Reason, detail: String, since: Date,
        canDecide: Bool = true
    ) {
        self.id = id
        self.agentID = agentID
        self.agentName = agentName
        self.harness = harness
        self.reason = reason
        self.canDecide = canDecide && reason.isDecision
        self.detail = detail
        self.since = since
    }
}

/// The counts that the status item and the Dock badge show.
public nonisolated struct AttentionTally: Sendable, Equatable {
    /// The items in the state "Needs you": requests, questions, plans and prompts.
    public var needsYou: Int
    /// The items in the state "Failed".
    public var failed: Int
    /// The items in the state "Suspect".
    public var suspect: Int

    /// Creates counts. Each count is at least 0.
    public init(needsYou: Int = 0, failed: Int = 0, suspect: Int = 0) {
        self.needsYou = max(0, needsYou)
        self.failed = max(0, failed)
        self.suspect = max(0, suspect)
    }

    /// The counts of a list of items.
    public init(counting items: [AttentionEntry]) {
        var tally = AttentionTally()
        for item in items {
            switch item.reason {
            case .failure: tally.failed += 1
            case .suspect: tally.suspect += 1
            default: tally.needsYou += 1
            }
        }
        self = tally
    }

    /// The count of all items.
    public var total: Int { needsYou + failed + suspect }
}

/// What the user can do with one item.
public nonisolated enum AttentionCommand: String, Sendable, Equatable, CaseIterable {
    /// Allow the request. Only for a decision item.
    case approve
    /// Refuse the request. Only for a decision item.
    case deny
    /// Show the agent in the fleet window.
    case open
}

/// The result of a command.
public nonisolated enum AttentionOutcome: Sendable, Equatable {
    /// The daemon or the app accepted the command.
    case done
    /// The command did not run. The text says why, in plain words.
    case failed(String)
}

/// The data and the actions of the attention surfaces.
///
/// A source is an observable object on the main actor. A change of `items` or `tally` that a surface reads
/// through `withObservationTracking` makes the surface refresh. The surfaces never read another model.
@MainActor
public protocol AttentionSource: AnyObject, Observable {
    /// The open items, in any order. The surfaces sort them.
    var items: [AttentionEntry] { get }
    /// The counts. The status item and the Dock badge read them.
    var tally: AttentionTally { get }
    /// Runs a command on one item. A command for an item that is gone gives `.failed`.
    func perform(_ command: AttentionCommand, on itemID: String) async -> AttentionOutcome
}

nonisolated extension AttentionEntry {
    /// The list order of the popover: "Needs you" first, then failures, then suspects. The oldest item comes first
    /// in each group, because it waited longest. The `id` breaks a tie, so two rows never swap.
    public static func queueOrder(_ lhs: AttentionEntry, _ rhs: AttentionEntry) -> Bool {
        let a = lhs.reason.queueRank, b = rhs.reason.queueRank
        if a != b { return a < b }
        if lhs.since != rhs.since { return lhs.since < rhs.since }
        return lhs.id < rhs.id
    }
}

nonisolated extension AttentionEntry.Reason {
    /// 0 for "Needs you", 1 for a failure, 2 for a suspect result. It matches the rank of the states.
    var queueRank: Int {
        switch self {
        case .failure: return 1
        case .suspect: return 2
        default: return 0
        }
    }
}
