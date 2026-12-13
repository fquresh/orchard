// Synthetic diffs for tests and pictures. Each path and each line is invented.
import Foundation

/// Synthetic diff text.
public nonisolated enum DiffFixtures {
    /// A diff of 3 files: a modified Swift file with 2 hunks, a new test file and a deleted note.
    public static let threeFiles = """
        diff --git a/Sources/Link/Reconnect.swift b/Sources/Link/Reconnect.swift
        index 3f2a1b4..9c8d7e6 100644
        --- a/Sources/Link/Reconnect.swift
        +++ b/Sources/Link/Reconnect.swift
        @@ -12,9 +12,13 @@ struct Reconnect {
             let maxAttempts = 5
             var attempt = 0
        -    var delay: Duration = .seconds(1)
        +    /// The first wait. Each retry doubles it, up to `maxDelay`.
        +    var delay: Duration = .milliseconds(250)
        +    let maxDelay: Duration = .seconds(8)

             mutating func next() -> Duration? {
        -        guard attempt < maxAttempts else { return nil }
        +        guard attempt < maxAttempts else {
        +            return nil
        +        }
                 attempt += 1
                 return delay
             }
        @@ -40,4 +44,5 @@ extension Reconnect {
             func reset() {
                 attempt = 0
        +        delay = .milliseconds(250)
             }
         }
        diff --git a/Tests/LinkTests/ReconnectTests.swift b/Tests/LinkTests/ReconnectTests.swift
        new file mode 100644
        index 0000000..5d1c2aa
        --- /dev/null
        +++ b/Tests/LinkTests/ReconnectTests.swift
        @@ -0,0 +1,12 @@
        +import Testing
        +
        +@testable import Link
        +
        +@Suite("Reconnect")
        +struct ReconnectTests {
        +    @Test("the wait doubles up to the maximum")
        +    func doubles() {
        +        var plan = Reconnect()
        +        #expect(plan.next() == .milliseconds(250))
        +    }
        +}
        diff --git a/docs/notes/old-plan.md b/docs/notes/old-plan.md
        deleted file mode 100644
        index 7a7a7a7..0000000
        --- a/docs/notes/old-plan.md
        +++ /dev/null
        @@ -1,3 +0,0 @@
        -# Old plan
        -
        -Reconnect after 1 second, always.
        """

    /// A diff with about `lines` lines in many files, for the scroll test. Each file has 100 changed lines.
    public static func large(lines: Int) -> String {
        var output = ""
        output.reserveCapacity(lines * 48)
        var written = 0
        var file = 0
        while written < lines {
            let path = "Sources/Module\(file % 12)/File\(file).swift"
            output += "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n"
            var old = 1
            var new = 1
            // Each hunk has 6 context lines, 1 deleted line and 2 added lines: 9 lines.
            for hunk in 0..<11 where written < lines {
                output += "@@ -\(old),7 +\(new),8 @@ func work\(hunk)()\n"
                for context in 0..<3 { output += "     let value\(context) = compute(\(hunk), \(context))\n" }
                output += "-    let removed = old(\(hunk))\n"
                output += "+    let added = new(\(hunk))\n"
                output += "+    let extra = more(\(hunk))\n"
                for context in 3..<6 { output += "     let value\(context) = compute(\(hunk), \(context))\n" }
                written += 10
                old += 40
                new += 41
            }
            file += 1
        }
        return output
    }
}
