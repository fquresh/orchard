import OrchCore

/// The result of one heuristic: what the engine opens as an item.
struct AttentionFinding: Sendable, Equatable {
    var kind: AttentionReason
    var substate: AgentSubstate?
    /// The heuristic id, or `nil` for a request or a failure.
    var rule: String?
    var confidence: Confidence
    var reason: String
}

/// The 4 heuristics of version 1: stall, loop, hidden prompt of a child process, false done.
///
/// Guarantees:
/// - Each function is pure and total. It reads the observation, the memory and the time that the caller gives.
/// - A heuristic never fires for an agent that waits for the user.
/// - Each result carries a confidence and one line of evidence.
enum AttentionHeuristics {
    /// The heuristic ids. They show in `AttentionItem.rule`.
    enum Rule {
        static let stall = "stall"
        static let loop = "loop"
        static let prompt = "prompt"
        static let falseDone = "false_done"
    }

    // MARK: Stall (H6, H18)

    /// An agent in `working` with no event and no CPU for `AttentionThresholds.stallMs`.
    /// The confidence is `high` when the CPU counter is known and flat: two independent signals.
    /// It is `medium` when only the silence of events is known.
    static func stall(_ observation: AttentionObservation, memory: AttentionMemory, nowMs: Int64) -> AttentionFinding? {
        let record = observation.record
        guard record.state == .working, !waitsForOutside(record.substate) else { return nil }
        let base = record.lastEventMs ?? record.sinceMs ?? memory.workingSeenMs ?? nowMs
        let cpuKnown = memory.cpuFlatSinceMs != nil
        let silentSince = max(base, memory.cpuFlatSinceMs ?? base)
        let silentMs = nowMs - silentSince
        guard silentMs >= AttentionThresholds.stallMs else { return nil }
        let minutes = silentMs / 60_000
        let confidence: Confidence = cpuKnown ? .high : .medium
        let evidence = cpuKnown ? "no event and no CPU for \(minutes) min" : "no event for \(minutes) min"
        return AttentionFinding(
            kind: .suspect, substate: .stall, rule: Rule.stall, confidence: confidence,
            reason: (confidence == .high ? "Stalled: " : "Stalled? ") + evidence)
    }

    // MARK: Loop (H4)

    /// The same tool call with the same input `AttentionThresholds.loopRepeats` times in
    /// `AttentionThresholds.loopWindowMs`. The same failed check or error milestone counts the same way.
    /// The window starts again at each prompt of the user.
    static func loop(_ observation: AttentionObservation, memory: AttentionMemory, nowMs: Int64) -> AttentionFinding? {
        let record = observation.record
        guard record.state == .working, !waitsForOutside(record.substate) else { return nil }
        let cutoff = nowMs - AttentionThresholds.loopWindowMs
        var best: (count: Int, label: String)?

        var groups: [String: (count: Int, label: String)] = [:]
        for call in memory.calls where call.atMs >= cutoff {
            let entry = groups[call.signature] ?? (0, call.label)
            groups[call.signature] = (entry.count + 1, entry.label)
        }
        for group in groups.values where group.count > (best?.count ?? 0) { best = group }

        let milestoneHit = repeatedMilestone(record.progress?.milestones ?? [], cutoff: cutoff)
        if let milestoneHit, milestoneHit.count > (best?.count ?? 0) { best = milestoneHit }

        guard let best, best.count >= AttentionThresholds.loopRepeats else { return nil }
        let confidence: Confidence = best.count >= AttentionThresholds.loopHighRepeats ? .high : .medium
        let minutes = AttentionThresholds.loopWindowMs / 60_000
        let evidence = "`\(best.label)` \(best.count)x in \(minutes) min, same input"
        return AttentionFinding(
            kind: .suspect, substate: .loop, rule: Rule.loop, confidence: confidence,
            reason: (confidence == .high ? "Loop: " : "Loop? ") + evidence)
    }

