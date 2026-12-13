/// A failure of the JSON parser. All input is untrusted, so each failure is a value and never a trap.
public struct JSONError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The class of a parse failure.
    public enum Kind: String, Sendable {
        /// The text ended inside a value.
        case unexpectedEnd = "unexpected end"
        /// A byte is not legal at its position.
        case unexpectedByte = "unexpected byte"
        /// A number does not follow the JSON grammar, or it is not finite.
        case invalidNumber = "invalid number"
        /// A string holds a raw control character or a bad escape.
        case invalidString = "invalid string"
        /// The bytes are not valid UTF-8, or an escape names a lone surrogate.
        case invalidUTF8 = "invalid UTF-8"
        /// An object has the same key two times.
        case duplicateKey = "duplicate key"
        /// The nesting is deeper than the limit.
        case tooDeep = "too deep"
        /// Bytes follow the end of the value.
        case trailingBytes = "trailing bytes"
    }

    /// The class of the failure.
    public var kind: Kind
    /// The byte offset of the failure.
    public var offset: Int

    /// Creates a failure value.
    public init(kind: Kind, offset: Int) {
        self.kind = kind
        self.offset = offset
    }

    public var description: String { "JSON: \(kind.rawValue) at byte \(offset)" }
}

extension JSONValue {
    /// The deepest nesting of arrays and objects that the parser accepts.
    /// Reason: the parser is recursive, and a peer must not be able to exhaust the stack.
    /// The deepest protocol message has 5 levels.
    public static let defaultMaxDepth = 64

    /// Parses one JSON text (RFC 8259) from UTF-8 bytes.
    ///
    /// The parser is strict: no byte order mark, no trailing bytes, no duplicate key,
    /// no raw control character in a string, no lone surrogate, and no number that is not finite.
    /// White space around the value is legal.
    /// The caller bounds the byte count. The parser bounds the depth.
    public static func parse(_ bytes: [UInt8], maxDepth: Int = defaultMaxDepth) throws(JSONError) -> JSONValue {
        let result: Result<JSONValue, JSONError> = bytes.withUnsafeBufferPointer { buffer in
            var parser = JSONParser(bytes: buffer, maxDepth: maxDepth)
            do throws(JSONError) {
                return .success(try parser.parseDocument())
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    /// Parses one JSON text from a string.
    public static func parse(_ text: String, maxDepth: Int = defaultMaxDepth) throws(JSONError) -> JSONValue {
        try parse(Array(text.utf8), maxDepth: maxDepth)
    }
}

/// A recursive descent parser over a byte buffer.
struct JSONParser {
    let bytes: UnsafeBufferPointer<UInt8>
    let maxDepth: Int
    var index = 0

    init(bytes: UnsafeBufferPointer<UInt8>, maxDepth: Int) {
        self.bytes = bytes
        self.maxDepth = maxDepth
    }

    private func failure(_ kind: JSONError.Kind) -> JSONError {
        JSONError(kind: kind, offset: index)
    }

    mutating func parseDocument() throws(JSONError) -> JSONValue {
        skipWhitespace()
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard index == bytes.count else { throw failure(.trailingBytes) }
        return value
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private mutating func parseValue(depth: Int) throws(JSONError) -> JSONValue {
        guard index < bytes.count else { throw failure(.unexpectedEnd) }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            return try parseObject(depth: depth)
        case UInt8(ascii: "["):
            return try parseArray(depth: depth)
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try expect(literal: "true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expect(literal: "false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expect(literal: "null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return try parseNumber()
        default:
            throw failure(.unexpectedByte)
        }
    }

    private mutating func expect(literal: StaticString) throws(JSONError) {
        let count = literal.utf8CodeUnitCount
        guard index + count <= bytes.count else { throw failure(.unexpectedEnd) }
        let matches = literal.withUTF8Buffer { expected in
            for offset in 0..<count where bytes[index + offset] != expected[offset] { return false }
            return true
        }
        guard matches else { throw failure(.unexpectedByte) }
        index += count
    }

    private mutating func parseObject(depth: Int) throws(JSONError) -> JSONValue {
        guard depth < maxDepth else { throw failure(.tooDeep) }
        index += 1  // "{"
        var members: [String: JSONValue] = [:]
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else { throw failure(.unexpectedEnd) }
            guard bytes[index] == UInt8(ascii: "\"") else { throw failure(.unexpectedByte) }
            let keyOffset = index
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count else { throw failure(.unexpectedEnd) }
            guard bytes[index] == UInt8(ascii: ":") else { throw failure(.unexpectedByte) }
            index += 1
            skipWhitespace()
            let value = try parseValue(depth: depth + 1)
            if members.updateValue(value, forKey: key) != nil {
                throw JSONError(kind: .duplicateKey, offset: keyOffset)
            }
            skipWhitespace()
            guard index < bytes.count else { throw failure(.unexpectedEnd) }
            switch bytes[index] {
            case UInt8(ascii: ","):
                index += 1
            case UInt8(ascii: "}"):
                index += 1
                return .object(members)
            default:
                throw failure(.unexpectedByte)
            }
        }
    }

    private mutating func parseArray(depth: Int) throws(JSONError) -> JSONValue {
        guard depth < maxDepth else { throw failure(.tooDeep) }
        index += 1  // "["
        var elements: [JSONValue] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(elements)
        }
        while true {
            skipWhitespace()
            elements.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard index < bytes.count else { throw failure(.unexpectedEnd) }
            switch bytes[index] {
            case UInt8(ascii: ","):
                index += 1
            case UInt8(ascii: "]"):
                index += 1
                return .array(elements)
            default:
                throw failure(.unexpectedByte)
            }
        }
    }

    private mutating func parseString() throws(JSONError) -> String {
        let start = index
        index += 1  // the opening quote
        var scratch: [UInt8] = []
        var runStart = index
        while true {
            guard index < bytes.count else { throw failure(.unexpectedEnd) }
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                scratch.append(contentsOf: bytes[runStart..<index])
                index += 1
                break
            }
            if byte == UInt8(ascii: "\\") {
                scratch.append(contentsOf: bytes[runStart..<index])
                index += 1
                try parseEscape(into: &scratch)
                runStart = index
                continue
            }
            guard byte >= 0x20 else { throw failure(.invalidString) }
            index += 1
        }
        guard let text = String(validating: scratch, as: UTF8.self) else {
            throw JSONError(kind: .invalidUTF8, offset: start)
        }
        return text
    }

    private mutating func parseEscape(into scratch: inout [UInt8]) throws(JSONError) {
        guard index < bytes.count else { throw failure(.unexpectedEnd) }
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""): scratch.append(0x22)
        case UInt8(ascii: "\\"): scratch.append(0x5C)
        case UInt8(ascii: "/"): scratch.append(0x2F)
        case UInt8(ascii: "b"): scratch.append(0x08)
        case UInt8(ascii: "f"): scratch.append(0x0C)
        case UInt8(ascii: "n"): scratch.append(0x0A)
        case UInt8(ascii: "r"): scratch.append(0x0D)
        case UInt8(ascii: "t"): scratch.append(0x09)
        case UInt8(ascii: "u"):
            let first = try parseHex4()
            var scalarValue = first
            if (0xD800...0xDBFF).contains(first) {
                // A high surrogate needs a low surrogate in the next escape.
                guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u")
                else { throw failure(.invalidUTF8) }
                index += 2
                let second = try parseHex4()
                guard (0xDC00...0xDFFF).contains(second) else { throw failure(.invalidUTF8) }
                scalarValue = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
            } else if (0xDC00...0xDFFF).contains(first) {
                throw failure(.invalidUTF8)
            }
            guard let scalar = Unicode.Scalar(scalarValue) else { throw failure(.invalidUTF8) }
            scratch.append(contentsOf: String(Character(scalar)).utf8)
        default:
            index -= 1
            throw failure(.invalidString)
        }
    }

