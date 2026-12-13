// Each text format of the UI: ages, token counts, the cut of the activity line, clocks and paths.
import Foundation
import Testing

@testable import OrchUI

@Suite("Format")
struct FormatTests {
    // Each table has an explicit type, so the compiler does not infer it from each tuple.
    static let ages: [(Int64, String)] = [
        (0, "0s"), (999, "0s"), (1_000, "1s"), (45_000, "45s"), (59_999, "59s"), (60_000, "1m"),
        (12 * 60_000, "12m"), (59 * 60_000 + 59_000, "59m"), (3_600_000, "1h"), (5 * 3_600_000, "5h"),
        (23 * 3_600_000 + 59 * 60_000, "23h"), (86_400_000, "1d"), (52 * 86_400_000, "52d"), (-5_000, "0s"),
    ]

    @Test("an age has one unit", arguments: ages)
    func age(milliseconds: Int64, expected: String) {
        #expect(Format.age(milliseconds: milliseconds) == expected)
    }

    @Test("an age from a start time needs the start time")
    func ageSince() {
        #expect(Format.age(sinceMs: nil, nowMs: 10_000) == nil)
        #expect(Format.age(sinceMs: 4_000, nowMs: 10_000) == "6s")
        // A clock of the daemon that runs ahead gives no negative age.
        #expect(Format.age(sinceMs: 20_000, nowMs: 10_000) == "0s")
    }

    static let spokenAges: [(Int64, String)] = [
        (0, "0 seconds"), (1_000, "1 second"), (45_000, "45 seconds"), (60_000, "1 minute"), (12 * 60_000, "12 minutes"),
        (3_600_000, "1 hour"), (5 * 3_600_000, "5 hours"), (86_400_000, "1 day"), (52 * 86_400_000, "52 days"),
    ]

    @Test("a spoken age has a full unit word", arguments: spokenAges)
    func spokenAge(milliseconds: Int64, expected: String) {
        #expect(Format.spokenAge(milliseconds: milliseconds) == expected)
    }

    static let tokenCounts: [(Int64, String)] = [
        (0, "0"), (7, "7"), (999, "999"), (1_000, "1k"), (1_249, "1.2k"), (1_999, "1.9k"), (9_999, "9.9k"),
        (10_000, "10k"), (214_000, "214k"), (999_999, "999k"), (1_000_000, "1M"), (9_449_000, "9.4M"),
        (12_000_000, "12M"), (999_999_999, "999M"), (1_500_000_000, "1.5B"), (2_000_000_000_000, "2T"), (-3, "0"),
    ]

    @Test("a token count has at most 3 digits and is cut, not rounded up", arguments: tokenCounts)
    func tokens(count: Int64, expected: String) {
        #expect(Format.tokens(count) == expected)
    }

    @Test("the activity line is the first line with content, with single spaces")
    func activityFirstLine() {
        #expect(Format.activity("") == "")
        #expect(Format.activity("\n\n  Edit:   docs/a.md \t now\nsecond line") == "Edit: docs/a.md now")
        #expect(Format.activity("one\r\ntwo") == "one")
        #expect(Format.activity("   ") == "")
    }

    @Test("the activity line has no control character")
    func activityControlCharacters() {
        #expect(Format.activity("a\u{0}b\u{1B}[31mc\u{7F}") == "a b [31mc")
        // A bidi override must not change the direction of the card text.
        #expect(Format.activity("safe\u{202E}evil") == "safe evil")
    }

    @Test("a long activity line is cut at the limit and ends with 3 dots")
    func activityCut() {
        let long = String(repeating: "x", count: 500)
        let cut = Format.activity(long)
        #expect(cut.count == Format.activityLimit + 3)
        #expect(cut.hasSuffix("..."))
        #expect(Format.activity(String(repeating: "y", count: Format.activityLimit)) == String(repeating: "y", count: Format.activityLimit))
        #expect(Format.activity("abcdef", limit: 3) == "abc...")
        #expect(Format.activity("abc", limit: 3) == "abc")
    }

    @Test("the cut counts Unicode scalars, so the bytes have a bound")
    func activityCutBytes() {
        // Each "e" has 40 combining marks: 1 character, 41 scalars.
        let cluster = "e" + String(repeating: "\u{301}", count: 40)
        let hostile = String(repeating: cluster, count: 200)
        let cut = Format.activity(hostile, limit: 100)
        #expect(cut.unicodeScalars.count == 103)
        #expect(cut.utf8.count <= 4 * 100 + 3)
    }

    @Test("file counts have a singular")
    func files() {
        #expect(Format.files(0) == "0 files")
        #expect(Format.files(1) == "1 file")
        #expect(Format.files(12) == "12 files")
        #expect(Format.files(-4) == "0 files")
    }

    @Test("a clock text uses the given time zone")
    func clock() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let plusTwo = try #require(TimeZone(secondsFromGMT: 7_200))
        // 2026-03-02 16:32:07 UTC.
        let ms: Int64 = 1_772_469_127_000
        #expect(Format.clock(ms: ms, timeZone: utc) == "16:32")
        #expect(Format.clock(ms: ms, timeZone: plusTwo) == "18:32")
        #expect(Format.clockSeconds(ms: ms, timeZone: utc) == "16:32:07")
    }

    @Test("a repo name is the last part of the root path")
    func repoName() {
        #expect(Format.repoName(root: "/Users/dev/src/shop-api") == "shop-api")
        #expect(Format.repoName(root: "/Users/dev/src/shop-api/") == "shop-api")
        #expect(Format.repoName(root: "") == Format.noRepo)
        #expect(Format.repoName(root: nil) == Format.noRepo)
    }

    @Test("a path below the home directory starts with a tilde")
    func tildePath() {
        #expect(Format.tildePath("/Users/dev/src/shop-api", home: "/Users/dev") == "~/src/shop-api")
        #expect(Format.tildePath("/Users/dev", home: "/Users/dev") == "~")
        #expect(Format.tildePath("/Users/developer/x", home: "/Users/dev") == "/Users/developer/x")
        #expect(Format.tildePath("/opt/tools", home: "/Users/dev") == "/opt/tools")
    }

    @Test("a host name loses its domain")
    func shortHost() {
        #expect(Format.shortHost("laptop.local") == "laptop")
        #expect(Format.shortHost("worker") == "worker")
        #expect(Format.shortHost("") == "")
    }

    @Test("a cost has 2 decimals below $100")
    func cost() {
        #expect(Format.cost(0) == "$0.00")
        #expect(Format.cost(4.2) == "$4.20")
        #expect(Format.cost(0.046) == "$0.05")
        #expect(Format.cost(99.994) == "$99.99")
        // From $100 the cents carry no information.
        #expect(Format.cost(128.4) == "$128")
        #expect(Format.cost(1_234.567) == "$1235")
        // A value that is not a cost of a real agent gives no wrong text.
        #expect(Format.cost(-1) == "$0.00")
        #expect(Format.cost(.nan) == "$0.00")
        #expect(Format.cost(.infinity) == "$0.00")
    }
}
