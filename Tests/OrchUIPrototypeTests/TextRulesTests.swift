import Testing

@testable import OrchUIPrototype

@Suite struct PlainTextTests {
    @Test(arguments: [
        ("## Summary\nThe audit found 13 issues.", "The audit found 13 issues."),
        ("**Summary**\n\nServer and pad build.", "Server and pad build."),
        ("The report is ready: [outreach.html](file:///x/outreach.html).", "The report is ready: outreach.html."),
        ("- **Fixed** the `LoginFlow` test", "Fixed the LoginFlow test"),
        ("> quoted *text* here", "quoted text here"),
        ("1. First step", "First step"),
        ("```swift\nlet x = 1\n```\nDone with x.", "Done with x."),
        ("---\n\nAfter the rule", "After the rule"),
        ("Keep snake_case and 2*3 as they are", "Keep snake_case and 2*3 as they are"),
        ("Line one<br>still one", "Line onestill one"),
        ("![diagram](a.png) shows the flow", "diagram shows the flow"),
        ("| a | b |\n|---|---|", "a · b"),
        ("## Only a heading", "Only a heading"),
        ("", ""),
        ("~~old~~ new", "old new"),
    ])
    func stripsMarkdown(input: String, expected: String) {
        #expect(PlainText.summary(input) == expected)
    }

    @Test func cutsLongLines() {
        let line = PlainText.summary(String(repeating: "a", count: 500), limit: 10)
        #expect(line == "aaaaaaaaaa...")
    }
}

@Suite struct TitleRuleTests {
    @Test func aUserNameWins() {
        let input = TitleRule.Input(sessionName: "fix-57", nameIsUserSet: true, goal: "Goal", harness: "Claude Code")
        #expect(TitleRule.title(input) == "fix-57")
    }

    @Test func aGeneratedNameFallsToTheGoal() {
        let input = TitleRule.Input(sessionName: "research-57", goal: "## Audit the **billing** code", harness: "Claude Code")
        #expect(TitleRule.title(input) == "Audit the billing code")
    }

    @Test func thenTheFirstPromptThenTheFolder() {
        #expect(TitleRule.title(.init(sessionName: "api-tests-16", request: "Port the importer", harness: "Codex")) == "Port the importer")
        #expect(TitleRule.title(.init(cwd: "/Users/dev/src/shop-api", harness: "Hermes")) == "shop-api")
        #expect(TitleRule.title(.init(harness: "Process", pid: 4_242)) == "Process 4242")
    }

    @Test(arguments: [
        ("research-57", true), ("agentic-op-16", true), ("a1b2c3d4e5", true),
        ("Billing audit", false), ("lane-auth", false), ("fix-57x", false), ("Fix-57", false),
    ])
    func detectsGeneratedNames(name: String, generated: Bool) {
        #expect(TitleRule.isGenerated(name) == generated)
    }
}

@Suite struct NumberTextTests {
    @Test func contextIsAShareOfTheLimit() {
        #expect(NumberText.context(tokens: 82_000, limit: 200_000) == "41%")
        #expect(NumberText.context(tokens: 82_000, limit: nil) == "82k")
        #expect(NumberText.context(tokens: 9_400_000, limit: 0) == "9.4M")
    }

    @Test func ages() {
        #expect(NumberText.age(seconds: 45) == "45s")
        #expect(NumberText.age(seconds: 720) == "12m")
        #expect(NumberText.age(seconds: 18_000) == "5h")
        #expect(NumberText.age(seconds: 259_200) == "3d")
    }
}
