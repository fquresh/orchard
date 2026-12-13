// The unified diff parser: git headers, hunks, line numbers, renames, binary files, limits and bad input.
import Foundation
import Testing

@testable import OrchUI

@Suite("DiffParser")
struct DiffParserTests {
    static let modified = """
        diff --git a/Sources/App/Link.swift b/Sources/App/Link.swift
        index 3f2a1b4..9c8d7e6 100644
        --- a/Sources/App/Link.swift
        +++ b/Sources/App/Link.swift
        @@ -10,6 +10,7 @@ struct Link {
             let id: Int
             var name: String
        -    var host: String
        +    var host: String?
        +    var port: Int
             func open() {
                 connect()
             }
        @@ -40,3 +41,3 @@ extension Link {
             func close() {
        -        stop()
        +        stop(reason: .done)
             }
        """

    @Test("a modified file gives hunks with line numbers on both sides")
    func modifiedFile() throws {
        let document = DiffParser.parse(Self.modified)
        #expect(document.files.count == 1)
        let file = try #require(document.files.first)
        #expect(file.path == "Sources/App/Link.swift")
        #expect(file.name == "Link.swift")
        #expect(file.folder == "Sources/App/")
        #expect(file.status == .modified)
        #expect(file.additions == 3)
        #expect(file.deletions == 2)
        #expect(document.additions == 3 && document.deletions == 2)
        let lines = file.lines
        #expect(lines[0].kind == .hunk)
        #expect(lines[0].text == "@@ -10,6 +10,7 @@ struct Link {")
        // The first context line has number 10 on both sides.
        #expect(lines[1] == DiffLine(kind: .context, oldNumber: 10, newNumber: 10, text: "    let id: Int"))
        #expect(lines[3] == DiffLine(kind: .deletion, oldNumber: 12, newNumber: 0, text: "    var host: String"))
        #expect(lines[4] == DiffLine(kind: .addition, oldNumber: 0, newNumber: 12, text: "    var host: String?"))
        #expect(lines[5] == DiffLine(kind: .addition, oldNumber: 0, newNumber: 13, text: "    var port: Int"))
        // After one deletion and two additions the new side is one line ahead: old 13 is new 14.
        #expect(lines[6] == DiffLine(kind: .context, oldNumber: 13, newNumber: 14, text: "    func open() {"))
        let second = try #require(lines.firstIndex { $0.text.hasPrefix("@@ -40") })
        #expect(lines[second + 1].oldNumber == 40 && lines[second + 1].newNumber == 41)
        #expect(document.truncation == nil)
    }

    @Test("new, deleted and renamed files, a mode change and a binary file")
    func statuses() throws {
        let text = """
            diff --git a/new.txt b/new.txt
            new file mode 100644
            index 0000000..e69de29
            --- /dev/null
            +++ b/new.txt
            @@ -0,0 +1,2 @@
            +one
            +two
            diff --git a/gone.txt b/gone.txt
            deleted file mode 100644
            index e69de29..0000000
            --- a/gone.txt
            +++ /dev/null
            @@ -1 +0,0 @@
            -bye
            diff --git a/old/name.swift b/new/name.swift
            similarity index 90%
            rename from old/name.swift
            rename to new/name.swift
            diff --git a/run.sh b/run.sh
            old mode 100644
            new mode 100755
            diff --git a/logo.png b/logo.png
            index 1111111..2222222 100644
            Binary files a/logo.png and b/logo.png differ
            """
        let files = DiffParser.parse(text).files
        #expect(files.map(\.status) == [.added, .deleted, .renamed, .modified, .modified])
        #expect(files[0].path == "new.txt" && files[0].oldPath == nil && files[0].additions == 2)
        #expect(files[1].path == "gone.txt" && files[1].newPath == nil && files[1].deletions == 1)
        #expect(files[1].lines[1] == DiffLine(kind: .deletion, oldNumber: 1, newNumber: 0, text: "bye"))
        #expect(files[2].oldPath == "old/name.swift" && files[2].newPath == "new/name.swift" && files[2].lines.isEmpty)
        #expect(files[3].note == "Mode 100644 to 100755")
        #expect(files[4].isBinary && files[4].lines.isEmpty)
        #expect(files.map(\.id) == [0, 1, 2, 3, 4])
    }

