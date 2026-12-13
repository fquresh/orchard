/// The text of a pane screen as lines of terminal bytes.
///
/// The text comes from another program, so it is untrusted. The functions keep the color and style sequences (SGR)
/// and drop every other escape sequence and control byte. A screen read never needs a title, a clipboard write,
/// a report request or a cursor move, and a view must not get one from a pane.
public enum AnsiScreen {
    /// The most lines of a screen. Reason: a terminal of 500 rows is far above a real pane.
    public static let maxRows = 500
    /// The most bytes of one line, with its style sequences.
    public static let maxLineBytes = 4_096
    /// The longest parameter list of a style sequence that the function keeps, in bytes.
    private static let maxStyleParameters = 64

    /// The lines of a screen text: split at each line break, cleaned, and cut to the limits.
    public static func lines(from text: String) -> [String] {
        var result: [String] = []
        // Split the bytes, not the characters: Swift reads "\r\n" as one character, and `clean` drops the "\r".
        for part in text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            if result.count == maxRows { break }
            result.append(clean(Array(part)))
        }
        // A text that ends with a line break has no last empty line.
        if result.count > 1, result.last == "", text.utf8.last == 0x0A { result.removeLast() }
        return result
    }

    /// One line with only the style sequences and printable text.
    static func clean(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(min(bytes.count, maxLineBytes))
        var i = 0
        while i < bytes.count, out.count < maxLineBytes {
            let byte = bytes[i]
            if byte == 0x1B {
                guard i + 1 < bytes.count else { break }
                switch bytes[i + 1] {
                case 0x5B:
                    var j = i + 2
                    while j < bytes.count, bytes[j] >= 0x20, bytes[j] <= 0x3F { j += 1 }
                    guard j < bytes.count else { i = bytes.count; continue }
                    let parameters = bytes[(i + 2)..<j]
                    let isStyle = bytes[j] == 0x6D && parameters.count <= maxStyleParameters
                        && parameters.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x3B || $0 == 0x3A }
                    if isStyle, out.count + (j - i + 1) <= maxLineBytes { out.append(contentsOf: bytes[i...j]) }
                    i = j + 1
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F:
                    // OSC, DCS, SOS, PM and APC end at BEL or at ESC and a backslash.
                    var j = i + 2
                    while j < bytes.count {
                        if bytes[j] == 0x07 {
                            j += 1
                            break
                        }
                        if bytes[j] == 0x1B, j + 1 < bytes.count, bytes[j + 1] == 0x5C {
                            j += 2
                            break
                        }
                        j += 1
                    }
                    i = j
                default:
                    i += 2
                }
            } else if byte == 0x09 {
                out.append(0x20)
                i += 1
            } else if byte < 0x20 || byte == 0x7F {
                i += 1
            } else {
                out.append(byte)
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static let reset = "\u{1B}[0m"

    /// The bytes that clear the terminal and draw each line. Each line has its own row, so the cursor never scrolls the view.
    public static func repaint(_ lines: [String]) -> [UInt8] {
        var out = "\(reset)\u{1B}[H\u{1B}[2J"
        for (index, line) in lines.enumerated() {
            out += "\u{1B}[\(index + 1);1H" + line + reset
        }
        return Array(out.utf8)
    }

    /// The bytes that change a drawn screen from `old` to `new`, or `nil` when both are the same.
    /// It rewrites only the changed rows. When the row count changes, or more than half of the rows change, it repaints.
    public static func delta(from old: [String], to new: [String]) -> [UInt8]? {
        if old == new { return nil }
        guard old.count == new.count else { return repaint(new) }
        let changed = new.indices.filter { old[$0] != new[$0] }
        if changed.count * 2 > new.count { return repaint(new) }
        var out = ""
        for index in changed {
            out += "\u{1B}[\(index + 1);1H" + new[index] + reset + "\u{1B}[K"
        }
        return Array(out.utf8)
    }

    /// The count of cells of a cleaned line, without its style sequences. It counts each scalar as one cell.
    static func visibleWidth(_ line: String) -> Int {
        var width = 0
        var inSequence = false
        for scalar in line.unicodeScalars {
            if inSequence {
                if scalar.value >= 0x40 && scalar.value <= 0x7E && scalar != "[" { inSequence = false }
            } else if scalar == "\u{1B}" {
                inSequence = true
            } else {
                width += 1
            }
        }
        return width
    }
}
