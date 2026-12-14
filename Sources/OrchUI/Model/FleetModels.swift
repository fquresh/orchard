// The observable models of the fleet: one for each agent, one for each daemon link, and the clock.
// A view reads one model. A change of one agent then invalidates only the views that read this agent.
import Foundation
import Observation
import OrchCore

/// The wall clock of the UI. Each view that shows an age reads it through `ageNowMs(since:)`.
///
/// An age under 2 minutes reads `nowMs`, so its view updates each second.
/// An older age reads `coarseMs`, so its view updates each 10 s. Its text ("14m") then lags at most 10 s.
///
/// The owner sets the time. The store never reads the system clock, so a test and a snapshot give a fixed time.
@Observable
public final class FleetClock {
    /// The current time in ms since the Unix epoch.
    public private(set) var nowMs: Int64
    /// The time zone of each clock text, for example "as of 16:32".
    public var timeZone: TimeZone

    /// Creates a clock at a fixed time.
    public init(nowMs: Int64, timeZone: TimeZone = .current) {
        self.nowMs = nowMs
        self.coarseMs = FleetClock.coarse(nowMs)
        self.timeZone = timeZone
    }

    /// `nowMs` rounded down to a multiple of `coarseStepMs`. It changes once each `coarseStepMs`.
    public private(set) var coarseMs: Int64

    /// The step of `coarseMs`. Reason: an age in minutes that lags 10 s still reads right at a glance,
    /// and the idle fleet then draws its ages 6 times each minute, not 60.
    public static let coarseStepMs: Int64 = 10_000
    /// The ages under this value read `nowMs`. Reason: an age under 2 minutes shows seconds or changes soon.
    public static let fineAgeMs: Int64 = 120_000

    /// Sets the time. A value that equals the current one changes nothing and invalidates no view.
    public func set(nowMs: Int64) {
        if nowMs != self.nowMs { self.nowMs = nowMs }
        let coarse = FleetClock.coarse(nowMs)
        if coarse != coarseMs { coarseMs = coarse }
    }

    /// The time to measure an age from `sinceMs`. It reads `nowMs` only for a young age, so a view of an old age
    /// observes `coarseMs` only. With no start, it reads `coarseMs`.
    public func ageNowMs(since sinceMs: Int64?) -> Int64 {
        let coarse = coarseMs
        guard let sinceMs, coarse - sinceMs < FleetClock.fineAgeMs else { return coarse }
        return nowMs
    }

    private static func coarse(_ ms: Int64) -> Int64 {
        ms - ((ms % coarseStepMs) + coarseStepMs) % coarseStepMs
    }
}

/// One daemon link, as the UI shows it: the device, the link state and the health of the state detection.
@Observable
public final class DaemonModel: Identifiable {
    /// The local name of the link.
    public nonisolated let id: DaemonID
    /// The address of the daemon as text, for example `~/.orchard/orchard.sock`.
    public let endpoint: String
    /// The name of the device before its `machine` entity arrives, for example "This Mac".
    public let fallbackName: String
    /// The TCP port of a remote link, or `nil` for the unix socket of this Mac.
    public let port: Int?
    /// Why the last link ended, from the newest link status. The device list explains the link state with it.
    public internal(set) var lastEnd: LinkEndReason?
    /// The link state. Only `live` means that the data is current.
    public internal(set) var link: FleetLinkState = .connecting {
        didSet {
            if link.isLive && !oldValue.isLive { connectionID = UUID() }
        }
    }
    /// Reject decisions from before a disconnect, including a previous run of the app.
    private(set) var connectionID = UUID()
    /// The install UUID of the daemon, from the last `welcome`.
    public internal(set) var machineID: String?
    /// The `machine` entity of the daemon.
    public private(set) var machine: MachineRecord?
    /// The display name of the device: the short host name, or the fallback name. Clean once, when the machine changes.
    public private(set) var name: String
    /// The version of the daemon, from the last `welcome`.
    public internal(set) var daemonVersion: String?
    /// The wall clock time at which the data was current for the last time, in ms. `nil` while the link is live.
    public internal(set) var dataAsOfMs: Int64?
    /// The link that already shows this machine. A duplicate link adds no agent to the fleet.
    public internal(set) var duplicateOf: DaemonID?
    /// The count of entities of this daemon that did not decode. The app does not show them.
    public internal(set) var undecodableCount = 0
    /// `true` when the link reached `live` one time or more.
    @ObservationIgnored var wasLive = false

