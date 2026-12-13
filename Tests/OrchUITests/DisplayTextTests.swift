// Each string from a daemon is untrusted. `Format.display` cleans it before display.
// Review finding SEC-02: a title or a branch with U+202E, U+200B or a newline must not show a false text.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

@Suite("Display text")
struct DisplayTextTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var input: String
        var expected: String
        var testDescription: String { expected.isEmpty ? "empty" : expected }
    }

    static let cases: [Case] = [
        Case(input: "auth-fixes", expected: "auth-fixes"),
        // A bidi override turns "fix-gpj.exe" into a text that reads "fix-exe.jpg". It becomes a space.
        Case(input: "fix-\u{202E}gpj.exe", expected: "fix- gpj.exe"),
        Case(input: "\u{2066}main\u{2069}", expected: "main"),
        // A zero width character becomes a space, so 2 names that look the same do not show the same.
        Case(input: "ma\u{200B}in", expected: "ma in"),
        Case(input: "\u{FEFF}lane/auth", expected: "lane/auth"),
        // Each line end and each run of white space is one space. A title stays on one line.
        Case(input: "line one\nline two", expected: "line one line two"),
        Case(input: "  a\r\n\t b  ", expected: "a b"),
        Case(input: "a\u{2028}b\u{2029}c", expected: "a b c"),
        // Control characters go.
        Case(input: "bell\u{07}\u{1B}[31mred", expected: "bell [31mred"),
        Case(input: "\u{0}\u{7F}", expected: ""),
        Case(input: "", expected: ""),
        Case(input: "日本語 🚀", expected: "日本語 🚀"),
    ]

    @Test("display removes control, bidi and zero width characters and joins lines", arguments: cases)
    func clean(_ test: Case) {
        #expect(Format.display(test.input) == test.expected)
    }

    @Test("display cuts a long text at the limit")
    func cut() {
        let long = String(repeating: "x", count: 10_000)
        let result = Format.display(long)
        #expect(result.unicodeScalars.count == Format.displayLimit + 3)
        #expect(result.hasSuffix("..."))
        #expect(Format.display("abcdef", limit: 3) == "abc...")
        #expect(Format.display("abc", limit: 3) == "abc")
    }

    @Test("displayIfAny gives nil for an absent or invisible text")
    func optional() {
        #expect(Format.displayIfAny(nil) == nil)
        #expect(Format.displayIfAny("") == nil)
        #expect(Format.displayIfAny("\u{202E}\u{200B} \n") == nil)
        #expect(Format.displayIfAny(" main\n") == "main")
    }

    @MainActor
    @Test("a hostile title, branch, repo and host show clean on the card, in the sidebar and in the inspector")
    func hostileAgent() throws {
        var fleet = Fleet()
        let worktree = WorktreeRecord(repoRoot: "/src/shop\u{202E}ipa", branch: "lane/\u{200B}auth\nfixes")
        try fleet.laptop.publish([
            .put(id: "m-laptop", MachineRecord(host: "\u{202E}laptop.local\n", hooks: .installed)),
            .put(id: "w1", worktree),
            .put(id: "a1", Fleet.agent("evil\u{202E}title\nsecond line", worktree: "w1")),
            .put(id: "a2", Fleet.agent("\u{202E}\u{200B}\n")),
        ])
        try fleet.laptopConnect()
        let agent = try #require(fleet.store.agent(fleet.key("a1")))
        let content = AgentCardContent(agent)
        // Rule T1: the first line only.
        #expect(content.title == "evil title")
        #expect(content.placeText == "shop ipa › lane/ auth fixes")
        #expect(content.device == "laptop")
        // Rule T2: a title with no visible character falls back to the harness and the process id.
        let fallback = try #require(fleet.store.agent(fleet.key("a2"))).title
        #expect(!fallback.isEmpty)
        #expect(!fallback.unicodeScalars.contains { $0.properties.generalCategory == .format })

        let layout = fleet.store.layout
        #expect(layout.devices.map(\.label) == ["laptop"])
        #expect(layout.repos.map(\.label).contains("shop ipa"))
        #expect(layout.branches.map(\.label).contains("lane/ auth fixes"))

        let home = "/home/tester"
        let values = InspectorContent.fields(agent, nowMs: FleetFixtures.nowMs, home: home).map(\.value)
            + InspectorContent.gitFields(agent, home: home).map(\.value)
        for value in values {
            #expect(!value.unicodeScalars.contains { $0.properties.generalCategory == .format }, "\(value)")
            #expect(!value.contains("\n"), "\(value)")
        }
        #expect(values.contains("/src/shop ipa"))
    }
}

