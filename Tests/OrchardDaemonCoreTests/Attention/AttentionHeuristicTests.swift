import OrchCore
import Testing

@testable import OrchardDaemonCore

/// Each heuristic fires at its threshold and does not fire just below it.
@Suite("Attention heuristics")
struct AttentionHeuristicTests {
    // MARK: Constants

    @Test("each threshold has the documented value")
    func thresholds() {
        #expect(AttentionThresholds.stallMs == 10 * 60_000)
        #expect(AttentionThresholds.loopRepeats == 5)
        #expect(AttentionThresholds.loopHighRepeats == 8)
        #expect(AttentionThresholds.loopWindowMs == 15 * 60_000)
        #expect(AttentionThresholds.promptQuietMs == 20_000)
        #expect(AttentionThresholds.maxBlockedSnoozeMs == 24 * 60 * 60_000)
        #expect(AttentionThresholds.maxTrackedCalls >= AttentionThresholds.loopHighRepeats)
    }

    // MARK: Stall

    @Test("stall: no event and flat CPU for 10 min opens a high stall item, and 1 ms less does not")
    func stallFires() {
        let engine = Rig()
        let start = attentionT0
        let first = attentionObservation(sinceMs: start, lastEventMs: start, cpuMs: 500)
        #expect(engine.evaluate([first], nowMs: start).isEmpty)
        #expect(engine.evaluate([first], nowMs: start + AttentionThresholds.stallMs - 1).isEmpty)
        let changes = engine.evaluate([first], nowMs: start + AttentionThresholds.stallMs)
        #expect(summary(changes) == ["opened suspect"])
        let item = changes[0].item
        #expect(item.substate == .stall)
        #expect(item.rule == "stall")
        #expect(item.confidence == .high)
        #expect(item.priority == .broken)
        #expect(item.reason == "Stalled: no event and no CPU for 10 min")
    }

    @Test("stall: a CPU counter that moves keeps the agent alive")
    func stallCpuMoves() {
        let engine = Rig()
        let start = attentionT0
        var cpu: Int64 = 500
        for minute in 0...12 {
            let now = start + Int64(minute) * attentionMinute
            cpu += 40
            let obs = attentionObservation(sinceMs: start, lastEventMs: start, cpuMs: cpu)
            #expect(engine.evaluate([obs], nowMs: now).isEmpty)
        }
        #expect(engine.items.isEmpty)
    }

    @Test("stall: a new event resets the silence")
    func stallNewEvent() {
        let engine = Rig()
        let start = attentionT0
        _ = engine.evaluate([attentionObservation(lastEventMs: start, cpuMs: 1)], nowMs: start)
        let late = start + AttentionThresholds.stallMs
        let obs = attentionObservation(lastEventMs: late - 1_000, cpuMs: 1)
        #expect(engine.evaluate([obs], nowMs: late).isEmpty)
    }

