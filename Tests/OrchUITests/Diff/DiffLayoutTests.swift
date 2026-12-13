// The diff layout: rows, offsets, collapse and the lookup from a text offset to a row.
import Foundation
import Testing

@testable import OrchUI

@Suite("DiffLayout")
struct DiffLayoutTests {
    let document = DiffParser.parse(DiffFixtures.threeFiles)

    @Test("the fixture has 3 files with the expected counts")
    func fixture() {
        #expect(document.files.map(\.path) == ["Sources/Link/Reconnect.swift", "Tests/LinkTests/ReconnectTests.swift", "docs/notes/old-plan.md"])
        #expect(document.files.map(\.status) == [.modified, .added, .deleted])
        #expect(document.files[0].additions == 7 && document.files[0].deletions == 2)
        #expect(document.files[1].additions == 12)
        #expect(document.files[2].deletions == 3)
    }

    @Test("the text has one line for each row, and each start offset is exact")
    func rowsMatchLines() {
        let layout = DiffLayout(document: document)
        let lines = layout.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == layout.rows.count)
        #expect(layout.rowStarts.count == layout.rows.count)
        let utf16 = Array(layout.text.utf16)
        for (index, start) in layout.rowStarts.enumerated() {
            #expect(start == 0 || utf16[start - 1] == 0x0A, "row \(index)")
        }
        #expect(layout.headerRows.count == 3)
        #expect(layout.rows[layout.headerRows[1]].kind == .fileHeader)
        #expect(layout.text.hasPrefix("▾ Sources/Link/Reconnect.swift   +"))
    }

    @Test("the markers and the numbers of the rows follow the diff")
    func rowContent() throws {
        let layout = DiffLayout(document: document)
        let first = layout.headerRows[0]
        #expect(layout.rows[first + 1].kind == .hunk)
        let additionRow = try #require(layout.rows.firstIndex { $0.kind == .addition })
        #expect(layout.rows[additionRow].oldNumber == 0 && layout.rows[additionRow].newNumber > 0)
        let lines = layout.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines[additionRow].hasPrefix("+"))
        let deletionRow = try #require(layout.rows.firstIndex { $0.kind == .deletion })
        #expect(lines[deletionRow].hasPrefix("-"))
        #expect(layout.maxLineNumber >= 40)
    }

    @Test("a collapsed file shows its header only")
    func collapse() {
        let full = DiffLayout(document: document)
        let collapsed = DiffLayout(document: document, collapsed: [0])
        let removed = document.files[0].lines.count
        #expect(collapsed.rows.count == full.rows.count - removed)
        #expect(collapsed.text.hasPrefix("▸ Sources/Link/Reconnect.swift"))
        #expect(DiffLayout(document: document, collapsed: [0, 1, 2]).rows.count == 3)
        #expect(DiffLayout(document: document, collapsed: [0, 1, 2]).rows.allSatisfy { $0.kind == .fileHeader })
    }

    @Test("an offset maps to its row by binary search")
    func lookup() {
        let layout = DiffLayout(document: document)
        for (index, start) in layout.rowStarts.enumerated() {
            #expect(layout.row(at: start) == index)
        }
        let total = layout.text.utf16.count
        #expect(layout.row(at: total) == layout.rows.count - 1)
        #expect(layout.row(at: 0) == 0)
        #expect(DiffLayout.empty.row(at: 0) == nil)
        #expect(layout.file(at: layout.rowStarts[layout.headerRows[2]]) == 2)
    }

    @Test("a binary file and a rename show a note row")
    func notes() {
        let text = """
            diff --git a/logo.png b/logo.png
            Binary files a/logo.png and b/logo.png differ
            diff --git a/a.txt b/b.txt
            similarity index 100%
            rename from a.txt
            rename to b.txt
            """
        let layout = DiffLayout(document: DiffParser.parse(text))
        #expect(layout.rows.map(\.kind) == [.fileHeader, .note, .fileHeader, .note])
        #expect(layout.text.contains("Binary file not shown"))
        #expect(layout.text.contains("a.txt → b.txt"))
    }

    @Test("a layout of 20,000 lines builds in under half a second")
    func large() {
        let document = DiffParser.parse(DiffFixtures.large(lines: 20_000))
        let clock = ContinuousClock()
        var layout = DiffLayout.empty
        let elapsed = clock.measure { layout = DiffLayout(document: document) }
        #expect(layout.rows.count >= 20_000)
        #expect(layout.rowStarts.last == (layout.text.utf16.count - layout.text.split(separator: "\n", omittingEmptySubsequences: false).last!.utf16.count))
        #expect(elapsed < .milliseconds(500), "layout time \(elapsed)")
    }
}
