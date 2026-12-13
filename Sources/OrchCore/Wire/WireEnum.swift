/// An enum that travels as a string and that can grow in a later version.
///
/// An unknown string never fails a decode. It becomes `unrecognized(text)` and keeps its text,
/// so a value from a newer peer survives a round trip.
/// The case has the name `unrecognized`, not `unknown`, because `unknown` is a real agent state.
public protocol WireEnum: Hashable, Sendable, CustomStringConvertible {
    /// Each case that this build knows, with no `unrecognized` value.
    static var knownCases: [Self] { get }
    /// The value for a string that this build does not know.
    static func unrecognized(_ text: String) -> Self
    /// The string on the wire.
    var wireValue: String { get }
}

extension WireEnum {
    /// Creates the case for a wire string. An unknown string gives `unrecognized(wireValue)`.
    public init(wireValue: String) {
        self = Self.knownCases.first { $0.wireValue == wireValue } ?? .unrecognized(wireValue)
    }

    /// `false` for an `unrecognized` value.
    public var isRecognized: Bool {
        Self.knownCases.contains(self)
    }

    public var description: String { wireValue }
}

/// A fault in the fields of one control message or one entity record.
public struct MessageError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The `t` of the message, the kind of the record, or `""` when it is not known.
    public var type: String
    /// The path of the field, for example `client.instance`.
    public var field: String
    /// What is wrong, in a few words.
    public var problem: String

    /// Creates a fault value.
    public init(type: String, field: String, problem: String) {
        self.type = type
        self.field = field
        self.problem = problem
    }

    public var description: String { "\(type.isEmpty ? "message" : type): field '\(field)' \(problem)" }
}

/// Reads typed fields from a JSON object. An absent field and `null` mean the same.
struct ObjectReader {
    let type: String
    let path: String
    let members: [String: JSONValue]

    init(type: String, path: String = "", members: [String: JSONValue]) {
        self.type = type
        self.path = path
        self.members = members
    }

    /// Creates a reader for a value that must be an object.
    init(type: String, value: JSONValue) throws(MessageError) {
        guard case .object(let members) = value else {
            throw MessageError(type: type, field: "", problem: "is not an object")
        }
        self.init(type: type, members: members)
    }

    func fail(_ key: String, _ problem: String) -> MessageError {
        MessageError(type: type, field: path.isEmpty ? key : "\(path).\(key)", problem: problem)
    }

    /// The value of a field, or `nil` when it is absent or `null`.
    func value(_ key: String) -> JSONValue? {
        guard let value = members[key], !value.isNull else { return nil }
        return value
    }

    private func required(_ key: String) throws(MessageError) -> JSONValue {
        guard let value = value(key) else { throw fail(key, "is missing") }
        return value
    }

    func optionalString(_ key: String) throws(MessageError) -> String? {
        guard let value = value(key) else { return nil }
        guard let text = value.stringValue else { throw fail(key, "is not a string") }
        return text
    }

    func string(_ key: String) throws(MessageError) -> String {
        guard let text = try optionalString(key) else { throw fail(key, "is missing") }
        return text
    }

    func string(_ key: String, default fallback: String) throws(MessageError) -> String {
        try optionalString(key) ?? fallback
    }

    func optionalInt(_ key: String) throws(MessageError) -> Int64? {
        guard let value = value(key) else { return nil }
        guard let number = value.intValue else { throw fail(key, "is not an integer") }
        return number
    }

    func int(_ key: String) throws(MessageError) -> Int64 {
        guard let number = try optionalInt(key) else { throw fail(key, "is missing") }
        return number
    }

    func optionalUInt(_ key: String) throws(MessageError) -> UInt64? {
        guard let number = try optionalInt(key) else { return nil }
        guard number >= 0 else { throw fail(key, "is negative") }
        return UInt64(number)
    }

    func uint(_ key: String) throws(MessageError) -> UInt64 {
        guard let number = try optionalUInt(key) else { throw fail(key, "is missing") }
        return number
    }

    /// An integer in a closed range, as `Int`.
    func int(_ key: String, in range: ClosedRange<Int64>) throws(MessageError) -> Int {
        let number = try int(key)
        guard range.contains(number) else { throw fail(key, "is out of range") }
        return Int(number)
    }

    func optionalInt(_ key: String, in range: ClosedRange<Int64>) throws(MessageError) -> Int? {
        guard let number = try optionalInt(key) else { return nil }
        guard range.contains(number) else { throw fail(key, "is out of range") }
        return Int(number)
    }

    func uint32(_ key: String) throws(MessageError) -> UInt32 {
        let number = try uint(key)
        guard number <= UInt64(UInt32.max) else { throw fail(key, "is out of range") }
        return UInt32(number)
    }

