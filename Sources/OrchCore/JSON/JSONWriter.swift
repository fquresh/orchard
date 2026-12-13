extension JSONValue {
    /// Returns the canonical JSON encoding of the value as UTF-8 bytes.
    ///
    /// The canonical form has one byte sequence for each value:
    /// no white space, the keys of each object in the order of their UTF-8 bytes,
    /// and the shortest escape for each character that needs one.
    /// Equal values give equal bytes, so a test vector can compare bytes.
    /// A `.double` that is not finite becomes `null`, because JSON has no such number.
    public func encoded() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        write(into: &out)
        return out
    }

    /// Appends the canonical JSON encoding of the value to `out`.
    public func write(into out: inout [UInt8]) {
        switch self {
        case .null:
            out.append(contentsOf: "null".utf8)
        case .bool(let value):
            out.append(contentsOf: (value ? "true" : "false").utf8)
        case .int(let value):
            out.append(contentsOf: String(value).utf8)
        case .double(let value):
            out.append(contentsOf: JSONValue.text(of: value).utf8)
        case .string(let value):
            JSONValue.write(string: value, into: &out)
        case .array(let elements):
            out.append(UInt8(ascii: "["))
            var first = true
            for element in elements {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                element.write(into: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let members):
            out.append(UInt8(ascii: "{"))
            var first = true
            for key in JSONValue.sortedKeys(of: members) {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                JSONValue.write(string: key, into: &out)
                out.append(UInt8(ascii: ":"))
                members[key]?.write(into: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    /// The byte count of `encoded()`. It makes no copy of the value.
    public var encodedByteCount: Int {
        switch self {
        case .null: return 4
        case .bool(let value): return value ? 4 : 5
        case .int(let value): return JSONValue.digitCount(of: value)
        case .double(let value): return JSONValue.text(of: value).utf8.count
        case .string(let value): return JSONValue.encodedByteCount(of: value)
        case .array(let elements):
            // Two brackets, and one comma between two elements.
            return elements.reduce(2 + max(0, elements.count - 1)) { $0 + $1.encodedByteCount }
        case .object(let members):
            // Two braces, one comma between two members, and one colon for each member.
            return members.reduce(2 + max(0, members.count - 1)) {
                $0 + JSONValue.encodedByteCount(of: $1.key) + 1 + $1.value.encodedByteCount
            }
        }
    }

    /// The keys in the order of their UTF-8 bytes. This order is the same in each language.
    static func sortedKeys(of members: [String: JSONValue]) -> [String] {
        members.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private static func text(of value: Double) -> String {
        // The description of a finite Double is its shortest text that parses back to the same value.
        value.isFinite ? "\(value)" : "null"
    }

    private static func digitCount(of value: Int64) -> Int {
        var magnitude = value.magnitude
        var count = value < 0 ? 2 : 1
        while magnitude >= 10 {
            magnitude /= 10
            count += 1
        }
        return count
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func write(string: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for byte in string.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])  // \"
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])  // \\
            case 0x08: out.append(contentsOf: [0x5C, UInt8(ascii: "b")])
            case 0x0C: out.append(contentsOf: [0x5C, UInt8(ascii: "f")])
            case 0x0A: out.append(contentsOf: [0x5C, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [0x5C, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [0x5C, UInt8(ascii: "t")])
            case 0x00..<0x20:
                out.append(contentsOf: [0x5C, UInt8(ascii: "u"), UInt8(ascii: "0"), UInt8(ascii: "0")])
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            default:
                out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    private static func encodedByteCount(of string: String) -> Int {
        var count = 2
        for byte in string.utf8 {
            switch byte {
            case 0x22, 0x5C, 0x08, 0x0C, 0x0A, 0x0D, 0x09: count += 2
            case 0x00..<0x20: count += 6
            default: count += 1
            }
        }
        return count
    }
}