@Suite("Digest reuse")
@MainActor
struct DigestReuseTests {
    @Test("a digest that reuses an earlier digest equals a digest made from the record alone")
    func reuseIsExact() throws {
        let store = try FleetFixtures.store(for: .twentyAgents)
        var records = store.agents.map(\.record)
        // A record that differs from its earlier record in the activity only: the common case of a burst.
        if var changed = records.first {
            changed.activity = "**Reading** `mcp__github__get_file`"
            records.append(changed)
        }
        #expect(records.count > 10)
        for earlier in records {
            let previous = (record: earlier, digest: AgentDigest(earlier))
            for record in records {
                #expect(AgentDigest(record, reusing: previous) == AgentDigest(record))
            }
        }
    }

    @Test("the cache of a link drops a removed agent and each agent at a whole content")
    func cacheEntries() throws {
        let store = try FleetFixtures.store(for: .threeAgents)
        let record = try #require(store.agents.first?.record)
        let cache = DigestCache()
        cache.note("a1", record: record, digest: AgentDigest(record))
        #expect(cache.previous("a1")?.record == record)
        cache.remove("a1")
        #expect(cache.previous("a1") == nil)
        cache.note("a2", record: record, digest: AgentDigest(record))
        cache.removeAll()
        #expect(cache.previous("a2") == nil)
    }
}

@Suite("Clock")
@MainActor
struct ClockTests {
    @Test("a young age reads the 1 s time, an old age the 10 s time")
    func ageTime() {
        let clock = FleetClock(nowMs: 1_000_005_500)
        #expect(clock.coarseMs == 1_000_000_000)
        // 30 s old: the age shows seconds, so it reads the exact time.
        #expect(clock.ageNowMs(since: 1_000_005_500 - 30_000) == 1_000_005_500)
        // 1 hour old: the 10 s time is exact enough.
        #expect(clock.ageNowMs(since: 1_000_005_500 - 3_600_000) == 1_000_000_000)
        #expect(clock.ageNowMs(since: nil) == 1_000_000_000)
        clock.set(nowMs: 1_000_009_999)
        #expect(clock.coarseMs == 1_000_000_000)
        clock.set(nowMs: 1_000_010_000)
        #expect(clock.coarseMs == 1_000_010_000)
    }

    // MARK: - Home folders and the detail text

    @Test("a home folder at the start of a path shows as ~", arguments: [
        ("Read /Users/alex/src/shop/a.md now", "Read ~/src/shop/a.md now"),
        ("/home/alex/ci/run-42 failed", "~/ci/run-42 failed"),
        ("cd \"/Users/alex/My Repo\"", "cd \"~/My Repo\""),
        ("(/Users/alex)", "(~)"),
        ("a/Users/alex/b", "a/Users/alex/b"),
        ("/Users/Shared/cache", "/Users/Shared/cache"),
        ("/Users/", "/Users/"),
        ("no path here", "no path here"),
    ])
    func homeFolders(input: String, expected: String) {
        #expect(DisplayText.abbreviatingHomes(input) == expected)
    }

    @Test("a summary and a plain line show home folders as ~")
    func summaryUsesTilde() {
        #expect(DisplayText.summary("Read /Users/alex/src/a.md and fix it") == "Read ~/src/a.md and fix it")
        #expect(DisplayText.plain("/home/alex/src") == "~/src")
    }

    @Test("the detail keeps each content line as plain text, with no Markdown and no empty line")
    func detailLines() {
        let text = "## Task\n\nRead /Users/alex/a.md and **fix** it.\n\n```\nswift test\n```\n- Keep `SessionStore`."
        #expect(DisplayText.detail(text) == "Task\nRead ~/a.md and fix it.\nKeep SessionStore.")
        #expect(DisplayText.detail(nil) == nil)
        #expect(DisplayText.detail("```\ncode\n```") == nil)
    }

    @Test("the detail stops at its line and character limits")
    func detailLimits() throws {
        let many = (1...40).map { "line \($0)" }.joined(separator: "\n")
        let detail = try #require(DisplayText.detail(many))
        #expect(detail.split(separator: "\n").count == DisplayText.detailLines)
        let long = String(repeating: "word ", count: 600)
        let longDetail = try #require(DisplayText.detail(long))
        #expect(longDetail.count <= DisplayText.detailLimit)
    }

    @Test("a goal and a milestone show one clean line, and the tooltip has the full text")
    func digestKeepsTheDetail() throws {
        let goal = "Read /Users/alex/src/plan.md and fix the login.\n\nKeep the **API**."
        let progress = AgentProgress(
            goal: goal,
            milestones: [AgentProgress.Milestone(kind: .prompt, atMs: 1, text: "Read /Users/alex/src/plan.md\nthen fix")])
        let first = try #require(progress.milestones?.first)
        let milestone = try #require(MilestoneDigest(first))
        #expect(milestone.text == "Read ~/src/plan.md")
        #expect(milestone.detail == "Read ~/src/plan.md\nthen fix")
        #expect(DisplayText.summary(goal) == "Read ~/src/plan.md and fix the login.")
        #expect(DisplayText.detail(goal) == "Read ~/src/plan.md and fix the login.\nKeep the API.")
    }
}
