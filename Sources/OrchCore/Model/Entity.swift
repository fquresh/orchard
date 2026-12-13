/// The entity kinds of the product. The protocol itself accepts each kind string.
public enum EntityKind {
    /// One machine with a daemon. Its `id` is the install UUID of the daemon.
    public static let machine = "machine"
    /// One coding agent session. Its `id` is `<adapter>:<native id>`, for example `cc:<sessionId>`.
    public static let agent = "agent"
    /// One git worktree. Its `id` is its absolute path.
    public static let worktree = "worktree"
    /// One item that needs the user. Its `id` is `att:<n>`.
    public static let attention = "attention"
}

/// One entity as the sync carries it: a key, the `rev` of its last `put`, and an opaque JSON object.
public struct Entity: Sendable, Equatable {
    /// The kind and the `id`.
    public var key: EntityKey
    /// The `seq` of the last `put` of the entity.
    public var rev: UInt64
    /// The fields of the entity. Always a JSON object.
    public var data: JSONValue

    /// Creates an entity.
    public init(key: EntityKey, rev: UInt64, data: JSONValue) {
        self.key = key
        self.rev = rev
        self.data = data
    }

    /// Decodes the data as a typed record.
    ///
    /// Fails when the kind is not the kind of the record, or when a field has the wrong type.
    public func decode<Record: EntityRecord>(_ type: Record.Type = Record.self) throws(MessageError) -> Record {
        guard key.kind == Record.kind else {
            throw MessageError(type: Record.kind, field: "kind", problem: "is '\(key.kind)'")
        }
        return try Record(data: data)
    }
}

/// A typed view of the `data` of one entity kind.
///
/// A decoder ignores each unknown field and gives a default for each absent field.
/// It fails only when a field has the wrong JSON type.
/// The store and the replica never use these types. They carry `data` as opaque JSON.
public protocol EntityRecord: Sendable, Equatable {
    /// The entity kind that the record belongs to.
    static var kind: String { get }
    /// Decodes a record from the `data` object of an entity.
    init(data: JSONValue) throws(MessageError)
    /// The `data` object of the record.
    var data: JSONValue { get }
}
