import OrchCore
import Testing

@Suite("Entity model")
struct ModelTests {
    static let agent = AgentRecord(
        title: "auth-fixes", harness: "claude-code", harnessVersion: "2.1.0", entrypoint: .cli, model: "opus",
        effort: "high", cwd: "~/src/api", worktree: "~/src/api", state: .needsInput, substate: .permission,
        confidence: .high, evidence: "PermissionRequest hook at 10:42", sinceMs: 1_765_400_123_000,
        activity: "Bash: swift build", turnStartedMs: 1_765_400_100_000,
        tokens: TokenUsage(input: 1200, output: 340, cache: 90_000, context: 48_000), costUSD: 0.42, pid: 4242,
        locator: AgentLocator(session: "main", workspace: "api", tab: "1", pane: "3"),
        capabilities: [.approve, .answer, .prompt, .interrupt, .attach, .tokens],
        flags: AgentFlags(seen: false, snoozedUntilMs: 1_765_400_999_000, muted: true), lastEventMs: 1_765_400_124_000)

    @Test("an agent record survives a round trip")
    func agentRoundTrip() throws {
        #expect(try AgentRecord(data: Self.agent.data) == Self.agent)
        let minimal = AgentRecord()
        #expect(try AgentRecord(data: minimal.data) == minimal)
        #expect(Self.agent.can(.approve))
        #expect(!Self.agent.can(.terminate))
    }