    /// The most repeated check failure or error among the milestones after the last prompt and not before `cutoff`.
    private static func repeatedMilestone(_ milestones: [AgentProgress.Milestone], cutoff: Int64) -> (count: Int, label: String)? {
        let lastPrompt = milestones.lastIndex { $0.kind == .prompt }
        let recent = milestones.suffix(from: lastPrompt.map { $0 + 1 } ?? milestones.startIndex)
        var groups: [String: (count: Int, label: String)] = [:]
        for milestone in recent where milestone.kind == .checkFailed || milestone.kind == .error {
            guard let at = milestone.atMs, at >= cutoff else { continue }
            let key = milestone.kind.wireValue + "\u{0}" + milestone.text
            let entry = groups[key] ?? (0, ProgressText.cut(milestone.text, maxCharacters: AttentionThresholds.callLabelCharacters))
            groups[key] = (entry.count + 1, entry.label)
        }
        return groups.values.max { $0.count < $1.count }
    }

    // MARK: Hidden prompt of a child process (H1)

    /// The end of the terminal text is a password or stdin prompt, the agent is in `working`, and neither the text
    /// nor the CPU counter moved for `AttentionThresholds.promptQuietMs`.
    /// The confidence is `high` for a program of `AttentionThresholds.trustedPromptPrograms`, else `medium`.
    static func hiddenPrompt(_ observation: AttentionObservation, memory: AttentionMemory, nowMs: Int64) -> AttentionFinding? {
        guard observation.record.state == .working, let tail = observation.terminalTail,
            let match = PromptRules.classify(tail), let since = memory.tailSinceMs
        else { return nil }
        let quietSince = max(since, memory.cpuFlatSinceMs ?? since)
        guard nowMs - quietSince >= AttentionThresholds.promptQuietMs else { return nil }
        let program = observation.childProcess.map { ProgressText.oneLine($0) }.flatMap { $0.isEmpty ? nil : $0 }
        let trusted = program.map { AttentionThresholds.trustedPromptPrograms.contains(basename($0).lowercased()) } ?? false
        let line = ProgressText.cut(match.line, maxCharacters: AttentionThresholds.callLabelCharacters)
        let who = program.map { "`\(basename($0))` asks: " } ?? "A child process asks: "
        return AttentionFinding(
            kind: match.kind == .password ? .password : .stdin, substate: match.kind == .password ? .password : .stdin,
            rule: Rule.prompt, confidence: trusted ? .high : .medium, reason: who + line)
    }

    // MARK: False done (H11)

    /// The turn ended (`ready`), and the last check failed, or the worktree has uncommitted changes and the agent
    /// made no commit in the turn. One signal gives `medium`. Both signals give `high`.
    static func falseDone(_ observation: AttentionObservation, nowMs: Int64) -> AttentionFinding? {
        let record = observation.record
        guard record.state == .ready, record.substate != .interrupted, record.substate != .asks else { return nil }

        var facts: [String] = []
        if let check = record.progress?.check, check.status == .failed {
            let code = check.exitCode.map { " (exit \($0))" } ?? ""
            facts.append("last check failed: `\(ProgressText.cut(check.command, maxCharacters: AttentionThresholds.callLabelCharacters))`\(code)")
        }
        if let worktree = observation.worktree {
            let changed = worktree.staged + worktree.unstaged + worktree.untracked
            if changed > 0 && !committedThisTurn(record, worktree: worktree) {
                facts.append("\(changed) changed \(changed == 1 ? "file" : "files") and no commit")
            }
        }
        guard !facts.isEmpty else { return nil }
        return AttentionFinding(
            kind: .suspect, substate: .falseDone, rule: Rule.falseDone, confidence: facts.count >= 2 ? .high : .medium,
            reason: "Done? " + facts.joined(separator: "; "))
    }

    /// `true` when the agent made a commit since the turn started.
    static func committedThisTurn(_ record: AgentRecord, worktree: WorktreeRecord?) -> Bool {
        let milestones = record.progress?.milestones ?? []
        let turnStart = record.turnStartedMs ?? milestones.last { $0.kind == .prompt }?.atMs
        guard let turnStart else { return milestones.contains { $0.kind == .commit } }
        if milestones.contains(where: { $0.kind == .commit && ($0.atMs ?? Int64.max) >= turnStart }) { return true }
        if let commitMs = worktree?.lastCommit?.tsMs, commitMs >= turnStart { return true }
        return false
    }

    // MARK: Helpers

    /// `true` for a substate where the agent waits for a usage limit or a scheduled run, not for a fault.
    static func waitsForOutside(_ substate: AgentSubstate?) -> Bool {
        substate == .limitWait || substate == .scheduled
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