    func optionalBool(_ key: String) throws(MessageError) -> Bool? {
        guard let value = value(key) else { return nil }
        guard let flag = value.boolValue else { throw fail(key, "is not a boolean") }
        return flag
    }

    func bool(_ key: String, default fallback: Bool) throws(MessageError) -> Bool {
        try optionalBool(key) ?? fallback
    }

    func optionalDouble(_ key: String) throws(MessageError) -> Double? {
        guard let value = value(key) else { return nil }
        guard let number = value.doubleValue else { throw fail(key, "is not a number") }
        return number
    }

    func optionalObject(_ key: String) throws(MessageError) -> ObjectReader? {
        guard let value = value(key) else { return nil }
        guard case .object(let members) = value else { throw fail(key, "is not an object") }
        return ObjectReader(type: type, path: path.isEmpty ? key : "\(path).\(key)", members: members)
    }

    func object(_ key: String) throws(MessageError) -> ObjectReader {
        guard let reader = try optionalObject(key) else { throw fail(key, "is missing") }
        return reader
    }

    func optionalArray(_ key: String) throws(MessageError) -> [JSONValue]? {
        guard let value = value(key) else { return nil }
        guard case .array(let elements) = value else { throw fail(key, "is not an array") }
        return elements
    }

    func array(_ key: String) throws(MessageError) -> [JSONValue] {
        guard let elements = try optionalArray(key) else { throw fail(key, "is missing") }
        return elements
    }

    /// A list of strings. An absent field gives an empty list.
    func strings(_ key: String) throws(MessageError) -> [String] {
        guard let elements = try optionalArray(key) else { return [] }
        var result: [String] = []
        result.reserveCapacity(elements.count)
        for element in elements {
            guard let text = element.stringValue else { throw fail(key, "has an element that is not a string") }
            result.append(text)
        }
        return result
    }

    func optionalEnum<E: WireEnum>(_ key: String, as _: E.Type = E.self) throws(MessageError) -> E? {
        guard let text = try optionalString(key) else { return nil }
        return E(wireValue: text)
    }

    func wireEnum<E: WireEnum>(_ key: String, as _: E.Type = E.self) throws(MessageError) -> E {
        E(wireValue: try string(key))
    }

    func optionalKey(_ key: String) throws(MessageError) -> EntityKey? {
        guard let reader = try optionalObject(key) else { return nil }
        return EntityKey(kind: try reader.string("kind"), id: try reader.string("id"))
    }
}

/// Builds a JSON object and leaves out each field that has no value.
struct ObjectWriter {
    var members: [String: JSONValue] = [:]

    mutating func set(_ key: String, _ value: JSONValue?) {
        if let value { members[key] = value }
    }

    mutating func set(_ key: String, _ value: String?) {
        if let value { members[key] = .string(value) }
    }

    mutating func set(_ key: String, _ value: Bool?) {
        if let value { members[key] = .bool(value) }
    }

    mutating func set(_ key: String, _ value: Int64?) {
        if let value { members[key] = .int(value) }
    }

    mutating func set(_ key: String, _ value: Int?) {
        if let value { members[key] = .int(Int64(value)) }
    }

    mutating func set(_ key: String, _ value: UInt64?) {
        if let value { members[key] = .int(Int64(clamping: value)) }
    }

    mutating func set(_ key: String, _ value: UInt32?) {
        if let value { members[key] = .int(Int64(value)) }
    }

    mutating func set(_ key: String, _ value: Double?) {
        if let value { members[key] = .double(value) }
    }

    mutating func set(_ key: String, _ value: [String]?) {
        if let value { members[key] = .array(value.map { .string($0) }) }
    }

    mutating func set<E: WireEnum>(_ key: String, _ value: E?) {
        if let value { members[key] = .string(value.wireValue) }
    }

    mutating func set(_ key: String, _ value: EntityKey?) {
        if let value { members[key] = value.json }
    }

    var json: JSONValue { .object(members) }
}

/// The identity of one entity: its kind and its `id`. A command target uses the same pair.
public struct EntityKey: Hashable, Sendable, Comparable, CustomStringConvertible {
    /// The kind, for example `agent`. The protocol treats it as an opaque string.
    public var kind: String
    /// The `id`, unique in its kind.
    public var id: String

    /// Creates a key.
    public init(kind: String, id: String) {
        self.kind = kind
        self.id = id
    }

    /// Orders by kind, then by `id`, in the order of the UTF-8 bytes.
    public static func < (lhs: EntityKey, rhs: EntityKey) -> Bool {
        if lhs.kind != rhs.kind { return lhs.kind.utf8.lexicographicallyPrecedes(rhs.kind.utf8) }
        return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
    }

    public var description: String { "\(kind)/\(id)" }

    /// The JSON form `{"kind": ..., "id": ...}`.
    public var json: JSONValue {
        .object(["kind": .string(kind), "id": .string(id)])
    }
}