    init(id: DaemonID, endpoint: String, fallbackName: String, port: Int?) {
        self.id = id
        self.endpoint = endpoint
        self.fallbackName = fallbackName
        self.port = port
        self.name = fallbackName
    }

    /// Sets the machine record and the name that comes from it.
    func set(machine record: MachineRecord?) {
        guard record != machine else { return }
        machine = record
        let host = Format.displayIfAny(record?.host).map(Format.shortHost) ?? ""
        let next = host.isEmpty ? fallbackName : host
        if next != name { name = next }
    }

    /// `true` for a link over TCP to another device.
    public var isRemote: Bool { port != nil }

    /// One sentence on the link state and its cause.
    public var linkDetail: String { link.detail(end: lastEnd, port: port) }

    /// `true` when the Claude Code hooks are absent or partial on the device.
    /// Each state of the device then has at most medium confidence.
    public var hasLimitedDetection: Bool {
        guard let hooks = machine?.hooks else { return false }
        return hooks == .missing || hooks == .partial
    }
}

/// One open attention item of an agent.
public nonisolated struct AttentionItem: Sendable, Equatable, Identifiable {
    /// The `id` of the attention entity, for example `att:7`.
    public var id: String
    /// The record of the entity.
    public var record: AttentionRecord
}

/// What changed in the summary of an agent.
nonisolated enum SummaryChange: Int, Comparable {
    /// Nothing.
    case none
    /// Only a text that the text filter reads: the layout changes only while a text filter is set.
    case text
    /// A field of the sort, the sections, the counts or the groups.
    case layout

    static func < (lhs: SummaryChange, rhs: SummaryChange) -> Bool { lhs.rawValue < rhs.rawValue }
}

public nonisolated struct AgentCollisionInfo: Sendable, Equatable {
    public var severity: CollisionSeverity
    public var peerTitles: [String]
    public var overlappingFiles: [String]
    public var branch: String?

    public var shortLabel: String {
        switch severity {
        case .overlappingFiles: "File conflict"
        case .sharedWorkspace: "Shared worktree"
        case .sameBranch: "Same branch"
        }
    }

    public var detailText: String {
        let peers = peerTitles.joined(separator: ", ")
        switch severity {
        case .overlappingFiles:
            return "Potential file conflict with \(peers) in \(overlappingFiles.joined(separator: ", "))"
        case .sharedWorkspace:
            return "Sharing a workspace with \(peers)"
        case .sameBranch:
            return "On the same branch as \(peers) in separate worktrees"
        }
    }
}

/// One agent, as the UI shows it. One object for each agent of the fleet.
///
/// Guarantees:
/// - Each display text is clean before it reaches the model (`AgentDigest`). No getter cleans text.
/// - `card` changes only when a value that a card shows changes. So a card view runs its body only then.
/// - `summary` holds the fields of the layout. The store reads it; no view observes it.
@Observable
public final class AgentModel: Identifiable {
    /// The key of the agent in the fleet.
    public nonisolated let key: AgentKey
    /// The link of the daemon that owns the agent.
    public let daemon: DaemonModel
    /// The record of the `agent` entity. A card does not read it: it reads `card`.
    public private(set) var record: AgentRecord
    /// The clean display texts of the record.
    public private(set) var digest: AgentDigest
    /// The `rev` of the entity.
    public internal(set) var rev: UInt64
    /// The record of the worktree of the agent, when the daemon sent one.
    public private(set) var worktree: WorktreeRecord?
    /// The clean place of the worktree, or `nil`.
    public private(set) var place: WorktreeDigest?
    /// The open attention items of the agent, in the order of their `id` values.
    public internal(set) var attention: [AttentionItem] = [] {
        didSet {
            if attention != oldValue { attentionID = attention.isEmpty ? nil : UUID() }
        }
    }
    private var attentionID: UUID?