    @Test("stall: with no CPU source the item has medium confidence and a question mark")
    func stallWithoutCpu() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(sinceMs: start, lastEventMs: start)
        let changes = engine.evaluate([obs], nowMs: start + AttentionThresholds.stallMs)
        let item = changes.first?.item
        #expect(item?.confidence == .medium)
        #expect(item?.priority == .review)
        #expect(item?.reason == "Stalled? no event for 10 min")
    }

    @Test("stall: a usage limit wait, a scheduled run and each other state never stall")
    func stallExclusions() {
        let start = attentionT0
        let late = start + 3 * AttentionThresholds.stallMs
        for (state, substate) in [
            (AgentState.working, AgentSubstate.limitWait), (.working, .scheduled), (.idle, nil), (.ready, nil),
            (.unknown, nil), (.ended, nil),
        ] as [(AgentState, AgentSubstate?)] {
            let engine = Rig()
            let obs = attentionObservation(state: state, substate: substate, sinceMs: start, lastEventMs: start)
            #expect(engine.evaluate([obs], nowMs: late).isEmpty, "\(state) \(String(describing: substate))")
        }
    }

    @Test("stall: with no event time the engine counts from the start of the working state")
    func stallWithoutEventTime() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation()
        #expect(engine.evaluate([obs], nowMs: start).isEmpty)
        #expect(engine.evaluate([obs], nowMs: start + AttentionThresholds.stallMs - 1).isEmpty)
        #expect(summary(engine.evaluate([obs], nowMs: start + AttentionThresholds.stallMs)) == ["opened suspect"])
    }

    // MARK: Loop

    private func calls(_ count: Int, command: String = "swift test", from first: Int = 0, at start: Int64, every: Int64 = 60_000)
        -> [ToolCallSample]
    {
        (0..<count).map { shellCall("call-\(first + $0)", command, at: start + Int64($0) * every) }
    }

    @Test("loop: the same call 5 times in 15 min opens a medium loop item")
    func loopFires() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(lastEventMs: start + 4 * attentionMinute, calls: calls(5, at: start))
        let changes = engine.evaluate([obs], nowMs: start + 5 * attentionMinute)
        #expect(summary(changes) == ["opened suspect"])
        let item = changes[0].item
        #expect(item.substate == .loop)
        #expect(item.rule == "loop")
        #expect(item.confidence == .medium)
        #expect(item.priority == .review)
        #expect(item.reason == "Loop? `swift test` 5x in 15 min, same input")
    }

    @Test("loop: 4 equal calls do not open an item")
    func loopBelowThreshold() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(lastEventMs: start + 4 * attentionMinute, calls: calls(4, at: start))
        #expect(engine.evaluate([obs], nowMs: start + 5 * attentionMinute).isEmpty)
    }

    @Test("loop: 8 equal calls give high confidence, and the item updates in place")
    func loopHigh() {
        let engine = Rig()
        let start = attentionT0
        let lastEvent = start + 10 * attentionMinute
        _ = engine.evaluate(
            [attentionObservation(lastEventMs: lastEvent, calls: calls(5, at: start))], nowMs: start + 5 * attentionMinute)
        let id = engine.item(for: "cc:a1")?.id
        let more = calls(3, from: 5, at: start + 5 * attentionMinute)
        let changes = engine.evaluate(
            [attentionObservation(lastEventMs: lastEvent, calls: more)], nowMs: start + 8 * attentionMinute)
        #expect(summary(changes) == ["updated suspect"])
        let item = changes[0].item
        #expect(item.id == id)
        #expect(item.confidence == .high)
        #expect(item.priority == .broken)
        #expect(item.revision == 1)
        #expect(item.reason.hasPrefix("Loop: "))
    }

    @Test("loop: equal calls with different inputs do not count together")
    func loopDifferentInput() {
        let engine = Rig()
        let start = attentionT0
        let list = (0..<8).map { shellCall("call-\($0)", "swift test --filter T\($0)", at: start + Int64($0) * attentionMinute) }
        let obs = attentionObservation(lastEventMs: start + 8 * attentionMinute, calls: list)
        #expect(engine.evaluate([obs], nowMs: start + 8 * attentionMinute).isEmpty)
    }

    @Test("loop: calls older than 15 min leave the window")
    func loopWindow() {
        let engine = Rig()
        let start = attentionT0
        // 5 calls over 4 min, but the first one is 15 min and 1 ms old at the time of the check.
        let list = calls(5, at: start, every: attentionMinute)
        let now = start + AttentionThresholds.loopWindowMs + 1
        let obs = attentionObservation(lastEventMs: now - 1_000, calls: list)
        #expect(engine.evaluate([obs], nowMs: now).isEmpty)
        // The same 5 calls at the edge of the window still count.
        let edge = Rig()
        let atEdge = start + AttentionThresholds.loopWindowMs
        let obs2 = attentionObservation(lastEventMs: atEdge - 1_000, calls: calls(5, at: start, every: 0))
        #expect(summary(edge.evaluate([obs2], nowMs: atEdge)) == ["opened suspect"])
    }

    @Test("loop: reads, searches and plan updates are exempt")
    func loopExemptTools() {
        let engine = Rig()
        let start = attentionT0
        var list: [ToolCallSample] = []
        for (index, name) in ["Read", "Grep", "Glob", "ToolSearch", "TodoWrite"].enumerated() {
            for n in 0..<6 {
                list.append(
                    ToolCallSample(id: "\(name)-\(n)", atMs: start + Int64(index * 6 + n) * 1_000, name: name, input: .object(["pattern": "x"])))
            }
        }
        let obs = attentionObservation(lastEventMs: start + 60_000, calls: list)
        #expect(engine.evaluate([obs], nowMs: start + 60_000).isEmpty)
    }

    @Test("loop: a call with a known ID counts once")
    func loopDuplicateIDs() {
        let engine = Rig()
        let start = attentionT0
        let batch = calls(3, at: start)
        for step in 0..<4 {
            let now = start + Int64(step + 3) * attentionMinute
            let obs = attentionObservation(lastEventMs: now, calls: batch)
            #expect(engine.evaluate([obs], nowMs: now).isEmpty)
        }
    }

    @Test("loop: a new prompt of the user starts a new window")
    func loopResetsAtPrompt() {
        let engine = Rig()
        let start = attentionT0
        let before = attentionObservation(lastEventMs: start, progress: progressWith(turns: 1), calls: calls(4, at: start, every: 1_000))
        _ = engine.evaluate([before], nowMs: start + 5_000)
        let after = attentionObservation(
            lastEventMs: start + 10_000, progress: progressWith(turns: 2),
            calls: [shellCall("call-new", "swift test", at: start + 10_000)])
        #expect(engine.evaluate([after], nowMs: start + 11_000).isEmpty)
        // The fifth call of the first turn would have opened an item. The new turn has 1 call, so nothing opens.
        #expect(engine.items.isEmpty)
    }

    @Test("loop: the same failed check 5 times in the milestones opens a loop item")
    func loopFromMilestones() {
        let engine = Rig()
        let start = attentionT0
        let failures = (0..<5).map {
            AgentProgress.Milestone(kind: .checkFailed, atMs: start + Int64($0) * attentionMinute, text: "swift test")
        }
        let prompt = AgentProgress.Milestone(kind: .prompt, atMs: start - 1_000, text: "Fix the login test")
        let obs = attentionObservation(
            lastEventMs: start + 5 * attentionMinute, progress: progressWith(milestones: [prompt] + failures))
        let changes = engine.evaluate([obs], nowMs: start + 5 * attentionMinute)
        #expect(changes.first?.item.rule == "loop")
        #expect(changes.first?.item.reason == "Loop? `swift test` 5x in 15 min, same input")
    }

    @Test("loop: failed checks before the last prompt do not count")
    func loopMilestonesBeforePrompt() {
        let engine = Rig()
        let start = attentionT0
        let failures = (0..<5).map {
            AgentProgress.Milestone(kind: .checkFailed, atMs: start + Int64($0) * 1_000, text: "swift test")
        }
        let prompt = AgentProgress.Milestone(kind: .prompt, atMs: start + 10_000, text: "Try again")
        let obs = attentionObservation(lastEventMs: start + 20_000, progress: progressWith(milestones: failures + [prompt]))
        #expect(engine.evaluate([obs], nowMs: start + 20_000).isEmpty)
    }

    @Test("loop: the signature ignores the order of the keys, and sees a different value")
    func signatures() {
        let a = ToolCallSample.signature(name: "Bash", input: .object(["command": "ls", "cwd": "/work"]))
        let b = ToolCallSample.signature(name: "Bash", input: .object(["cwd": "/work", "command": "ls"]))
        let c = ToolCallSample.signature(name: "Bash", input: .object(["command": "ls -a", "cwd": "/work"]))
        let d = ToolCallSample.signature(name: "Edit", input: .object(["command": "ls", "cwd": "/work"]))
        #expect(a == b)
        #expect(a != c)
        #expect(a != d)
    }

    // MARK: Hidden prompt

    @Test("prompt: Password: at the end of a quiet pane opens a blocked password item after 20 s")
    func promptFires() {
        let engine = Rig()
        let start = attentionT0
        let tail = "Building the project\nsudo: a password is required\nPassword:"
        let obs = attentionObservation(lastEventMs: start, tail: tail, child: "/usr/bin/sudo")
        #expect(engine.evaluate([obs], nowMs: start).isEmpty)
        #expect(engine.evaluate([obs], nowMs: start + AttentionThresholds.promptQuietMs - 1).isEmpty)
        let changes = engine.evaluate([obs], nowMs: start + AttentionThresholds.promptQuietMs)
        #expect(summary(changes) == ["opened password"])
        let item = changes[0].item
        #expect(item.substate == .password)
        #expect(item.priority == .blocked)
        #expect(item.confidence == .high)
        #expect(item.rule == "prompt")
        #expect(item.reason == "`sudo` asks: Password:")
        #expect(item.actions.first == .openTerminal)
    }

    @Test("prompt: a passphrase prompt of an unknown program has medium confidence")
    func promptMedium() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(
            lastEventMs: start, tail: "Enter passphrase for key '/home/dev/.ssh/id_demo':", child: "deploy-tool")
        _ = engine.evaluate([obs], nowMs: start)
        let changes = engine.evaluate([obs], nowMs: start + attentionMinute)
        #expect(changes.first?.item.confidence == .medium)
        #expect(changes.first?.item.kind == .password)
    }

    @Test("prompt: a yes or no prompt opens a stdin item")
    func promptStdin() {
        let engine = Rig()
        let start = attentionT0
        let obs = attentionObservation(lastEventMs: start, tail: "Overwrite the file? [y/N]", child: "git")
        _ = engine.evaluate([obs], nowMs: start)
        let changes = engine.evaluate([obs], nowMs: start + attentionMinute)
        #expect(changes.first?.item.kind == .stdin)
        #expect(changes.first?.item.substate == .stdin)
        #expect(changes.first?.item.confidence == .high)
    }

    @Test("prompt: a pane that keeps changing is no prompt")
    func promptTextChanges() {
        let engine = Rig()
        let start = attentionT0
        for step in 0..<6 {
            let now = start + Int64(step) * 10 * attentionSecond
            let obs = attentionObservation(lastEventMs: now, tail: "Password: attempt \(step)\nPassword:")
            #expect(engine.evaluate([obs], nowMs: now).isEmpty)
        }
    }

    @Test("prompt: a CPU counter that moves means the child works, not waits")
    func promptCpuMoves() {
        let engine = Rig()
        let start = attentionT0
        var cpu: Int64 = 0
        for step in 0..<6 {
            let now = start + Int64(step) * 10 * attentionSecond
            cpu += 900
            let obs = attentionObservation(lastEventMs: now, cpuMs: cpu, tail: "Password:")
            #expect(engine.evaluate([obs], nowMs: now).isEmpty)
        }
    }

    @Test("prompt: ordinary output and a colon in the middle of a line are no prompt")
    func promptNoMatch() {
        let engine = Rig()
        let start = attentionT0
        for (index, tail) in [
            "Compiling OrchCore", "Password: accepted", "the password file is ready", "error: build failed:", "",
            "Pinned the version: 2.1",
        ].enumerated() {
            let id = "cc:n\(index)"
            let obs = attentionObservation(id, lastEventMs: start, tail: tail)
            _ = engine.evaluate([obs], nowMs: start)
            #expect(engine.evaluate([obs], nowMs: start + attentionMinute).isEmpty, "\(tail)")
        }
    }

    @Test("prompt: only the state working opens a prompt item")
    func promptOnlyWhenWorking() {
        let start = attentionT0
        for state in [AgentState.ready, .idle, .unknown, .ended] {
            let engine = Rig()
            let obs = attentionObservation(state: state, lastEventMs: start, tail: "Password:")
            _ = engine.evaluate([obs], nowMs: start)
            #expect(engine.evaluate([obs], nowMs: start + attentionMinute).isEmpty, "\(state)")
        }
    }

    @Test("prompt rules: the classifier reads the last line, strips escapes and handles a carriage return")
    func promptRules() {
        #expect(PromptRules.classify("a\n\u{1B}[1mPassword:\u{1B}[0m ")?.kind == .password)
        #expect(PromptRules.classify("Working...\rEnter PIN:")?.kind == .password)
        #expect(PromptRules.classify("[sudo] password for dev:")?.kind == .password)
        #expect(PromptRules.classify("Are you sure (yes/no/[fingerprint])?")?.kind == .stdin)
        #expect(PromptRules.classify("Press any key to continue")?.kind == .stdin)
        #expect(PromptRules.classify("Continue? [Y/n]")?.kind == .stdin)
        #expect(PromptRules.classify("Password:\nDone.") == nil)
        #expect(PromptRules.classify("") == nil)
        #expect(PromptRules.classify("\n\n  \n") == nil)
        let huge = String(repeating: "x", count: 200_000) + "\nPassword:"
        #expect(PromptRules.classify(huge)?.kind == .password)
    }

    // MARK: False done

    private static let failedCheck = AgentProgress.Check(command: "swift test", status: .failed, atMs: attentionT0, exitCode: 1)

    @Test("false done: a ready agent whose last check failed opens a medium item")
    func falseDoneFailedCheck() {
        let engine = Rig()
        let obs = attentionObservation(
            state: .ready, substate: .turnEnded, turnStartedMs: attentionT0 - attentionMinute,
            progress: progressWith(check: Self.failedCheck))
        let changes = engine.evaluate([obs], nowMs: attentionT0)
        #expect(summary(changes) == ["opened suspect"])
        let item = changes[0].item
        #expect(item.substate == .falseDone)
        #expect(item.rule == "false_done")
        #expect(item.confidence == .medium)
        #expect(item.priority == .review)
        #expect(item.reason == "Done? last check failed: `swift test` (exit 1)")
    }

    @Test("false done: uncommitted changes and no commit in the turn open a medium item")
    func falseDoneUncommitted() {
        let engine = Rig()
        let turnStart = attentionT0 - 10 * attentionMinute
        let obs = attentionObservation(
            state: .ready, substate: .turnEnded, turnStartedMs: turnStart,
            progress: progressWith(check: .init(command: "swift test", status: .passed, atMs: attentionT0)),
            worktree: dirtyWorktree(unstaged: 2, untracked: 1, lastCommitMs: turnStart - attentionMinute))
        let changes = engine.evaluate([obs], nowMs: attentionT0)
        #expect(changes.first?.item.confidence == .medium)
        #expect(changes.first?.item.reason == "Done? 3 changed files and no commit")
    }

    @Test("false done: a failed check and uncommitted changes together give high confidence")
    func falseDoneBoth() {
        let engine = Rig()
        let obs = attentionObservation(
            state: .ready, substate: .turnEnded, turnStartedMs: attentionT0 - 10 * attentionMinute,
            progress: progressWith(check: Self.failedCheck), worktree: dirtyWorktree(unstaged: 1))
        let item = engine.evaluate([obs], nowMs: attentionT0).first?.item
        #expect(item?.confidence == .high)
        #expect(item?.priority == .broken)
        #expect(item?.reason == "Done? last check failed: `swift test` (exit 1); 1 changed file and no commit")
    }

    @Test("false done: a commit in this turn clears the uncommitted signal")
    func falseDoneCommitted() {
        let turnStart = attentionT0 - 10 * attentionMinute
        let passed = AgentProgress.Check(command: "swift test", status: .passed, atMs: attentionT0)
        // A commit milestone in the turn.
        let byMilestone = Rig()
        let milestone = AgentProgress.Milestone(kind: .commit, atMs: turnStart + attentionMinute, text: "Add the limiter")
        let a = attentionObservation(
            state: .ready, turnStartedMs: turnStart, progress: progressWith(check: passed, milestones: [milestone]),
            worktree: dirtyWorktree())
        #expect(byMilestone.evaluate([a], nowMs: attentionT0).isEmpty)
        // A last commit of the worktree after the turn start.
        let byWorktree = Rig()
        let b = attentionObservation(
            state: .ready, turnStartedMs: turnStart, progress: progressWith(check: passed),
            worktree: dirtyWorktree(lastCommitMs: turnStart + attentionMinute))
        #expect(byWorktree.evaluate([b], nowMs: attentionT0).isEmpty)
        // A commit from before the turn does not count.
        let old = Rig()
        let c = attentionObservation(
            state: .ready, turnStartedMs: turnStart, progress: progressWith(check: passed),
            worktree: dirtyWorktree(lastCommitMs: turnStart - attentionMinute))
        #expect(summary(old.evaluate([c], nowMs: attentionT0)) == ["opened suspect"])
    }

    @Test("false done: a clean worktree and a passed check give no item")
    func falseDoneClean() {
        let engine = Rig()
        let obs = attentionObservation(
            state: .ready, turnStartedMs: attentionT0 - attentionMinute,
            progress: progressWith(check: .init(command: "swift test", status: .passed, atMs: attentionT0)),
            worktree: dirtyWorktree(unstaged: 0, untracked: 0))
        #expect(engine.evaluate([obs], nowMs: attentionT0).isEmpty)
        // No worktree and no check: nothing to compare.
        #expect(engine.evaluate([attentionObservation(state: .ready)], nowMs: attentionT0).isEmpty)
    }

    @Test("false done: no item while the agent works, asks, was interrupted or is idle")
    func falseDoneStates() {
        for (state, substate) in [
            (AgentState.working, AgentSubstate?.none), (.ready, .asks), (.ready, .interrupted), (.idle, nil), (.unknown, nil),
        ] as [(AgentState, AgentSubstate?)] {
            let engine = Rig()
            let obs = attentionObservation(
                state: state, substate: substate, lastEventMs: attentionT0, progress: progressWith(check: Self.failedCheck),
                worktree: dirtyWorktree())
            #expect(engine.evaluate([obs], nowMs: attentionT0).isEmpty, "\(state) \(String(describing: substate))")
        }
    }
}
