// The parser of a unified diff (the output of `git diff`, or of `diff -u`) and the types it produces.
// Pure code with limits. The text comes from a daemon, so it is untrusted: a bad diff gives a short
// document or an empty one, never a crash and never an unbounded allocation.
import Foundation

/// The kind of one line of a diff.
public nonisolated enum DiffLineKind: UInt8, Sendable, Equatable {
    /// A line that did not change.
    case context
    /// A line that the change added.
    case addition
    /// A line that the change removed.
    case deletion
    /// The line "\ No newline at end of file".
    case noNewline
    /// A hunk header: `@@ -10,6 +10,8 @@ heading`.
    case hunk
}

/// One line of a diff, with the line numbers of both sides.
public nonisolated struct DiffLine: Sendable, Equatable {
    /// The kind.
    public let kind: DiffLineKind
    /// The line number in the old file, or 0 when the line has none (an addition, a header).
    public let oldNumber: Int32
    /// The line number in the new file, or 0 when the line has none (a deletion, a header).
    public let newNumber: Int32
    /// The text without the leading marker (`+`, `-` or a space). A hunk header keeps its full text.
    public let text: String
}

/// How a file changed.
public nonisolated enum DiffFileStatus: Sendable, Equatable {
    case modified, added, deleted, renamed

    /// The SF Symbol of the status.
    public var symbol: String {
        switch self {
        case .modified: return "pencil.circle"
        case .added: return "plus.circle"
        case .deleted: return "minus.circle"
        case .renamed: return "arrow.right.circle"
        }
    }

    /// The word of the status.
    public var label: String {
        switch self {
        case .modified: return "Modified"
        case .added: return "Added"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        }
    }
}

/// The diff of one file.
public nonisolated struct DiffFile: Sendable, Equatable, Identifiable {
    /// The position of the file in the document. It is the identity.
    public let id: Int
    /// The path before the change, or `nil` for a new file.
    public var oldPath: String?
    /// The path after the change, or `nil` for a deleted file.
    public var newPath: String?
    /// How the file changed.
    public var status: DiffFileStatus
    /// The lines: hunk headers and code lines, in file order.
    public var lines: [DiffLine]
    /// The count of added lines.
    public var additions: Int
    /// The count of removed lines.
    public var deletions: Int
    /// `true` for a binary file. It has no lines.
    public var isBinary: Bool
    /// A short note under the file name, for example "Mode 100644 to 100755", or `nil`.
    public var note: String?

    /// The path to show: the new path, or the old path of a deleted file.
    public var path: String { newPath ?? oldPath ?? "(unknown)" }

    /// The last path component.
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// The folder part of the path with a trailing slash, or an empty text.
    public var folder: String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[...slash])
    }
}

/// Why a document shows only a part of the diff.
public nonisolated enum DiffTruncation: Sendable, Equatable {
    /// The daemon cut the diff before it sent it.
    case source
    /// The parser stopped at the line limit.
    case lines(shown: Int)
    /// The parser stopped at the file limit.
    case files(shown: Int)

    /// The sentence for the note under the diff.
    public var note: String {
        switch self {
        case .source: return "The diff is cut. The daemon sent only the first part."
        case .lines(let shown): return "The diff is cut after \(shown.formatted()) lines."
        case .files(let shown): return "The diff is cut after \(shown.formatted()) files."
        }
    }
}

/// A parsed diff.
public nonisolated struct DiffDocument: Sendable, Equatable {
    /// The files, in the order of the diff.
    public var files: [DiffFile]
    /// Set when the document holds only a part of the diff.
    public var truncation: DiffTruncation?
    /// `true` when the parser cut at least one very long line.
    public var hasCutLines: Bool

    /// The count of added lines in all files.
    public var additions: Int { files.reduce(0) { $0 + $1.additions } }
    /// The count of removed lines in all files.
    public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
    /// The count of lines in all files.
    public var lineCount: Int { files.reduce(0) { $0 + $1.lines.count } }
    /// `true` when there is nothing to show.
    public var isEmpty: Bool { files.isEmpty }

    /// An empty document.
    public static let empty = DiffDocument(files: [], truncation: nil, hasCutLines: false)
}

