import OrchCore

/// Reads fields of a JSON object that another program wrote. Each read has a limit, and no read fails:
/// a field with a wrong type or a bad value is the same as an absent field.
struct UntrustedObject {
    let members: [String: JSONValue]

    init?(_ value: JSONValue?) {
        guard case .object(let members)? = value else { return nil }
        self.members = members
    }

    /// A string of one line with `maxLength` characters or fewer. Control characters become spaces.
    func text(_ key: String, maxLength: Int) -> String? {
        guard case .string(let raw)? = members[key] else { return nil }
        let clean = TextRules.singleLine(raw, maxLength: maxLength)
        return clean.isEmpty ? nil : clean
    }

    /// A string that the daemon uses as a path. It is absent when it is too long or holds a control character.
    func path(_ key: String) -> String? {
        guard case .string(let raw)? = members[key], !raw.isEmpty, raw.utf8.count <= TextRules.maxPathBytes else { return nil }
        for scalar in raw.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        return raw
    }

    /// An integer in a range.
    func integer(_ key: String, in range: ClosedRange<Int64>) -> Int64? {
        guard let value = members[key]?.intValue, range.contains(value) else { return nil }
        return value
    }

    /// A time in milliseconds since the Unix epoch, from 2001 to 2100.
    func timeMs(_ key: String) -> Int64? {
        integer(key, in: TextRules.plausibleTimeMs)
    }

    func bool(_ key: String) -> Bool? {
        members[key]?.boolValue
    }

    func object(_ key: String) -> UntrustedObject? {
        UntrustedObject(members[key])
    }

    func array(_ key: String) -> [JSONValue]? {
        members[key]?.arrayValue
    }
}

/// Text rules for values that reach an entity or the log.
enum TextRules {
    /// The longest path that the daemon accepts from another program. Source: `PATH_MAX` of macOS is 1,024.
    static let maxPathBytes = 1_024

    /// The times that the daemon accepts from another program: 2001-09-09 to 2100-01-01.
    /// Reason: a time outside the range is a parse fault or a unit fault (seconds for milliseconds).
    static let plausibleTimeMs: ClosedRange<Int64> = 1_000_000_000_000...4_102_444_800_000

    /// Makes one line: each run of white space and control characters becomes one space, and the ends are trimmed.
    /// The result has `maxLength` characters or fewer.
    static func singleLine(_ text: String, maxLength: Int) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            let isSpace = scalar.value <= 0x20 || scalar.value == 0x7F || scalar.value == 0x85 || scalar.value == 0xA0
                || scalar.value == 0x2028 || scalar.value == 0x2029
            if isSpace {
                pendingSpace = count > 0
                continue
            }
            if pendingSpace {
                if count + 1 >= maxLength { break }
                out.append(" ")
                count += 1
                pendingSpace = false
            }
            if count >= maxLength { break }
            out.append(scalar)
            count += 1
        }
        return String(out)
    }

    /// The first line of a text that is not empty, as one line with `maxLength` characters or fewer.
    static func firstLine(_ text: String, maxLength: Int) -> String {
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: { $0.isNewline }) {
            let clean = singleLine(String(line), maxLength: maxLength)
            if !clean.isEmpty { return clean }
        }
        return ""
    }

    /// A token for an evidence line: lower-case letters, digits, space, `-` and `_`, 40 characters or fewer.
    /// Reason: the evidence line must not carry free text of another program.
    static func token(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars.prefix(40) {
            switch scalar {
            case "a"..."z", "0"..."9", " ", "-", "_": out.unicodeScalars.append(scalar)
            case "A"..."Z": out.unicodeScalars.append(Unicode.Scalar(scalar.value + 32) ?? scalar)
            default: out.unicodeScalars.append("?")
            }
        }
        return out
    }

    /// The last component of a path, for a title.
    static func lastPathComponent(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.last.map(String.init) ?? path
    }
}

/// Civil time arithmetic with no calendar library. Each function uses UTC.
enum CivilTime {
    /// The days from 1970-01-01 to a date of the proleptic Gregorian calendar.
    /// Source: Howard Hinnant, "chrono-Compatible Low-Level Date Algorithms", `days_from_civil`.
    static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The seconds since the Unix epoch for a UTC date and time, or `nil` when a part is out of range.
    static func epochSeconds(year: Int64, month: Int64, day: Int64, hour: Int64, minute: Int64, second: Int64) -> Int64? {
        guard (1970...9999).contains(year), (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour),
            (0...59).contains(minute), (0...60).contains(second)
        else { return nil }
        return daysFromCivil(year: year, month: month, day: day) * 86_400 + hour * 3_600 + minute * 60 + second
    }

    /// Parses an ISO 8601 time such as `2026-12-10T18:43:08.123Z` into milliseconds since the Unix epoch.
    /// It accepts 0 to 9 fraction digits, and `Z` or an offset `+hh:mm`.
    static func parseISO8601(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 20, bytes.count <= 40 else { return nil }
        func number(_ range: Range<Int>) -> Int64? {
            var value: Int64 = 0
            for index in range {
                guard index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 else { return nil }
                value = value * 10 + Int64(bytes[index] - 0x30)
            }
            return value
        }
        guard bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54 || bytes[10] == 0x20, bytes[13] == 0x3A, bytes[16] == 0x3A,
            let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), let hour = number(11..<13),
            let minute = number(14..<16), let second = number(17..<19),
            let seconds = epochSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        else { return nil }
        var index = 19
        var millis: Int64 = 0
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            var digits = 0
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                if digits < 3 { millis = millis * 10 + Int64(bytes[index] - 0x30) }
                digits += 1
                index += 1
            }
            guard digits >= 1, digits <= 9 else { return nil }
            if digits < 3 {
                for _ in digits..<3 { millis *= 10 }
            }
        }
        guard index < bytes.count else { return nil }
        var offsetSeconds: Int64 = 0
        if bytes[index] == 0x5A {
            guard index + 1 == bytes.count else { return nil }
        } else if bytes[index] == 0x2B || bytes[index] == 0x2D {
            guard index + 6 == bytes.count, bytes[index + 3] == 0x3A, let hours = number((index + 1)..<(index + 3)),
                let minutes = number((index + 4)..<(index + 6)), hours <= 23, minutes <= 59
            else { return nil }
            offsetSeconds = (hours * 3_600 + minutes * 60) * (bytes[index] == 0x2B ? 1 : -1)
        } else {
            return nil
        }
        return (seconds - offsetSeconds) * 1_000 + millis
    }
}
