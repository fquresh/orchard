import OrchCore
import Testing

@Suite("JSON value, parser and writer")
struct JSONTests {
    @Test("a value survives a round trip", arguments: [
        "null", "true", "false", "0", "-1", "9223372036854775807", "-9223372036854775808", "1.5", "-0.25",
        "\"\"", "\"a\\\"b\\\\c\\n\\t\\u0001\"", "[]", "[1,[2,[3]]]", "{}", "{\"a\":1,\"b\":{\"c\":[true,null]}}",
        "\"caf\u{E9} \u{1F600}\"",
    ])
    func roundTrip(text: String) throws {
        let value = try JSONValue.parse(text)
        let encoded = value.encoded()
        #expect(String(decoding: encoded, as: UTF8.self) == text)
        #expect(value.encodedByteCount == encoded.count)
        #expect(try JSONValue.parse(encoded) == value)
    }

    @Test("the writer sorts keys and uses no white space")
    func canonicalForm() throws {
        let value = try JSONValue.parse(" { \"b\" : 1 , \"a\" : [ 1 , 2 ] , \"aa\" : null } ")
        #expect(value.description == "{\"a\":[1,2],\"aa\":null,\"b\":1}")
    }

    @Test("numbers: an integer stays an integer, each other number is a double")
    func numbers() throws {
        #expect(try JSONValue.parse("12") == .int(12))
        #expect(try JSONValue.parse("12.0") == .double(12))
        #expect(try JSONValue.parse("1e2") == .double(100))
        #expect(try JSONValue.parse("9223372036854775808") == .double(9_223_372_036_854_775_808))
        #expect(try JSONValue.parse("12.0").intValue == 12)
        #expect(try JSONValue.parse("12.5").intValue == nil)
        #expect(try JSONValue.parse("-3").uintValue == nil)
        #expect(JSONValue.double(.infinity).description == "null")
    }

    @Test("escapes: a surrogate pair decodes to one scalar")
    func escapes() throws {
        #expect(try JSONValue.parse("\"\\ud83d\\ude00\"") == .string("\u{1F600}"))
        #expect(try JSONValue.parse("\"\\u00e9\\/\"") == .string("\u{E9}/"))
    }

    @Test("bad input fails with a value, never with a trap", arguments: [
        ("", JSONError.Kind.unexpectedEnd), ("{", .unexpectedEnd), ("[1,", .unexpectedEnd), ("{\"a\"}", .unexpectedByte),
        ("[1 2]", .unexpectedByte), ("01", .trailingBytes), ("1.", .invalidNumber), ("-", .unexpectedEnd),
        ("1e", .invalidNumber), ("1e999", .invalidNumber), ("\"a", .unexpectedEnd), ("\"\\x\"", .invalidString),
        ("\"\\ud83d\"", .invalidUTF8), ("\"\\ude00\"", .invalidUTF8), ("\"\u{01}\"", .invalidString),
        ("{\"a\":1,\"a\":2}", .duplicateKey), ("tru", .unexpectedEnd), ("nulL", .unexpectedByte), ("1 x", .trailingBytes),
        ("\u{FEFF}1", .unexpectedByte), ("+1", .unexpectedByte), (".5", .unexpectedByte), ("[1,]", .unexpectedByte),
    ])
    func badInput(text: String, kind: JSONError.Kind) {
        #expect { try JSONValue.parse(text) } throws: { error in
            (error as? JSONError)?.kind == kind
        }
    }

    @Test("bytes that are not UTF-8 fail")
    func invalidUTF8() {
        #expect(throws: JSONError.self) { try JSONValue.parse([0x22, 0xFF, 0xFE, 0x22]) }
        #expect(throws: JSONError.self) { try JSONValue.parse([0x22, 0xC0, 0x80, 0x22]) }
    }

    @Test("the depth limit stops a deep document")
    func depthLimit() throws {
        let ok = String(repeating: "[", count: 64) + String(repeating: "]", count: 64)
        #expect(throws: Never.self) { try JSONValue.parse(ok) }
        let deep = String(repeating: "[", count: 65) + String(repeating: "]", count: 65)
        #expect { try JSONValue.parse(deep) } throws: { ($0 as? JSONError)?.kind == .tooDeep }
        let veryDeep = String(repeating: "[", count: 100_000)
        #expect { try JSONValue.parse(veryDeep) } throws: { ($0 as? JSONError)?.kind == .tooDeep }
    }

    @Test("random values survive a round trip")
    func randomRoundTrip() async {
        await forEachSeed(propertySeeds(200)) { seed in try self.randomRoundTrip(seed: seed) }
    }

    /// One seed of `randomRoundTrip`.
    private func randomRoundTrip(seed: Int) throws {
        var random = SeededRandom(seed: UInt64(seed))
        let value = randomJSON(depth: 0, random: &random)
        let encoded = value.encoded()
        #expect(value.encodedByteCount == encoded.count, "seed \(seed)")
        #expect(try JSONValue.parse(encoded) == value, "seed \(seed)")
    }

    @Test("the accessors give nil for another type")
    func accessors() {
        let value: JSONValue = ["a": 1, "b": [true, "x"], "c": nil]
        #expect(value["a"]?.intValue == 1)
        #expect(value["b"]?[1]?.stringValue == "x")
        #expect(value["b"]?[2] == nil)
        #expect(value["c"]?.isNull == true)
        #expect(value["zz"] == nil)
        #expect(value.stringValue == nil)
        #expect(value["a"]?.boolValue == nil)
        #expect(value.objectValue?.count == 3)
    }
}

/// A random JSON value with strings that need escapes and with nested containers.
func randomJSON(depth: Int, random: inout SeededRandom) -> JSONValue {
    let top = depth >= 4 ? 4 : 6
    switch random.next(in: 0...top) {
    case 0: return .null
    case 1: return .bool(random.chance(1, in: 2))
    case 2: return .int(Int64(truncatingIfNeeded: random.next()) >> Int64(random.next(in: 0...63)))
    case 3: return .double(Double(random.next(in: -1_000_000...1_000_000)) / 64 + 0.5)
    case 4: return .string(randomString(random: &random))
    case 5: return .array((0..<random.next(in: 0...4)).map { _ in randomJSON(depth: depth + 1, random: &random) })
    default:
        var members: [String: JSONValue] = [:]
        for _ in 0..<random.next(in: 0...4) {
            members[randomString(random: &random)] = randomJSON(depth: depth + 1, random: &random)
        }
        return .object(members)
    }
}

func randomString(random: inout SeededRandom) -> String {
    let alphabet: [Character] = ["a", "b", "z", "\"", "\\", "/", "\n", "\t", "\u{01}", "\u{1F}", " ", "\u{E9}", "\u{1F600}", "\u{7F}"]
    return String((0..<random.next(in: 0...8)).map { _ in alphabet[random.next(in: 0...(alphabet.count - 1))] })
}