/// The limits of the parser.
public nonisolated struct DiffLimits: Sendable, Equatable {
    /// The most code lines (with hunk headers) over all files.
    public var maxLines: Int
    /// The most files.
    public var maxFiles: Int
    /// The most characters of one line. A longer line is cut and ends with "…".
    public var maxLineLength: Int

    /// Creates limits.
    public init(maxLines: Int, maxFiles: Int, maxLineLength: Int) {
        self.maxLines = maxLines
        self.maxFiles = maxFiles
        self.maxLineLength = maxLineLength
    }

    /// The limits of the app.
    /// Reasons: 50,000 lines is 2.5 times the 20,000 line target and holds the memory under 20 MB;
    /// a change of more than 500 files is not a diff to read; a line of 1,000 characters shows no more
    /// than a line of 300 in a window of 1,500 pt.
    public static let standard = DiffLimits(maxLines: 50_000, maxFiles: 500, maxLineLength: 1_000)
}

/// The parser of a unified diff.
///
/// Guarantees:
/// - It never traps. Text that is not a diff gives an empty document.
/// - It reads at most `DiffLimits.maxLines` lines and `maxFiles` files, and it says so in `truncation`.
/// - The line numbers follow the hunk headers. A `---` line inside a hunk is a deleted line, not a file header.
/// - Each addition and deletion is counted, also in a file whose hunk is cut by the limit.
public nonisolated enum DiffParser {
    /// Parses a diff.
    ///
    /// - Parameters:
    ///   - text: the diff text.
    ///   - sourceTruncated: `true` when the sender cut the text. The document then says so.
    ///   - limits: the limits.
    public static func parse(_ text: String, sourceTruncated: Bool = false, limits: DiffLimits = .standard) -> DiffDocument {
        var builder = Builder(limits: limits)
        var text = text
        // `withUTF8` makes the storage contiguous, so the scan for line ends is a plain loop over bytes.
        text.withUTF8 { bytes in
            var start = 0
            while start < bytes.count, !builder.isFull {
                var end = start
                while end < bytes.count, bytes[end] != 0x0A { end += 1 }
                var lineEnd = end
                if lineEnd > start, bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
                // Invalid UTF-8 from a peer becomes U+FFFD.
                let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<lineEnd]), as: UTF8.self)
                builder.consume(Substring(line))
                start = end + 1
            }
        }
        return builder.finish(sourceTruncated: sourceTruncated)
    }

    /// The state while the parser reads lines.
    private struct Builder {
        let limits: DiffLimits
        var files: [DiffFile] = []
        /// The file that the parser reads. All changes go through optional chaining, so the line array grows in place.
        var current: DiffFile?
        var currentHasGitHeader = false
        var inHeader = false
        var oldRemaining = 0
        var newRemaining = 0
        var oldNumber: Int32 = 0
        var newNumber: Int32 = 0
        var totalLines = 0
        var cutAtLines = false
        var cutAtFiles = false
        var hasCutLines = false

        init(limits: DiffLimits) { self.limits = limits }

        var isFull: Bool { cutAtLines || cutAtFiles }
        var inHunk: Bool { oldRemaining > 0 || newRemaining > 0 }

        mutating func consume(_ line: Substring) {
            if line.hasPrefix("diff --git ") {
                oldRemaining = 0
                newRemaining = 0
                startFile(afterGitHeader: line.dropFirst("diff --git ".count))
            } else if line.hasPrefix("@@") {
                // A body line starts with a space, "+", "-" or a backslash, so "@@" always opens a hunk.
                // This also ends a hunk whose counts were wrong.
                oldRemaining = 0
                newRemaining = 0
                startHunk(line)
            } else if inHunk {
                consumeBody(line)
            } else if line.hasPrefix("--- ") {
                // A plain `diff -u` has no "diff --git" line, so "---" opens the file.
                if !inHeader { startFile(afterGitHeader: nil) }
                setOld(line.dropFirst(4))
            } else if line.hasPrefix("+++ "), inHeader {
                setNew(line.dropFirst(4))
            } else if inHeader {
                consumeHeader(line)
            } else if line.hasPrefix("\\"), let last = current?.lines.last, last.kind != .hunk {
                // "\ No newline at end of file" after the last line of a hunk.
                append(DiffLine(kind: .noNewline, oldNumber: 0, newNumber: 0, text: String(line.dropFirst(2))))
            }
            // Other text (the mail header of `git format-patch`, a note of the tool) is ignored.
        }

        mutating func startFile(afterGitHeader rest: Substring?) {
            closeFile()
            if files.count >= limits.maxFiles {
                cutAtFiles = true
                return
            }
            var file = DiffFile(
                id: files.count, oldPath: nil, newPath: nil, status: .modified, lines: [], additions: 0, deletions: 0,
                isBinary: false, note: nil)
            if let rest {
                let paths = Self.splitGitPaths(rest)
                file.oldPath = paths.old
                file.newPath = paths.new
            }
            currentHasGitHeader = rest != nil
            current = file
            inHeader = true
        }

        mutating func closeFile() {
            if let file = current {
                // A header with no hunk and no information is not a file (for example a stray "---" line).
                if !file.lines.isEmpty || file.isBinary || file.note != nil || file.status != .modified || currentHasGitHeader {
                    files.append(file)
                }
            }
            current = nil
            inHeader = false
        }

        mutating func consumeHeader(_ line: Substring) {
            if line.hasPrefix("new file mode") {
                current?.status = .added
            } else if line.hasPrefix("deleted file mode") {
                current?.status = .deleted
            } else if line.hasPrefix("rename from ") {
                current?.oldPath = Self.unquote(line.dropFirst("rename from ".count))
                current?.status = .renamed
            } else if line.hasPrefix("rename to ") {
                current?.newPath = Self.unquote(line.dropFirst("rename to ".count))
                current?.status = .renamed
            } else if line.hasPrefix("old mode ") {
                current?.note = "Mode \(line.dropFirst("old mode ".count))"
            } else if line.hasPrefix("new mode "), let note = current?.note {
                current?.note = "\(note) to \(line.dropFirst("new mode ".count))"
            } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                current?.isBinary = true
            }
        }

        mutating func setOld(_ path: Substring) {
            let old = Self.headerPath(path, prefix: "a/")
            current?.oldPath = old
            if old == nil { current?.status = .added }
        }

        mutating func setNew(_ path: Substring) {
            let new = Self.headerPath(path, prefix: "b/")
            current?.newPath = new
            if new == nil { current?.status = .deleted }
        }

        mutating func startHunk(_ line: Substring) {
            if current == nil { startFile(afterGitHeader: nil) }
            guard current != nil, !isFull else { return }
            inHeader = false
            guard let range = Self.parseHunkHeader(line) else {
                oldRemaining = 0
                newRemaining = 0
                return
            }
            oldNumber = range.oldStart
            newNumber = range.newStart
            oldRemaining = range.oldCount
            newRemaining = range.newCount
            append(DiffLine(kind: .hunk, oldNumber: 0, newNumber: 0, text: cut(line)))
        }

        mutating func consumeBody(_ line: Substring) {
            let marker = line.utf8.first
            switch marker {
            case 0x2B:  // +
                current?.additions += 1
                newRemaining -= 1
                append(DiffLine(kind: .addition, oldNumber: 0, newNumber: newNumber, text: cut(line.dropFirst())))
                newNumber += 1
            case 0x2D:  // -
                current?.deletions += 1
                oldRemaining -= 1
                append(DiffLine(kind: .deletion, oldNumber: oldNumber, newNumber: 0, text: cut(line.dropFirst())))
                oldNumber += 1
            case 0x5C:  // backslash
                append(DiffLine(kind: .noNewline, oldNumber: 0, newNumber: 0, text: cut(line.dropFirst(2))))
            default:
                // A space, or an empty line: a context line whose trailing space a tool removed.
                oldRemaining -= 1
                newRemaining -= 1
                append(
                    DiffLine(
                        kind: .context, oldNumber: oldNumber, newNumber: newNumber,
                        text: cut(marker == 0x20 ? line.dropFirst() : line)))
                oldNumber += 1
                newNumber += 1
            }
            oldRemaining = max(0, oldRemaining)
            newRemaining = max(0, newRemaining)
        }

        /// Adds a line to the current file, or stops the parse at the line limit.
        mutating func append(_ line: DiffLine) {
            if totalLines >= limits.maxLines {
                cutAtLines = true
                return
            }
            current?.lines.append(line)
            totalLines += 1
        }

        mutating func cut(_ text: Substring) -> String {
            // The byte count is a cheap upper bound of the character count.
            if text.utf8.count <= limits.maxLineLength { return String(text) }
            if text.count <= limits.maxLineLength { return String(text) }
            hasCutLines = true
            return String(text.prefix(limits.maxLineLength)) + "…"
        }

        mutating func finish(sourceTruncated: Bool) -> DiffDocument {
            closeFile()
            var truncation: DiffTruncation?
            if cutAtLines {
                truncation = .lines(shown: totalLines)
            } else if cutAtFiles {
                truncation = .files(shown: files.count)
            } else if sourceTruncated {
                truncation = .source
            }
            return DiffDocument(files: files, truncation: truncation, hasCutLines: hasCutLines)
        }

        // MARK: Header text

        /// The path of a `---` or `+++` line. `/dev/null` gives `nil`. Git adds a prefix (`a/`, `b/`) and may add a tab.
        static func headerPath(_ text: Substring, prefix: String) -> String? {
            var value = text
            if let tab = value.firstIndex(of: "\t") { value = value[..<tab] }
            let path = unquote(value)
            if path == "/dev/null" { return nil }
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }

        /// The two paths of `diff --git a/x b/y`. A path with a space can be ambiguous, so the `---` lines fix it later.
        static func splitGitPaths(_ rest: Substring) -> (old: String?, new: String?) {
            if rest.contains("\"") {
                let parts = quotedParts(rest)
                if parts.count == 2 { return (strip(parts[0], "a/"), strip(parts[1], "b/")) }
                return (nil, nil)
            }
            // Equal paths on both sides (no rename): "a/<p> b/<p>" has the length 2 * |p| + 5.
            let characters = Array(rest)
            if characters.count >= 5, (characters.count - 5) % 2 == 0 {
                let half = (characters.count - 5) / 2
                let old = String(characters[2..<(2 + half)])
                let new = String(characters[(half + 5)...])
                if old == new, rest.hasPrefix("a/"), String(characters[half + 2..<half + 5]) == " b/" { return (old, new) }
            }
            if let middle = rest.range(of: " b/") {
                let old = String(rest[..<middle.lowerBound])
                let new = String(rest[rest.index(after: middle.lowerBound)...])
                return (strip(old, "a/"), strip(new, "b/"))
            }
            return (nil, nil)
        }

        static func strip(_ path: String, _ prefix: String) -> String {
            path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }

        /// The words of a line with quoted paths: `"a/x y" "b/x y"` gives two paths.
        static func quotedParts(_ text: Substring) -> [String] {
            var parts: [String] = []
            var index = text.startIndex
            while index < text.endIndex {
                if text[index] == "\"" {
                    var end = text.index(after: index)
                    while end < text.endIndex, text[end] != "\"" {
                        let next = text.index(after: end)
                        end = text[end] == "\\" && next < text.endIndex ? text.index(after: next) : next
                    }
                    if end >= text.endIndex { break }
                    parts.append(unquote(text[index...end]))
                    index = text.index(after: end)
                } else if text[index] == " " {
                    index = text.index(after: index)
                } else {
                    let end = text[index...].firstIndex(of: " ") ?? text.endIndex
                    parts.append(String(text[index..<end]))
                    index = end
                }
            }
            return parts
        }

        /// Removes the quotes of a C-style quoted path of git, and decodes `\"`, `\\`, `\t`, `\n` and octal bytes.
        static func unquote(_ text: Substring) -> String {
            guard text.count >= 2, text.first == "\"", text.last == "\"" else { return String(text) }
            var bytes: [UInt8] = []
            let inner = Array(text.dropFirst().dropLast().utf8)
            var index = 0
            while index < inner.count {
                let byte = inner[index]
                guard byte == 0x5C, index + 1 < inner.count else {
                    bytes.append(byte)
                    index += 1
                    continue
                }
                let next = inner[index + 1]
                switch next {
                case 0x74:
                    bytes.append(0x09)
                    index += 2
                case 0x6E:
                    bytes.append(0x0A)
                    index += 2
                case 0x22, 0x5C:
                    bytes.append(next)
                    index += 2
                case 0x30...0x37:
                    var value = 0
                    var used = 0
                    while used < 3, index + 1 + used < inner.count, (0x30...0x37).contains(inner[index + 1 + used]) {
                        value = value * 8 + Int(inner[index + 1 + used] - 0x30)
                        used += 1
                    }
                    bytes.append(UInt8(truncatingIfNeeded: value))
                    index += 1 + used
                default:
                    bytes.append(byte)
                    index += 1
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        /// `@@ -a,b +c,d @@`. A missing count is 1. Returns `nil` for a header that does not parse.
        static func parseHunkHeader(_ line: Substring) -> (oldStart: Int32, oldCount: Int, newStart: Int32, newCount: Int)? {
            // Fields: "@@", "-a,b", "+c,d", "@@", then the heading.
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count >= 3, fields[0] == "@@", fields[1].hasPrefix("-"), fields[2].hasPrefix("+") else { return nil }
            guard let old = range(fields[1].dropFirst()), let new = range(fields[2].dropFirst()) else { return nil }
            return (old.start, old.count, new.start, new.count)
        }

        private static func range(_ text: Substring) -> (start: Int32, count: Int)? {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.count <= 2, let start = Int32(parts[0]), start >= 0 else { return nil }
            if parts.count == 2 {
                guard let count = Int(parts[1]), count >= 0, count <= 10_000_000 else { return nil }
                return (start, count)
            }
            return (start, 1)
        }
    }
}
