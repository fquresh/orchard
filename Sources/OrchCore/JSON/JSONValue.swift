/// One JSON value.
///
/// The protocol treats the `data` of an entity and the `args` of a command as opaque JSON.
/// This type holds such a value with no knowledge of its meaning.
/// An integer literal becomes `.int`. A number with a fraction or an exponent becomes `.double`.
public enum JSONValue: Sendable, Hashable {
    /// The JSON value `null`.
    case null
    /// A JSON boolean.
    case bool(Bool)
    /// A JSON number that is an integer in the `Int64` range.
    case int(Int64)
    /// Each other JSON number. The value is always finite after a parse.
    case double(Double)
    /// A JSON string.
    case string(String)
    /// A JSON array.
    case array([JSONValue])
    /// A JSON object. Each key occurs one time.
    case object([String: JSONValue])
}

extension JSONValue {
    /// The string, or `nil` when the value is not a string.
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The integer, or `nil` when the value is not a whole number in the `Int64` range.
    ///
    /// A `.double` with no fraction counts, because some encoders write `3.0` for 3.
    public var intValue: Int64? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            // 2^63 is exact as a Double. The range check keeps the conversion safe.
            guard value.rounded(.towardZero) == value, value >= -9_223_372_036_854_775_808.0,
                value < 9_223_372_036_854_775_808.0
            else { return nil }
            return Int64(value)
        default:
            return nil
        }
    }

    /// The integer as an unsigned value, or `nil` when it is negative or not an integer.
    public var uintValue: UInt64? {
        guard let value = intValue, value >= 0 else { return nil }
        return UInt64(value)
    }

    /// The boolean, or `nil` when the value is not a boolean.
    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// The number as a `Double`, or `nil` when the value is not a number.
    public var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    /// The elements, or `nil` when the value is not an array.
    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// The members, or `nil` when the value is not an object.
    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// `true` when the value is `null`.
    public var isNull: Bool {
        self == .null
    }

    /// The member of an object. `nil` when the value is not an object or has no such key.
    public subscript(key: String) -> JSONValue? {
        if case .object(let members) = self { return members[key] }
        return nil
    }

    /// The element of an array. `nil` when the value is not an array or the index is out of range.
    public subscript(index: Int) -> JSONValue? {
        if case .array(let elements) = self, elements.indices.contains(index) { return elements[index] }
        return nil
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    /// The last value wins when a key occurs two times.
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension JSONValue: CustomStringConvertible {
    /// The canonical JSON text of the value.
    public var description: String {
        String(decoding: encoded(), as: UTF8.self)
    }
}
