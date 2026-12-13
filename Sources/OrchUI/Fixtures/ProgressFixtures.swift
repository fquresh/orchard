// Synthetic progress for the fixture agents: harnesses other than Claude Code, plans, steps, checks and milestones.
// Each text is invented. Some texts hold Markdown and raw tool names on purpose, so a picture proves rules T1 and T5.
import Foundation
import OrchCore

/// The progress part of the fixtures.
public nonisolated enum ProgressFixtures {
    /// Adds the harness and the progress of one fixture agent. An agent with no entry stays as it is.
    static func enrich(_ agent: FixtureAgent) -> FixtureAgent {
        var agent = agent
        let now = FleetFixtures.nowMs
        func ago(_ seconds: Int64) -> Int64 { now - seconds * 1_000 }
        switch agent.id {
        case "auth-fixes":
            // A long goal and long milestones with an invented home path, as a real prompt gives them.
            // The inspector must show "~", one line each, and the full text in a tooltip.
            agent.record.progress = AgentProgress(
                goal: """
                    Read /Users/alex/src/shop/docs/auth/refresh-plan.md and fix the login flow so a session survives \
                    a token refresh, then run the whole suite.

                    Keep the public API of `SessionStore` as it is.
                    """,
                request: "The login drops after 15 minutes. Find out why and **fix it**, with tests.",
                plan: plan(["Read the session code", "Write a failing test", "Fix the refresh path", "Run the suite"], done: 2),
                step: AgentProgress.Step(text: "Bash: swift test --filter LoginFlow", sinceMs: ago(4 * 60)),
                counts: AgentProgress.Counts(turns: 3, toolCalls: 41, filesEdited: 3, commands: 9, errors: 1),
                files: ["Sources/Auth/Session.swift", "Tests/AuthTests/LoginFlowTests.swift"],
                context: AgentProgress.ContextUse(tokens: 96_000, limit: 200_000),
                milestones: [
                    AgentProgress.Milestone(
                        kind: .prompt, atMs: ago(20 * 60),
                        text: "Read /Users/alex/src/shop/docs/auth/refresh-plan.md and fix the login flow"),
                    AgentProgress.Milestone(
                        kind: .planItemDone, atMs: ago(12 * 60),
                        text: "Read /Users/alex/src/shop/Sources/Auth/SessionRefreshCoordinator.swift and its tests"),
                    AgentProgress.Milestone(
                        kind: .checkFailed, atMs: ago(5 * 60),
                        text: "swift test: LoginFlowTests.testRefreshKeepsSessionAfterExpiry failed in /home/alex/ci/run-42"),
                ])
        case "docs-site":
            agent.record.progress = AgentProgress(
                goal: "Rewrite the install guide for the 2.4 release",
                request: "## Task\nRewrite `docs/guide/install.md` for 2.4. Keep the **short** path first.",
                plan: plan(
                    [
                        "Read the 2.3 guide", "List the changed steps", "Draft the short path", "Edit the install guide",
                        "Add the upgrade notes", "Check each link", "Build the site",
                    ], done: 3),
                step: AgentProgress.Step(text: "Editing docs/guide/install.md", sinceMs: ago(70)),
                update: "**Summary**: the short path now has 3 steps. Next: the upgrade notes.",
                counts: AgentProgress.Counts(turns: 4, toolCalls: 48, filesEdited: 4, commands: 6, errors: 0),
                files: [
                    "docs/guide/install.md", "docs/guide/upgrade.md", "docs/_sidebar.yml",
                    "docs/guide/very/deep/folder/structure/that/is/long/troubleshooting.md",
                ],
                check: AgentProgress.Check(command: "npm run lint:docs", status: .passed, atMs: ago(4 * 60), exitCode: 0),
                context: AgentProgress.ContextUse(tokens: 82_000, limit: 200_000),
                milestones: [
                    AgentProgress.Milestone(kind: .prompt, atMs: ago(32 * 60), text: "Rewrite the install guide for 2.4"),
                    AgentProgress.Milestone(kind: .planItemDone, atMs: ago(24 * 60), text: "Read the 2.3 guide"),
                    AgentProgress.Milestone(kind: .checkFailed, atMs: ago(15 * 60), text: "lint: 2 broken links"),
                    AgentProgress.Milestone(kind: .planItemDone, atMs: ago(11 * 60), text: "List the changed steps"),
                    AgentProgress.Milestone(kind: .commit, atMs: ago(8 * 60), text: "Draft the short install path"),
                    AgentProgress.Milestone(kind: .checkPassed, atMs: ago(4 * 60), text: "lint passed"),
                ])
        case "image-resize":
            agent.record.harness = "hermes"
            agent.record.harnessVersion = "0.9.2"
            agent.record.model = "hermes-4-70b"
            agent.record.activity = "**Thinking** about the resize pipeline"
            agent.record.progress = AgentProgress(
                request: "Make the image pipeline emit 4 sizes",
                update: "I will add a resize stage after the decode stage. Then I test each size.",
                counts: AgentProgress.Counts(turns: 1, toolCalls: 12, filesEdited: 0, commands: 3, errors: 0),
                context: AgentProgress.ContextUse(tokens: 23_900, limit: 128_000))
        case "db-migration":
            agent.record.harness = "codex"
            agent.record.model = "gpt-5.5-codex"
            agent.record.progress = AgentProgress(
                goal: "Move the orders table to the new schema",
                plan: plan(["Write the new schema", "Backfill the rows", "Switch the reads", "Drop the old table", "Run checks"], done: 1),
                step: AgentProgress.Step(text: "mcp__postgres__query", sinceMs: ago(3 * 60)),
                counts: AgentProgress.Counts(turns: 2, toolCalls: 88, filesEdited: 6, commands: 14, errors: 2),
                files: ["migrations/0042_orders.sql", "Sources/DB/Orders.swift"],
                check: AgentProgress.Check(command: "swift test --filter Migration", status: .running, atMs: ago(50)),
                context: AgentProgress.ContextUse(tokens: 151_000, limit: 272_000))
        case "ci-cache":
            // A plain process: no transcript, no plan. The card shows the activity and the place only.
            agent.record.harness = "process"
            agent.record.harnessVersion = nil
            agent.record.model = nil
            agent.record.effort = nil
            agent.record.title = ""
            agent.record.activity = "./scripts/ci.sh --cache"
            agent.record.tokens = nil
            agent.record.costUSD = nil
            agent.record.pid = 51_220
        case "rate-limits":
            agent.record.progress = AgentProgress(
                goal: "Add a token bucket rate limit to the public API",
                plan: plan(["Design the bucket", "Write the middleware", "Add 14 tests", "Update the docs"], done: 4),
                update: "Added the token bucket and 14 tests. All tests pass.",
                counts: AgentProgress.Counts(turns: 6, toolCalls: 132, filesEdited: 7, commands: 21, errors: 0),
                files: ["Sources/API/RateLimit.swift", "Tests/APITests/RateLimitTests.swift"],
                check: AgentProgress.Check(command: "swift test", status: .passed, atMs: ago(3 * 60 + 20), exitCode: 0),
                context: AgentProgress.ContextUse(tokens: 118_000, limit: 200_000))
        case "checkout-flow":
            agent.record.progress = AgentProgress(
                goal: "Build the new checkout flow",
                plan: plan(["Sketch the steps", "Build the cart page", "Build the pay page", "End-to-end test"], done: 2),
                check: AgentProgress.Check(command: "npm test", status: .failed, atMs: ago(10 * 60), exitCode: 1),
                context: AgentProgress.ContextUse(tokens: 172_000, limit: 200_000))
        case "schema-check":
            agent.record.harness = "gemini-cli"
            agent.record.model = "gemini-3-pro"
        case "nightly-bench":
            agent.record.harness = "omp"
        case "payments-refactor":
            agent.record.harness = "pi"
        case "load-test":
            agent.record.harness = "antigravity"
        case "log-parser":
            agent.record.harness = "opencode"
        case "dep-updates":
            agent.record.harness = "aider"
        case "onboarding-copy":
            agent.record.harness = "grok"
        default:
            break
        }
        return agent
    }

    private static func plan(_ texts: [String], done: Int) -> AgentProgress.Plan {
        let items = texts.enumerated().map { index, text in
            AgentProgress.PlanItem(text: text, status: index < done ? .done : index == done ? .active : .pending)
        }
        return AgentProgress.Plan(items: items, done: done, total: texts.count, source: "todo")
    }
}