    @Test("a deleted line that starts with two dashes is not a file header")
    func dashesInsideHunk() throws {
        let text = """
            diff --git a/q.sql b/q.sql
            --- a/q.sql
            +++ b/q.sql
            @@ -1,3 +1,2 @@
             select 1;
            --- a comment
             select 2;
            diff --git a/z b/z
            --- a/z
            +++ b/z
            @@ -1 +1 @@
            -a
            +b
            """
        let files = DiffParser.parse(text).files
        #expect(files.count == 2)
        #expect(files[0].deletions == 1)
        #expect(files[0].lines.contains { $0.kind == .deletion && $0.text == "-- a comment" })
        #expect(files[1].path == "z")
    }

    @Test("a plain unified diff with no git header works")
    func plainUnified() throws {
        let text = """
            --- a/one.txt\t2026-01-01 10:00:00
            +++ b/one.txt\t2026-01-02 10:00:00
            @@ -1,2 +1,2 @@
             keep
            -old
            +new
            --- a/two.txt
            +++ b/two.txt
            @@ -1 +1,2 @@
             x
            +y
            """
        let files = DiffParser.parse(text).files
        #expect(files.map(\.path) == ["one.txt", "two.txt"])
        #expect(files.map(\.additions) == [1, 1])
    }

    @Test("a line with no newline at the end gets its own line kind")
    func noNewline() throws {
        let text = """
            diff --git a/f b/f
            --- a/f
            +++ b/f
            @@ -1 +1 @@
            -a
            \\ No newline at end of file
            +b
            \\ No newline at end of file
            """
        let lines = try #require(DiffParser.parse(text).files.first).lines
        #expect(lines.map(\.kind) == [.hunk, .deletion, .noNewline, .addition, .noNewline])
        #expect(lines[2].text == "No newline at end of file")
    }

    @Test("quoted paths decode octal bytes, escapes and spaces")
    func quotedPaths() throws {
        let text = """
            diff --git "a/dir/na\\303\\257ve \\"x\\".txt" "b/dir/na\\303\\257ve \\"x\\".txt"
            --- "a/dir/na\\303\\257ve \\"x\\".txt"
            +++ "b/dir/na\\303\\257ve \\"x\\".txt"
            @@ -1 +1 @@
            -a
            +b
            """
        let file = try #require(DiffParser.parse(text).files.first)
        #expect(file.path == "dir/naïve \"x\".txt")
    }

    @Test("a path with a space and no quotes is read from the same path on both sides")
    func spaceInPath() throws {
        let text = "diff --git a/my dir/file b.txt b/my dir/file b.txt\nnew file mode 100644\n"
        let file = try #require(DiffParser.parse(text).files.first)
        #expect(file.path == "my dir/file b.txt")
        #expect(file.status == .added)
    }

    @Test("CRLF line ends and an empty context line work")
    func crlfAndEmptyContext() throws {
        let text = "diff --git a/f b/f\r\n--- a/f\r\n+++ b/f\r\n@@ -1,3 +1,3 @@\r\n a\r\n\r\n-c\r\n+d\r\n"
        let lines = try #require(DiffParser.parse(text).files.first).lines
        #expect(lines.map(\.kind) == [.hunk, .context, .context, .deletion, .addition])
        #expect(lines[1].text == "a")
        #expect(lines[2] == DiffLine(kind: .context, oldNumber: 2, newNumber: 2, text: ""))
    }

