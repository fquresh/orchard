import OrchCore

/// What the engine remembers about one agent between two observations.
///
/// Guarantees: the memory has a fixed limit (`AttentionThresholds.maxTrackedCalls` calls) and holds no
/// text of the agent except the labels of those calls.
struct AttentionMemory: Sendable, Equatable {
    struct StoredCall: Sendable, Equatable {
        var id: String
        var atMs: Int64
        var signature: String
        var label: String
    }

    /// The change of this token starts a new turn: the call window and the "Not Stuck" marks reset.
    struct TurnToken: Sendable, Equatable {
        var turns: Int?
        var turnStartedMs: Int64?
        var lastPromptMs: Int64?
    }

    /// The time at which the engine first saw the agent in `working` in this run of `working`.
    var workingSeenMs: Int64?
    /// The last CPU counter, or `nil` when the source gives none.
    var cpuMs: Int64?
    /// The time of the last change of the CPU counter, or of its first sample. `nil` when the counter is not known.
    var cpuFlatSinceMs: Int64?
    /// The recent tool calls, oldest first.
    var calls: [StoredCall] = []
    /// The token of the current turn.
    var turn: TurnToken?
    /// The hash of the end of the terminal text.
    var tailFingerprint: UInt64?
    /// The time at which the terminal text got its current hash.
    var tailSinceMs: Int64?
    /// The heuristic ids that the user turned off with "Not Stuck" until the turn ends.
    var suppressed: Set<String> = []
    /// The user flags of the last observation.
    var flags = AgentFlags()

    /// Takes one observation at `nowMs`.
    mutating func observe(_ observation: AttentionObservation, nowMs: Int64) {
        let record = observation.record
        flags = record.flags

        let token = TurnToken(
            turns: record.progress?.counts?.turns, turnStartedMs: record.turnStartedMs,
            lastPromptMs: record.progress?.milestones?.last { $0.kind == .prompt }?.atMs)
        if let previous = turn, previous != token {
            calls = []
            suppressed = []
        }
        turn = token

        if record.state == .working {
            if workingSeenMs == nil { workingSeenMs = nowMs }
        } else {
            workingSeenMs = nil
        }

        if let cpu = observation.cpuMs {
            // The flat time keeps its start only when the counter did not move since the last sample.
            if cpuMs != cpu || cpuFlatSinceMs == nil { cpuFlatSinceMs = nowMs }
            cpuMs = cpu
        } else {
            cpuMs = nil
            cpuFlatSinceMs = nil
        }

        var seen = Set(calls.map(\.id))
        for sample in observation.toolCalls where !sample.isLoopExempt && !seen.contains(sample.id) {
            seen.insert(sample.id)
            calls.append(StoredCall(id: sample.id, atMs: sample.atMs ?? nowMs, signature: sample.signature, label: sample.label))
        }
        let cutoff = nowMs - AttentionThresholds.loopWindowMs
        calls.removeAll { $0.atMs < cutoff }
        if calls.count > AttentionThresholds.maxTrackedCalls {
            calls.removeFirst(calls.count - AttentionThresholds.maxTrackedCalls)
        }

        if let tail = observation.terminalTail {
            let fingerprint = FNV.hash(String(tail.suffix(AttentionThresholds.maxTailCharacters)))
            if fingerprint != tailFingerprint {
                tailFingerprint = fingerprint
                tailSinceMs = nowMs
            }
        } else {
            tailFingerprint = nil
            tailSinceMs = nil
        }
    }
}
