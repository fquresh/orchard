// A link batch after the work that must not run on the main actor: decode, clean, and merge by entity.
// The link task makes it. The main actor only assigns its fields.
import Foundation
import Synchronization
import OrchCore

/// One entity of a link, decoded and clean.
public nonisolated enum PreparedEntity: Sendable, Equatable {
    /// An agent: its record and its display texts.
    case agent(id: String, rev: UInt64, record: AgentRecord, digest: AgentDigest)
    /// A worktree: its record and its place.
    case worktree(id: String, record: WorktreeRecord, digest: WorktreeDigest)
    /// The machine entity of a daemon.
    case machine(id: String, record: MachineRecord)
    /// An attention item.
    case attention(id: String, record: AttentionRecord)
    /// An entity of a known kind whose data did not decode. The store does not show it and counts it.
    case undecodable(EntityKey)
    /// An entity of a kind that this build does not know. The store ignores it.
    case other(EntityKey)

    /// Decodes and cleans one entity. Each failure gives `undecodable`; nothing traps.
    /// With a cache, an agent reuses the clean texts of its last record (see `AgentDigest.init(_:reusing:)`).
    public init(_ entity: Entity, cache: DigestCache? = nil) {
        let id = entity.key.id
        switch entity.key.kind {
        case EntityKind.agent:
            if let record = try? AgentRecord(data: entity.data) {
                let digest = AgentDigest(record, reusing: cache?.previous(id))
                cache?.note(id, record: record, digest: digest)
                self = .agent(id: id, rev: entity.rev, record: record, digest: digest)
            } else {
                self = .undecodable(entity.key)
            }
        case EntityKind.worktree:
            if let record = try? WorktreeRecord(data: entity.data) {
                self = .worktree(id: id, record: record, digest: WorktreeDigest(record))
            } else {
                self = .undecodable(entity.key)
            }
        case EntityKind.machine:
            if let record = try? MachineRecord(data: entity.data) {
                self = .machine(id: id, record: record)
            } else {
                self = .undecodable(entity.key)
            }
        case EntityKind.attention:
            if let record = try? AttentionRecord(data: entity.data) {
                self = .attention(id: id, record: record)
            } else {
                self = .undecodable(entity.key)
            }
        default:
            self = .other(entity.key)
        }
    }

    /// The key of the entity.
    public var key: EntityKey {
        switch self {
        case .agent(let id, _, _, _): return EntityKey(kind: EntityKind.agent, id: id)
        case .worktree(let id, _, _): return EntityKey(kind: EntityKind.worktree, id: id)
        case .machine(let id, _): return EntityKey(kind: EntityKind.machine, id: id)
        case .attention(let id, _): return EntityKey(kind: EntityKind.attention, id: id)
        case .undecodable(let key), .other(let key): return key
        }
    }
}

/// One change of a prepared batch.
public nonisolated enum PreparedChange: Sendable, Equatable {
    /// The entity is new or has a new value.
    case put(PreparedEntity)
    /// The entity is gone.
    case removed(EntityKey)

    /// The key of the entity.
    public var key: EntityKey {
        switch self {
        case .put(let entity): return entity.key
        case .removed(let key): return key
        }
    }
}

/// The prepared form of one or more `DaemonBatch` values of one link.
///
/// Guarantees:
/// - Applying it gives the same entities as applying each source batch in order.
/// - It holds at most one change for each entity: a later change of an entity replaces the earlier one.
///   The end state of a link depends only on the last change of each entity, so the merge loses nothing.
///   Reason: under a burst, the main actor applies each entity once per frame, not once per daemon event.
public nonisolated struct PreparedBatch: Sendable, Equatable {
    /// The newest link status, when it changed.
    public var status: LinkStatus?
    /// The whole content of the link, or `nil`. When set, the store makes the entities equal to it before `changes`.
    public var content: [PreparedEntity]?
    /// The changes after `content`, in the order of the first change of each entity.
    public private(set) var changes: [PreparedChange] = []
    /// The position of each entity in `changes`.
    private var positions: [EntityKey: Int] = [:]
    /// The count of daemon batches in this value. The signposts and the tests read it.
    public private(set) var sourceCount = 0

    /// An empty batch.
    public init() {}

    /// Decodes and cleans a daemon batch. Call it off the main actor.
    /// With a cache, the clean texts of each agent come from its last record when their source is the same.
    public init(_ batch: DaemonBatch, cache: DigestCache? = nil) {
        status = batch.status
        if let entities = batch.content {
            cache?.removeAll()
            content = entities.map { PreparedEntity($0, cache: cache) }
        }
        for update in batch.updates {
            for change in update.changes {
                switch change {
                case .put(let entity): add(.put(PreparedEntity(entity, cache: cache)))
                case .removed(let key):
                    if key.kind == EntityKind.agent { cache?.remove(key.id) }
                    add(.removed(key))
                }
            }
        }
        sourceCount = 1
    }

    /// `true` when the batch holds nothing.
    public var isEmpty: Bool { status == nil && content == nil && changes.isEmpty }

    /// Adds a later batch. The newer status wins. A later content replaces each earlier change.
    public mutating func merge(_ later: PreparedBatch) {
        sourceCount += later.sourceCount
        if let status = later.status { self.status = status }
        if let content = later.content {
            self.content = content
            changes = []
            positions = [:]
        }
        for change in later.changes { add(change) }
    }

    private mutating func add(_ change: PreparedChange) {
        let key = change.key
        if let position = positions[key] {
            changes[position] = change
        } else {
            positions[key] = changes.count
            changes.append(change)
        }
    }

    public static func == (lhs: PreparedBatch, rhs: PreparedBatch) -> Bool {
        lhs.status == rhs.status && lhs.content == rhs.content && lhs.changes == rhs.changes
    }
}

/// The last record and digest of each agent of one link, so a new record cleans only the texts that changed.
///
/// Guarantees:
/// - Safe from any thread. The link prepares its batches in order, so an entry is the last record of its agent.
/// - It holds one entry for each agent of the link, and drops the entry of a removed agent.
public nonisolated final class DigestCache: Sendable {
    private let entries = Mutex<[String: (record: AgentRecord, digest: AgentDigest)]>([:])

    /// Creates an empty cache.
    public init() {}

    /// The last record and digest of an agent, or `nil`.
    public func previous(_ id: String) -> (record: AgentRecord, digest: AgentDigest)? {
        entries.withLock { $0[id] }
    }

    /// Notes the last record and digest of an agent.
    public func note(_ id: String, record: AgentRecord, digest: AgentDigest) {
        entries.withLock { $0[id] = (record, digest) }
    }

    /// Drops the entry of an agent.
    public func remove(_ id: String) {
        _ = entries.withLock { $0.removeValue(forKey: id) }
    }

    /// Drops each entry: a whole content follows.
    public func removeAll() {
        entries.withLock { $0.removeAll() }
    }
}