    private mutating func parseHex4() throws(JSONError) -> UInt32 {
        guard index + 4 <= bytes.count else { throw failure(.unexpectedEnd) }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A")) + 10
            default: throw failure(.invalidString)
            }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    private mutating func parseNumber() throws(JSONError) -> JSONValue {
        let start = index
        var negative = false
        if bytes[index] == UInt8(ascii: "-") {
            negative = true
            index += 1
        }
        guard index < bytes.count else { throw failure(.unexpectedEnd) }
        // The integer part: one zero, or a digit from 1 to 9 and then digits.
        var magnitude: UInt64 = 0
        var overflow = false
        switch bytes[index] {
        case UInt8(ascii: "0"):
            index += 1
        case UInt8(ascii: "1")...UInt8(ascii: "9"):
            while index < bytes.count, let digit = digitValue(bytes[index]) {
                let (product, overflowA) = magnitude.multipliedReportingOverflow(by: 10)
                let (sum, overflowB) = product.addingReportingOverflow(digit)
                overflow = overflow || overflowA || overflowB
                magnitude = sum
                index += 1
            }
        default:
            throw failure(.invalidNumber)
        }
        var isInteger = true
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            isInteger = false
            index += 1
            guard index < bytes.count, digitValue(bytes[index]) != nil else { throw failure(.invalidNumber) }
            while index < bytes.count, digitValue(bytes[index]) != nil { index += 1 }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            isInteger = false
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard index < bytes.count, digitValue(bytes[index]) != nil else { throw failure(.invalidNumber) }
            while index < bytes.count, digitValue(bytes[index]) != nil { index += 1 }
        }
        if isInteger, !overflow {
            if negative {
                // The magnitude of Int64.min is one above Int64.max.
                if magnitude <= UInt64(Int64.max) { return .int(-Int64(magnitude)) }
                if magnitude == UInt64(Int64.max) + 1 { return .int(Int64.min) }
            } else if magnitude <= UInt64(Int64.max) {
                return .int(Int64(magnitude))
            }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard let value = Double(text), value.isFinite else {
            throw JSONError(kind: .invalidNumber, offset: start)
        }
        return .double(value)
    }

    private func digitValue(_ byte: UInt8) -> UInt64? {
        guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
        return UInt64(byte - UInt8(ascii: "0"))
    }
}