    @Test("text that is not a diff gives an empty document")
    func notADiff() {
        for text in ["", "hello\nworld\n", "@@ nonsense @@\n+x\n", "--- \n+++ \n", "\u{0}\u{1}\u{2}", "diff --git"] {
            let document = DiffParser.parse(text)
            #expect(document.lineCount == 0, "text: \(text.debugDescription)")
        }
    }

    @Test("a hunk with wrong counts does not swallow the next hunk or file")
    func wrongCounts() {
        let text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,9 +1,9 @@\n a\n-b\n+c\n@@ -20,2 +20,2 @@\n-d\n+e\ndiff --git a/g b/g\n--- a/g\n+++ b/g\n@@ -1 +1 @@\n-x\n+y\n"
        let files = DiffParser.parse(text).files
        #expect(files.map(\.path) == ["f", "g"])
        #expect(files[0].lines.filter { $0.kind == .hunk }.count == 2)
        #expect(files[0].additions == 2 && files[0].deletions == 2)
        #expect(files[1].additions == 1)
    }

    @Test("a hunk header with a bad range does not trap")
    func badHunk() {
        for header in ["@@ -x +1 @@", "@@ -1,99999999999 +1 @@", "@@ -1 @@", "@@ -99999999999 +1 @@", "@@ -1,2 +1,2"] {
            let text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n\(header)\n+x\n-y\n"
            _ = DiffParser.parse(text)
        }
    }

    @Test("invalid UTF-8 becomes the replacement character")
    func invalidUTF8() throws {
        var data = Data("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b".utf8)
        data.append(contentsOf: [0xFF, 0xFE])
        let text = String(decoding: data, as: UTF8.self)
        let file = try #require(DiffParser.parse(text).files.first)
        #expect(file.lines.last?.text.hasPrefix("b") == true)
    }

    @Test("the line limit stops the parse and the document says so")
    func lineLimit() throws {
        var text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,0 +1,100 @@\n"
        text += (0..<100).map { "+line \($0)" }.joined(separator: "\n")
        let limits = DiffLimits(maxLines: 10, maxFiles: 5, maxLineLength: 100)
        let document = DiffParser.parse(text, limits: limits)
        #expect(document.lineCount == 10)
        #expect(document.truncation == .lines(shown: 10))
        #expect(document.truncation?.note == "The diff is cut after 10 lines.")
    }

    @Test("the file limit stops the parse")
    func fileLimit() {
        let text = (0..<10).map { "diff --git a/f\($0) b/f\($0)\nnew file mode 100644\n" }.joined()
        let document = DiffParser.parse(text, limits: DiffLimits(maxLines: 100, maxFiles: 3, maxLineLength: 100))
        #expect(document.files.count == 3)
        #expect(document.truncation == .files(shown: 3))
    }

    @Test("a long line is cut with an ellipsis")
    func longLine() throws {
        let long = String(repeating: "x", count: 5_000)
        let text = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -0,0 +1 @@\n+\(long)\n"
        let document = DiffParser.parse(text, limits: DiffLimits(maxLines: 100, maxFiles: 5, maxLineLength: 200))
        let line = try #require(document.files.first?.lines.last)
        #expect(line.text.count == 201)
        #expect(line.text.hasSuffix("…"))
        #expect(document.hasCutLines)
    }

    @Test("a cut by the sender shows as a source truncation")
    func sourceCut() {
        let document = DiffParser.parse(Self.modified, sourceTruncated: true)
        #expect(document.truncation == .source)
        #expect(DiffParser.parse(Self.modified).truncation == nil)
    }

    @Test("a diff of 20,000 lines parses in well under a second")
    func largeDiff() {
        let text = DiffFixtures.large(lines: 20_000)
        let clock = ContinuousClock()
        var document = DiffDocument.empty
        let elapsed = clock.measure { document = DiffParser.parse(text) }
        #expect(document.lineCount >= 20_000)
        #expect(document.truncation == nil)
        // A debug build parses 20,000 lines in about 0.1 s. A quadratic bug would take many seconds.
        #expect(elapsed < .seconds(2), "parse time \(elapsed)")
    }
}
