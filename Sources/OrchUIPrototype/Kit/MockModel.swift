// The data of the mockups: a mirror of the planned `AgentRecord.progress` and invented agents.
// Each name, path and text is synthetic.
import OrchCore

/// The result of the last build or test run of an agent.
public nonisolated enum CheckResult: String, Sendable {
    case running, passed, failed
}

/// The last check of an agent: "tests passed 4m ago".
public nonisolated struct CheckSketch: Sendable {
    /// The kind of check, for example "tests" or "build".
    public var kind: String
    public var result: CheckResult
    public var ageSeconds: Int64
    /// The short detail, for example "212 passed" or "3 failed".
    public var detail: String?
}

/// One plan item.
public nonisolated struct PlanItemSketch: Sendable, Identifiable {
    public var id: Int
    public var text: String
    public var done: Bool
    public var isCurrent: Bool = false
}

/// One milestone of the timeline of the Progress tab.
public nonisolated struct MilestoneSketch: Sendable, Identifiable {
    public var id: Int
    /// The kind sets the symbol: "prompt", "plan", "edit", "check-pass", "check-fail", "ask", "done".
    public var kind: String
    public var text: String
    public var clock: String
}

/// The mirror of the planned `AgentRecord.progress`.
public nonisolated struct ProgressSketch: Sendable {
    public var goal: String?
    public var request: String?
    public var plan: [PlanItemSketch] = []
    public var step: String?
    public var stepAgeSeconds: Int64?
    /// The last sentence of the agent.
    public var update: String?
    public var toolCalls: Int = 0
    public var filesTouched: [String] = []
    public var check: CheckSketch?
    public var contextTokens: Int64?
    public var contextLimit: Int64?
    public var milestones: [MilestoneSketch] = []

    public var planDone: Int { plan.filter(\.done).count }
    public var planTotal: Int { plan.count }
}

/// The harness of an agent, with its short label for the card chip.
public nonisolated enum HarnessSketch: String, Sendable, CaseIterable {
    case claudeCode, hermes, codex, gemini, grok, omp, pi, agy, process

    /// The chip label: 2 or 3 capitals, so each chip has nearly the same width. No brand mark.
    public var chip: String {
        switch self {
        case .claudeCode: return "CC"
        case .hermes: return "HER"
        case .codex: return "CDX"
        case .gemini: return "GEM"
        case .grok: return "GRK"
        case .omp: return "OMP"
        case .pi: return "PI"
        case .agy: return "AGY"
        case .process: return "PRC"
        }
    }

    /// The full name, for the tooltip, the inspector and VoiceOver.
    public var name: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .hermes: return "Hermes"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .grok: return "Grok"
        case .omp: return "omp"
        case .pi: return "pi"
        case .agy: return "agy"
        case .process: return "Process"
        }
    }

    /// The SF Symbol of the generic process harness. Each agent harness uses its text chip only.
    public var symbol: String? { self == .process ? "terminal" : nil }
}

/// One agent of a mockup.
public nonisolated struct MockAgent: Sendable, Identifiable {
    public var id: String { title }
    public var title: String
    public var harness: HarnessSketch
    public var state: AgentState
    public var substate: String?
    public var ageSeconds: Int64
    public var progress: ProgressSketch
    public var repo: String?
    public var branch: String?
    public var folder: String
    public var device: String = "laptop"
    /// The request of an attention card: the command, the question.
    public var request: String?
    public var isStale = false
    public var isUnread = false
    public var lowConfidence = false
}

