// The layout of a diff as one block of text: a row for each file header, hunk header and code line.
// Pure code. The text view shows `text`; the gutter and the line backgrounds read `rows`.
// One text with one row for each line is what keeps a diff of 20,000 lines fast: no view for each line.
import Foundation

/// What one row of the diff view shows.
public nonisolated enum DiffRowKind: UInt8, Sendable, Equatable {
    /// The header of a file: chevron, path and counts. A click collapses or expands the file.
    case fileHeader
    /// A short note of a file with no code lines: "Binary file", "Renamed from ...", a mode change.
    case note
    /// A hunk header.
    case hunk
    case context
    case addition
    case deletion
    case noNewline
}

/// One row of the diff view.
public nonisolated struct DiffRow: Sendable, Equatable {
    /// The kind.
    public let kind: DiffRowKind
    /// The old line number, or 0.
    public let oldNumber: Int32
    /// The new line number, or 0.
    public let newNumber: Int32
    /// The index of the file in the document.
    public let file: Int32
}

/// The text and the rows of a diff, for a given set of collapsed files.
///
/// Guarantees:
/// - `rows.count` equals the count of lines in `text`, and `rowStarts[i]` is the UTF-16 offset of row `i`.
/// - A collapsed file shows its header row only.
/// - `row(at:)` is a binary search, so a lookup costs O(log n) for 20,000 rows.
public nonisolated struct DiffLayout: Sendable, Equatable {
    /// The text. Lines are separated by a line feed, with none after the last line.
    public private(set) var text: String
    /// The rows, one for each line of `text`.
    public private(set) var rows: [DiffRow]
    /// The UTF-16 offset of the start of each row in `text`.
    public private(set) var rowStarts: [Int]
    /// The row index of the header of each file, by file index.
    public private(set) var headerRows: [Int]
    /// The largest line number. The gutter takes its width from it.
    public private(set) var maxLineNumber: Int32

    /// The SF-symbol-free chevrons of the header. A plain character stays in the text and copies as text.
    public static let expandedChevron = "▾"
    /// The chevron of a collapsed file.
    public static let collapsedChevron = "▸"

    /// An empty layout.
    public static let empty = DiffLayout(text: "", rows: [], rowStarts: [], headerRows: [], maxLineNumber: 0)

    /// Builds the layout.
    ///
    /// - Parameters:
    ///   - document: the parsed diff.
    ///   - collapsed: the indices of the files that show their header only.
    public init(document: DiffDocument, collapsed: Set<Int> = []) {
        var text = ""
        text.reserveCapacity(document.lineCount * 48 + document.files.count * 96)
        var rows: [DiffRow] = []
        rows.reserveCapacity(document.lineCount + document.files.count * 2)
        var starts: [Int] = []
        starts.reserveCapacity(rows.capacity)
        var headers: [Int] = []
        var offset = 0
        var maxNumber: Int32 = 0

        func add(_ kind: DiffRowKind, old: Int32 = 0, new: Int32 = 0, file: Int, _ line: String) {
            if !rows.isEmpty {
                text.append("\n")
                offset += 1
            }
            starts.append(offset)
            rows.append(DiffRow(kind: kind, oldNumber: old, newNumber: new, file: Int32(file)))
            text.append(line)
            offset += line.utf16.count
            maxNumber = max(maxNumber, old, new)
        }

        for file in document.files {
            headers.append(rows.count)
            let isCollapsed = collapsed.contains(file.id)
            add(.fileHeader, file: file.id, Self.headerText(file, collapsed: isCollapsed))
            if isCollapsed { continue }
            if let note = Self.noteText(file) { add(.note, file: file.id, note) }
            for line in file.lines {
                switch line.kind {
                case .hunk: add(.hunk, file: file.id, line.text)
                case .context: add(.context, old: line.oldNumber, new: line.newNumber, file: file.id, " " + line.text)
                case .addition: add(.addition, new: line.newNumber, file: file.id, "+" + line.text)
                case .deletion: add(.deletion, old: line.oldNumber, file: file.id, "-" + line.text)
                case .noNewline: add(.noNewline, file: file.id, "\\ " + line.text)
                }
            }
        }
        self.text = text
        self.rows = rows
        self.rowStarts = starts
        self.headerRows = headers
        self.maxLineNumber = maxNumber
    }

    private init(text: String, rows: [DiffRow], rowStarts: [Int], headerRows: [Int], maxLineNumber: Int32) {
        self.text = text
        self.rows = rows
        self.rowStarts = rowStarts
        self.headerRows = headerRows
        self.maxLineNumber = maxLineNumber
    }

    /// The text of a file header: chevron, path and the two counts.
    static func headerText(_ file: DiffFile, collapsed: Bool) -> String {
        let chevron = collapsed ? collapsedChevron : expandedChevron
        var path = file.path
        if file.status == .renamed, let old = file.oldPath, old != file.path { path = "\(old) → \(file.path)" }
        var text = "\(chevron) \(path)"
        if file.additions > 0 || file.deletions > 0 {
            text += "   +\(file.additions) −\(file.deletions)"
        } else if file.isBinary {
            text += "   binary"
        }
        return text
    }

    /// The note row of a file that has no code line, or `nil`.
    static func noteText(_ file: DiffFile) -> String? {
        if file.isBinary { return "Binary file not shown" }
        var parts: [String] = []
        if let note = file.note { parts.append(note) }
        if file.lines.isEmpty {
            switch file.status {
            case .renamed: parts.append("Renamed with no change")
            case .added: parts.append("New empty file")
            case .deleted: parts.append("Deleted")
            case .modified: break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " - ")
    }

    /// The index of the row that holds a UTF-16 offset of `text`, or `nil` for an empty layout.
    public func row(at offset: Int) -> Int? {
        guard !rowStarts.isEmpty else { return nil }
        var low = 0
        var high = rowStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if rowStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The file index of the row at an offset, or `nil`.
    public func file(at offset: Int) -> Int? { row(at: offset).map { Int(rows[$0].file) } }
}