    @Test("the agent record uses snake_case keys and _ms for each time")
    func agentKeys() throws {
        let keys = Set(try #require(Self.agent.data.objectValue).keys)
        #expect(keys == [
            "title", "harness", "harness_version", "entrypoint", "model", "effort", "cwd", "worktree", "state",
            "substate", "confidence", "evidence", "since_ms", "activity", "turn_started_ms", "tokens", "cost_usd", "pid",
            "locator", "capabilities", "flags", "last_event_ms",
        ])
        #expect(Self.agent.data["flags"]?["snoozed_until_ms"]?.intValue == 1_765_400_999_000)
        #expect(Self.agent.data["state"]?.stringValue == "needs_input")
    }

    @Test("an empty object gives the state unknown, never idle")
    func emptyAgent() throws {
        let record = try AgentRecord(data: [:])
        #expect(record.state == .unknown)
        #expect(record.confidence == .low)
        #expect(record.capabilities.isEmpty)
        #expect(record.flags == AgentFlags())
    }

    @Test("the decoder ignores unknown fields and keeps unknown enum values")
    func unknownFieldsAndEnums() throws {
        let data = try JSONValue.parse(
            """
            {"title":"api-tests","state":"hibernating","substate":"deep","confidence":"certain","entrypoint":"web",
             "capabilities":["approve","teleport"],"new_field":{"a":[1,2,3]},"flags":{"seen":true,"pinned":true},
             "tokens":{"input":5,"reasoning":9}}
            """)
        let record = try AgentRecord(data: data)
        #expect(record.title == "api-tests")
        #expect(record.state == .unrecognized("hibernating"))
        #expect(record.state.rank == AgentState.unknown.rank)
        #expect(!record.state.isRecognized)
        #expect(record.substate == .unrecognized("deep"))
        #expect(record.substate?.state == nil)
        #expect(record.confidence == .unrecognized("certain"))
        #expect(record.entrypoint == .unrecognized("web"))
        #expect(record.capabilities == [.approve, .unrecognized("teleport")])
        #expect(record.flags.seen)
        #expect(record.tokens == TokenUsage(input: 5))
        // The unknown values survive an encode.
        #expect(record.data["state"]?.stringValue == "hibernating")
        #expect(record.data["capabilities"]?[1]?.stringValue == "teleport")
    }

    @Test("a field with the wrong type fails with the field path")
    func wrongType() {
        #expect(throws: MessageError(type: "agent", field: "title", problem: "is not a string")) {
            try AgentRecord(data: ["title": 5])
        }
        #expect(throws: MessageError(type: "agent", field: "flags.seen", problem: "is not a boolean")) {
            try AgentRecord(data: ["flags": ["seen": "yes"]])
        }
        #expect(throws: MessageError.self) { try AgentRecord(data: [1, 2]) }
        #expect(throws: MessageError.self) { try AttentionRecord(data: [:]) }
    }

    @Test("the 8 states have the ranks 1 to 8")
    func ranks() {
        #expect(AgentState.knownCases.map(\.rank) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(AgentState.knownCases.map(\.wireValue) == [
            "needs_input", "failed", "suspect", "working", "ready", "unknown", "idle", "ended",
        ])
    }

    @Test("each substate belongs to one state")
    func substates() {
        #expect(AgentSubstate.knownCases.count == 32)
        #expect(AgentState.needsInput.substates.count == 6)
        #expect(AgentState.failed.substates.count == 6)
        #expect(AgentState.suspect.substates.count == 5)
        #expect(AgentState.working.substates.count == 8)
        #expect(AgentState.ready.substates.count == 3)
        #expect(AgentState.unknown.substates.isEmpty)
        #expect(AgentState.idle.substates.count == 2)
        #expect(AgentState.ended.substates.count == 2)
        #expect(AgentSubstate.limit.state == .failed)
        #expect(AgentSubstate.limitWait.state == .working)
    }

    @Test("each open enum has unique wire strings and decodes them back")
    func wireEnums() {
        func check<E: WireEnum>(_ type: E.Type) {
            let values = E.knownCases.map(\.wireValue)
            #expect(Set(values).count == values.count, "\(E.self)")
            for known in E.knownCases {
                #expect(E(wireValue: known.wireValue) == known)
                #expect(known.isRecognized)
            }
            let other = E(wireValue: "no-such-value")
            #expect(other == E.unrecognized("no-such-value"))
            #expect(other.wireValue == "no-such-value")
            #expect(!other.isRecognized)
        }
        check(AgentState.self)
        check(AgentSubstate.self)
        check(Confidence.self)
        check(Capability.self)
        check(Entrypoint.self)
        check(AttentionReason.self)
        check(AdapterHealth.self)
        check(HookStatus.self)
        check(TailnetState.self)
        check(SyncMode.self)
        check(RejectCode.self)
        check(PeerVia.self)
        check(CommandStatus.self)
        check(StreamKind.self)
        check(StreamMode.self)
        check(SnapshotKind.self)
        check(StreamCloseCode.self)
        check(ErrorCode.self)
        check(ByeCode.self)
    }

    @Test("machine, worktree and attention records survive a round trip")
    func otherRecords() throws {
        let machine = MachineRecord(
            host: "worker", os: "macOS 26.5", daemonVersion: "0.1.0",
            adapters: [AdapterStatus(name: "claude-code", health: .degraded, detail: "no hooks"), AdapterStatus(name: "herdr", health: .ok)],
            hooks: .missing, tailnet: .running)
        #expect(try MachineRecord(data: machine.data) == machine)
        #expect(try MachineRecord(data: [:]) == MachineRecord())

        let worktree = WorktreeRecord(
            repoRoot: "~/src/api", branch: "auth-fixes", upstream: "origin/auth-fixes", ahead: 2, behind: 1, staged: 3,
            unstaged: 4, untracked: 5, lastCommit: CommitInfo(hash: "9c50d36", subject: "Fix the login check", tsMs: 1_765_400_000_000))
        #expect(try WorktreeRecord(data: worktree.data) == worktree)
        #expect(try WorktreeRecord(data: [:]) == WorktreeRecord())

        let attention = AttentionRecord(
            agent: "cc:6d0e", reason: .permission, substate: .permission, sinceMs: 1_765_400_123_000,
            request: ["tool": "Bash", "input": ["command": "swift build"]], confidence: .high)
        #expect(try AttentionRecord(data: attention.data) == attention)
        #expect(try AttentionRecord(data: ["agent": "a", "reason": "audit"]).reason == .unrecognized("audit"))
    }

    @Test("an entity decodes to the record of its kind only")
    func entityDecode() throws {
        let entity = Entity(key: EntityKey(kind: EntityKind.agent, id: "cc:6d0e"), rev: 7, data: Self.agent.data)
        #expect(try entity.decode(AgentRecord.self) == Self.agent)
        #expect(throws: MessageError.self) { try entity.decode(MachineRecord.self) }
        #expect(EntityKey(kind: "agent", id: "b") < EntityKey(kind: "machine", id: "a"))
        #expect(EntityKey(kind: "agent", id: "a") < EntityKey(kind: "agent", id: "b"))
    }
}
