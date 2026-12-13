/// Makes text of a peer safe to keep and safe to log.
///
/// Guarantees:
/// - `cut` returns at most `maxBytes` UTF-8 bytes, and it never splits a Unicode scalar.
/// - `log` returns one line: no control character, no format character (such as a bidi override)
///   and no line separator. Each of them becomes an escape such as `\u{A}`. A backslash becomes `\\`.
enum PeerText {
    /// The bytes of peer text that a log line or a table keeps.
    /// Reason: a type name or a code of protocol 1 has fewer than 32 bytes, so 64 bytes show each real name in full.
    static let maxBytes = 64

    /// The bytes of a peer sentence that a log line keeps, for example the `msg` of an `error`.
    /// Reason: each `msg` of this daemon has fewer than 100 bytes; a longer text is not for a log line.
    static let maxSentenceBytes = 256

    /// The mark at the end of a text that `log` cut.
    static let cutMark = "..."

    /// The first `maxBytes` bytes of `text`, cut at a scalar boundary.
    static func cut(_ text: String, maxBytes: Int = maxBytes) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            bytes += UTF8.width(scalar)
            guard bytes <= maxBytes else { break }
            out.append(scalar)
        }
        return String(out)
    }

    /// The text for a log line: cut to `maxBytes` bytes, then escaped. A cut text ends with `cutMark`.
    static func log(_ text: String, maxBytes: Int = maxBytes) -> String {
        let short = cut(text, maxBytes: maxBytes)
        var out = ""
        for scalar in short.unicodeScalars {
            if scalar == "\\" {
                out += "\\\\"
            } else if mustEscape(scalar) {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return short.utf8.count < text.utf8.count ? out + cutMark : out
    }

    private static func mustEscape(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
            return true
        default:
            return false
        }
    }
}
