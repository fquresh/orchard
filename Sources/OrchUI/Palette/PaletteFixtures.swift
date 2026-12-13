// Synthetic data for the palette: tests, snapshots and the timing check use it.
// Each name is invented. The generator is deterministic, so a test and a picture repeat.
import Foundation

/// Synthetic agents for the palette.
public nonisolated enum PaletteFixtures {
    private static let titles = [
        "Fix flaky auth tests", "Migrate billing to v2", "Refactor the daemon link", "Add retry to uploads",
        "Speed up the card grid", "Write the release notes", "Clean the fixture folder", "Port the parser to Swift 6",
        "Review the queue worker", "Tune the build cache", "Draft the setup guide", "Trace the slow query",
    ]
    private static let goals = [
        "Make the auth test suite pass 20 times in a row on the worker", "Move each invoice call to the v2 API with no downtime",
        "Split the link layer so the app can reconnect in under a second", "Retry a failed upload three times with backoff",
        "Hold 120 frames each second with 200 agents on the screen", "Collect the merged pull requests of the week",
    ]
    private static let repos = ["auth-service", "billing-api", "orchard", "api-tests", "notes", "infra", "web-client"]
    private static let branches = ["main", "fix/flaky-auth", "feature/billing-v2", "refactor/link", "chore/cache", "docs/setup"]
    private static let harnesses = ["Claude Code", "Codex", "Gemini CLI", "Hermes", "Grok", "omp", "pi", "agy"]
    private static let devices = ["laptop", "worker", "desktop", "vps"]
    private static let states: [PaletteState] = [
        .needsYou, .working, .working, .ready, .failed, .working, .idle, .suspect, .ended, .working,
    ]

    /// `count` agents. The first agents need attention, as the app sorts them.
    public static func agents(count: Int) -> [PaletteAgent] {
        let made = (0..<count).map { number in
            PaletteAgent(
                id: "agent-\(number)",
                title: "\(titles[number % titles.count]) \(number / titles.count + 1)",
                goal: goals[number % goals.count],
                repo: repos[(number * 3) % repos.count],
                branch: branches[(number * 5) % branches.count],
                harness: harnesses[number % harnesses.count],
                device: devices[(number / 2) % devices.count],
                state: states[(number * 7) % states.count])
        }
        // An explicit tie-break on the number keeps the order the same on each run.
        return made.enumerated().sorted { (rank($0.element.state), $0.offset) < (rank($1.element.state), $1.offset) }
            .map(\.element)
    }

    /// The agents of a small fleet, for pictures.
    public static let small: [PaletteAgent] = [
        PaletteAgent(
            id: "a1", title: "Fix flaky auth tests", goal: "Make the auth suite pass 20 runs in a row", repo: "auth-service",
            branch: "fix/flaky-auth", harness: "Claude Code", device: "worker", state: .needsYou),
        PaletteAgent(
            id: "a2", title: "Migrate billing to v2", goal: "Move each invoice call to the v2 API", repo: "billing-api",
            branch: "feature/billing-v2", harness: "Codex", device: "worker", state: .working),
        PaletteAgent(
            id: "a3", title: "Port the parser to Swift 6", goal: "Strict concurrency with zero warnings", repo: "orchard",
            branch: "main", harness: "Claude Code", device: "laptop", state: .failed),
        PaletteAgent(
            id: "a4", title: "Draft the setup guide", goal: "Write docs/SETUP.md for a new Mac", repo: "orchard",
            branch: "docs/setup", harness: "Gemini CLI", device: "laptop", state: .ready),
        PaletteAgent(
            id: "a5", title: "Nightly batch import", goal: nil, repo: nil, branch: nil, harness: "Process", device: "vps",
            state: .working),
        PaletteAgent(
            id: "a6", title: "Tune the build cache", goal: "Cut the clean build from 4 minutes to 2", repo: "infra",
            branch: "chore/cache", harness: "Hermes", device: "desktop", state: .idle),
    ]

    private static func rank(_ state: PaletteState) -> Int {
        switch state {
        case .needsYou: return 0
        case .failed: return 1
        case .suspect: return 2
        case .working: return 3
        case .ready: return 4
        case .idle: return 5
        case .ended: return 6
        case .unknown: return 7
        }
    }
}