    /// Opaque identity for this displayed request on this agent and connection. The daemon
    /// can reuse its attention item ID while a different request waits behind the same button.
    var decisionID: String? {
        guard daemon.link.isLive, attention.count == 1, let item = attention.first, let attentionID,
            let request = item.record.request, request["truncated"]?.boolValue != true,
            let id = request["request_id"]?.stringValue, !id.isEmpty, id.utf8.count <= 64,
            id.utf8.allSatisfy({ (33...126).contains($0) })
        else { return nil }
        return "\(daemon.connectionID.uuidString)/\(attentionID.uuidString)"
    }
    public internal(set) var collision: AgentCollisionInfo?
    /// What a card and a table row show. It changes only when one of its values changes.
    public private(set) var card: AgentCardContent
    /// `true` while the agent has the selection. The store sets it on the old and the new selection only.
    /// Reason: a card reads its own flag, so a selection move invalidates 2 cards, not the grid.
    public internal(set) var isSelected = false
    /// The fields that the layout reads.
    @ObservationIgnored public private(set) var summary: AgentSummary

    public nonisolated var id: AgentKey { key }

    init(key: AgentKey, daemon: DaemonModel, record: AgentRecord, digest: AgentDigest, rev: UInt64) {
        self.key = key
        self.daemon = daemon
        self.record = record
        self.digest = digest
        self.rev = rev
        card = AgentCardContent(
            key: key, record: record, digest: digest, place: nil, attention: [], device: daemon.name,
            isStale: !daemon.link.isLive, asOfMs: daemon.dataAsOfMs)
        summary = AgentModel.summary(key: key, record: record, digest: digest, place: nil, daemon: daemon)
    }

    /// Sets the record and its digest. A value that equals the current one changes nothing.
    /// - Returns: `true` when the record changed.
    @discardableResult
    func set(record: AgentRecord, digest: AgentDigest) -> Bool {
        guard record != self.record else { return false }
        self.record = record
        if digest != self.digest { self.digest = digest }
        return true
    }

    /// Sets the worktree and its place. A value that equals the current one changes nothing.
    func set(worktree: WorktreeRecord?, place: WorktreeDigest?) {
        if worktree != self.worktree { self.worktree = worktree }
        if place != self.place { self.place = place }
    }

    /// Builds `card` and `summary` again from the record, the worktree, the attention items and the device.
    /// The work is assembly only: each text is clean already.
    /// - Returns: what changed in `summary`, so the store knows when to build the layout again.
    @discardableResult
    func refresh() -> SummaryChange {
        let next = AgentCardContent(
            key: key, record: record, digest: digest, place: place, attention: attention, device: daemon.name,
            isStale: !daemon.link.isLive, asOfMs: daemon.dataAsOfMs, collision: collision)
        if next != card { card = next }
        let summary = AgentModel.summary(key: key, record: record, digest: digest, place: place, daemon: daemon)
        guard summary != self.summary else { return .none }
        let change: SummaryChange = summary.hasSameLayout(as: self.summary) ? .text : .layout
        self.summary = summary
        return change
    }

    private static func summary(
        key: AgentKey, record: AgentRecord, digest: AgentDigest, place: WorktreeDigest?, daemon: DaemonModel
    ) -> AgentSummary {
        AgentSummary(
            key: key, title: digest.title, state: record.state, substate: record.substate, confidence: record.confidence,
            sinceMs: record.sinceMs, harness: digest.harness.id, model: digest.model, activity: digest.activity,
            device: daemon.name, deviceID: daemon.id, isStale: !daemon.link.isLive, repo: place?.repo,
            branch: place?.repo == nil ? nil : place?.branch, contextTokens: record.tokens?.context ?? 0,
            step: digest.step, folder: digest.folder)
    }

    /// `true` when the link of the device is not live. The card then shows its data as old.
    public var isStale: Bool { card.isStale }

    /// The title of the session (rule T2).
    public var title: String { card.title }

    /// The name of the repo, or `nil` for an agent with no worktree.
    public var repoName: String? { place?.repo }

    /// The branch of the worktree, or `nil`.
    public var branch: String? { place?.repo == nil ? nil : place?.branch }

    /// The place as one text: "shop-api › lane/auth", or "~/notes" with no repo, or "No repo".
    public var repoAndBranch: String { card.placeText }

    /// The count of changed files of the worktree: staged, not staged and not tracked. `nil` with no worktree.
    public var changedFiles: Int64? {
        guard let worktree else { return nil }
        return max(0, worktree.staged) + max(0, worktree.unstaged) + max(0, worktree.untracked)
    }
}
