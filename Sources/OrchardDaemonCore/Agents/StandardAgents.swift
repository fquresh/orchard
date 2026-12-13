import OrchCore

/// The agent adapters that `orchard` runs next to the Claude Code adapter.
public enum StandardAgents {
    /// The adapters for a home folder and an environment. Each one costs one `stat` per refresh
    /// when its harness is not installed. One process scan serves each of them.
    /// An environment with no absolute `HOME` gives no adapter.
    /// - Parameters:
    ///   - environment: the environment of the daemon. `HOME`, `CODEX_HOME` and `GROK_HOME` move the stores.
    ///   - lister: the process table reader; `nil` turns the process scan off.
    public static func adapters(
        environment: [String: String], lister: (any ProcessLister)?, clock: any DaemonClock
    ) -> [any AgentAdapter] {
        // With no home folder the daemon runs in a test or a sandbox: it reads no store of another agent.
        guard let home = environment["HOME"], home.hasPrefix("/") else { return [] }
        let census = lister.map { AgentProcessCensus(lister: $0, clock: clock) }
        var adapters: [any AgentAdapter] = []
        if let census { adapters.append(ProcessAdapter(census: census)) }
        adapters.append(HermesAdapter(home: home, census: census, clock: clock))
        adapters.append(SessionLogAdapter(format: PiSessionFormat(flavor: .omp, home: home), census: census, clock: clock))
        adapters.append(SessionLogAdapter(format: PiSessionFormat(flavor: .pi, home: home), census: census, clock: clock))
        adapters.append(
            SessionLogAdapter(format: GrokSessionFormat(grokHome: environment["GROK_HOME"] ?? home + "/.grok"), census: census, clock: clock))
        adapters.append(SessionLogAdapter(format: AntigravitySessionFormat(home: home), census: census, clock: clock))
        adapters.append(
            SessionLogAdapter(
                format: CodexSessionFormat(codexHome: environment["CODEX_HOME"] ?? home + "/.codex"), census: census, clock: clock))
        adapters.append(SessionLogAdapter(format: GeminiSessionFormat(home: home), census: census, clock: clock))
        return adapters
    }

    /// The process table reader of this platform, or `nil` where none exists.
    public static var systemLister: (any ProcessLister)? {
        #if canImport(Darwin)
        return SystemProcessLister()
        #else
        return nil
        #endif
    }
}