/// The invented fleet of the mockups.
public nonisolated enum MockFleet {
    static func plan(_ items: [String], done: Int) -> [PlanItemSketch] {
        items.enumerated().map { PlanItemSketch(id: $0.offset, text: $0.element, done: $0.offset < done, isCurrent: $0.offset == done) }
    }

    public static let claudeWorking = MockAgent(
        title: "Rate limiter for the public API", harness: .claudeCode, state: .working, substate: "Bash", ageSeconds: 14 * 60,
        progress: ProgressSketch(
            goal: "Add a token bucket rate limiter to the public API, with tests.",
            request: "Add rate limits to /v2. Use a token bucket. Keep the old routes as they are.",
            plan: plan(
                [
                    "Read the router and the middleware chain", "Write the TokenBucket type", "Add the middleware to /v2",
                    "Write the unit tests", "Run the full test suite", "Update the API docs", "Write the change summary",
                ], done: 4),
            step: "Run the full test suite", stepAgeSeconds: 95,
            update: "The bucket works. I now run the full suite to check the old routes.",
            toolCalls: 48,
            filesTouched: [
                "Sources/API/RateLimit/TokenBucket.swift", "Sources/API/Middleware.swift", "Tests/APITests/TokenBucketTests.swift",
                "Sources/API/Router.swift",
            ],
            check: CheckSketch(kind: "tests", result: .running, ageSeconds: 95, detail: "swift test"),
            contextTokens: 82_000, contextLimit: 200_000,
            milestones: [
                MilestoneSketch(id: 0, kind: "prompt", text: "Request: add rate limits to /v2", clock: "16:18"),
                MilestoneSketch(id: 1, kind: "plan", text: "Plan with 7 steps", clock: "16:19"),
                MilestoneSketch(id: 2, kind: "edit", text: "TokenBucket.swift created", clock: "16:22"),
                MilestoneSketch(id: 3, kind: "check-fail", text: "Tests failed: 2 of 14", clock: "16:25"),
                MilestoneSketch(id: 4, kind: "edit", text: "Refill math fixed in TokenBucket.swift", clock: "16:27"),
                MilestoneSketch(id: 5, kind: "check-pass", text: "Unit tests passed: 14 of 14", clock: "16:28"),
                MilestoneSketch(id: 6, kind: "edit", text: "Middleware added to /v2", clock: "16:29"),
                MilestoneSketch(id: 7, kind: "check-run", text: "Full suite started", clock: "16:30"),
            ]),
        repo: "shop-api", branch: "lane/rate-limits", folder: "shop-api")

    public static let hermesWorking = MockAgent(
        title: "Weekly metrics digest", harness: .hermes, state: .working, substate: "browse", ageSeconds: 6 * 60,
        progress: ProgressSketch(
            goal: "Collect the weekly product metrics and write the digest.",
            plan: plan(["Pull the dashboard numbers", "Compare with last week", "Draft the digest", "Send for review"], done: 1),
            step: "Compare with last week", stepAgeSeconds: 40,
            update: "Signups rose 12%. Churn is flat.",
            toolCalls: 17, filesTouched: ["notes/digest-week-49.md"], check: nil, contextTokens: 31_000, contextLimit: 128_000),
        repo: nil, branch: nil, folder: "notes", device: "vps")

    public static let processNoPlan = MockAgent(
        title: "nightly-import.sh", harness: .process, state: .working, substate: "running", ageSeconds: 38 * 60,
        progress: ProgressSketch(
            step: "Import batch 14 of the orders table", stepAgeSeconds: 120,
            update: "batch 13: 48,210 rows, 0 errors", toolCalls: 0, filesTouched: [], check: nil),
        repo: "data-pipe", branch: "main", folder: "data-pipe", device: "worker")

    public static let needsPermission = MockAgent(
        title: "Login flow fix", harness: .claudeCode, state: .needsInput, substate: "permission", ageSeconds: 4 * 60,
        progress: ProgressSketch(
            plan: plan(["Find the bug", "Fix the session store", "Add a regression test", "Run the tests"], done: 2),
            step: "Add a regression test", stepAgeSeconds: 4 * 60,
            check: CheckSketch(kind: "tests", result: .failed, ageSeconds: 6 * 60, detail: "1 failed"),
            contextTokens: 120_000, contextLimit: 200_000),
        repo: "shop-api", branch: "lane/auth-fixes", folder: "shop-api", request: "Bash: git push origin lane/auth-fixes")

    public static let needsQuestion = MockAgent(
        title: "Test database choice", harness: .codex, state: .needsInput, substate: "question", ageSeconds: 12 * 60,
        progress: ProgressSketch(
            plan: plan(["Read the test setup", "Pick the database", "Write the fixtures"], done: 1),
            step: "Pick the database", stepAgeSeconds: 12 * 60, contextTokens: 41_000, contextLimit: 272_000),
        repo: "shop-api", branch: "lane/api-tests", folder: "shop-api",
        request: "Which database do the tests use: SQLite or Postgres?")

    public static let failed = MockAgent(
        title: "Checkout page redesign", harness: .gemini, state: .failed, substate: "API error", ageSeconds: 9 * 60,
        progress: ProgressSketch(
            plan: plan(["Audit the page", "New layout", "Port the styles", "Visual check", "Summary"], done: 3),
            step: "Visual check", stepAgeSeconds: 9 * 60,
            update: "API error 529: the service is overloaded. 3 retries failed.",
            check: CheckSketch(kind: "build", result: .passed, ageSeconds: 11 * 60, detail: nil),
            contextTokens: 400_000, contextLimit: 1_000_000),
        repo: "web-app", branch: "feature/checkout", folder: "web-app")

    public static let suspect = MockAgent(
        title: "Search index rebuild", harness: .claudeCode, state: .suspect, substate: "Loop?", ageSeconds: 21 * 60,
        progress: ProgressSketch(
            plan: plan(["Profile the indexer", "Batch the writes", "Benchmark"], done: 1),
            step: "Batch the writes", stepAgeSeconds: 21 * 60, update: "Edit Indexer.swift: the same edit 6 times in 21 minutes",
            check: CheckSketch(kind: "build", result: .failed, ageSeconds: 3 * 60, detail: "same error 6 times"),
            contextTokens: 176_000, contextLimit: 200_000),
        repo: "shop-api", branch: "lane/search-index", folder: "shop-api", device: "worker")

    public static let ready = MockAgent(
        title: "Image resize pipeline", harness: .grok, state: .ready, substate: nil, ageSeconds: 22 * 60,
        progress: ProgressSketch(
            plan: plan(["Sizes", "Pipeline", "Cache headers", "Tests"], done: 4),
            update: "Added 4 sizes and the cache headers. All 31 tests pass.",
            check: CheckSketch(kind: "tests", result: .passed, ageSeconds: 23 * 60, detail: "31 passed"),
            contextTokens: 64_000, contextLimit: 200_000),
        repo: "web-app", branch: "perf/images", folder: "web-app", isUnread: true)

    public static let readyNoPlan = MockAgent(
        title: "Release notes 2.4", harness: .pi, state: .ready, substate: "asks", ageSeconds: 31 * 60,
        progress: ProgressSketch(update: "Do you want the short text or the long text?", contextTokens: 22_000, contextLimit: 128_000),
        repo: "docs-site", branch: "main", folder: "docs-site", isUnread: true)

    public static let staleWorking = MockAgent(
        title: "Payments refactor", harness: .omp, state: .working, substate: "Edit", ageSeconds: 12 * 60,
        progress: ProgressSketch(
            plan: plan(["Split the service", "Move the webhooks", "Tests", "Docs", "Summary", "Review"], done: 2),
            step: "Move the webhooks", stepAgeSeconds: 8 * 60, contextTokens: 90_000, contextLimit: 200_000),
        repo: "shop-api", branch: "lane/payments", folder: "shop-api", device: "worker", isStale: true)

    public static let idle: [MockAgent] = [
        MockAgent(
            title: "Log parser", harness: .claudeCode, state: .idle, substate: nil, ageSeconds: 2 * 3_600, progress: ProgressSketch(),
            repo: "infra-tools", branch: "lane/log-parser", folder: "infra-tools"),
        MockAgent(
            title: "Flaky test hunt", harness: .codex, state: .idle, substate: nil, ageSeconds: 5 * 3_600, progress: ProgressSketch(),
            repo: "shop-api", branch: "main", folder: "shop-api"),
        MockAgent(
            title: "Onboarding copy", harness: .agy, state: .idle, substate: nil, ageSeconds: 9 * 3_600, progress: ProgressSketch(),
            repo: "web-app", branch: "copy/onboarding", folder: "web-app"),
    ]

    /// The fleet of the main mockups: 2 attention, 1 suspect, 4 active, idle and dormant rows.
    public static let attention: [MockAgent] = [needsPermission, needsQuestion, failed, suspect]
    public static let active: [MockAgent] = [claudeWorking, hermesWorking, processNoPlan, staleWorking, ready, readyNoPlan]
}
