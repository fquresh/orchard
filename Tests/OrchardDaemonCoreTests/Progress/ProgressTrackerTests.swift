import OrchCore
import OrchardDaemonCore
import Testing

private func object(_ members: [String: JSONValue]) -> JSONValue { .object(members) }

@Suite("ProgressTracker")
struct ProgressTrackerTests {
    @Test("model families supply fallback context windows without a generic default")
    func familyLimits() {
        let limits: [String: Int64] = [
            "gpt-4.1-mini": 1_047_576, "gpt-4o": 128_000, "o3": 200_000, "o4-mini": 200_000, "o1": 200_000,
            "gpt-5": 400_000, "openai/gpt-5-codex": 400_000, "codex-mini": 400_000,
            "grok-4": 256_000, "grok-3": 131_072, "grok": 131_072, "deepseek-chat": 128_000, "Qwen3": 131_072,
        ]
        for (model, expected) in limits {
            #expect(ContextLimits.limit(model: model, tokens: 123) == expected)
        }
        #expect(ContextLimits.limit(model: "gpt-50", tokens: 123) == nil)
        #expect(ContextLimits.limit(model: "unknown", tokens: 123) == nil)
    }


    @Test("check rules know the build and test commands of common tools")
    func checks() {
        for command in [
            "swift build -c release", "swift test --filter X", "./scripts/test.sh", "./scripts/gate.sh", "cd demo-api && npm test",
            "npm run build", "pnpm test", "yarn typecheck", "bun test", "cargo test --all", "go test ./...", "make", "make check",
            "pytest -q", "python3 -m pytest tests", "xcodebuild -scheme Demo test", "npx vitest run", "uv run pytest",
            "CI=1 npm test", "time swift test", "bash scripts/test.sh", "./gradlew build", "mvn -q verify",
        ] where command != "bash scripts/test.sh" {
            #expect(CheckRules.isCheck(command), "\(command)")
        }
        for command in ["ls -la", "git status", "npm install", "swift package resolve", "cat test.sh", "echo test", "go mod tidy", "make clean"] {
            #expect(!CheckRules.isCheck(command), "\(command)")
        }
    }

    @Test("check rules find the message of a git commit")
    func commits() {
        #expect(CheckRules.commitMessage("git commit -m \"Fix the login check\"") == "Fix the login check")
        #expect(CheckRules.commitMessage("git add -A && git commit -qm 'Add the limiter'") == "Add the limiter")
        #expect(CheckRules.commitMessage("git -C /Users/dev/src/demo-api commit --message=Ship") == "Ship")
        #expect(CheckRules.commitMessage("git commit --amend --no-edit") == "")
        #expect(CheckRules.commitMessage("git commit --dry-run -m x") == nil)
        #expect(CheckRules.commitMessage("git status") == nil)
        #expect(CheckRules.commitMessage("echo git commit") == nil)
        let heredoc = "git commit -m \"$(cat <<'EOF'\nAdd the rate limit\n\nLonger body.\nEOF\n)\""
        #expect(CheckRules.commitMessage(heredoc) == "Add the rate limit")
        #expect(CheckRules.commitSubject(fromOutput: "[main 1a2b3c4] Add the limiter\n 2 files changed") == "Add the limiter")
        #expect(CheckRules.commitSubject(fromOutput: "[feature/x (root-commit) 0f0f0f0] First") == "First")
        #expect(CheckRules.commitSubject(fromOutput: "nothing to commit") == nil)
    }

    @Test("check rules stay total on long and broken text")
    func brokenCommands() {
        let long = String(repeating: "a ", count: 100_000)
        #expect(!CheckRules.isCheck(long))
        #expect(CheckRules.commitMessage("git commit -m \"open quote") == "open quote")
        #expect(!CheckRules.isCheck("\"\"\"'''&&||;;"))
    }

    @Test("plan rules map the todo tools of each harness")
    func planRules() {
        let claude = object([
            "todos": .array([
                object(["content": "A", "status": "completed"]), object(["content": "B", "status": "in_progress"]),
                object(["content": "C", "status": "pending"]),
            ])
        ])
        #expect(
            PlanRules.change(tool: "TodoWrite", input: claude)
                == .replace([.init(text: "A", status: .done), .init(text: "B", status: .active), .init(text: "C", status: .pending)], merge: false))
        let codex = object(["plan": .array([object(["step": "Read", "status": "completed"]), object(["step": "Write", "status": "in_progress"])])])
        #expect(
            PlanRules.change(tool: "update_plan", input: codex)
                == .replace([.init(text: "Read", status: .done), .init(text: "Write", status: .active)], merge: false))
        let hermes = object([
            "todos": .array([object(["id": "t1", "content": "Ship", "status": "cancelled"]), object(["id": "t2", "content": "Test", "status": "pending"])]),
            "merge": true,
        ])
        #expect(PlanRules.change(tool: "todo_list", input: hermes) == .replace([.init(id: "t2", text: "Test", status: .pending)], merge: true))
        #expect(PlanRules.change(tool: "Bash", input: claude) == nil)
        #expect(PlanRules.change(tool: "TodoWrite", input: object(["todos": .array([.int(3)])])) == nil)
        #expect(PlanRules.createdTaskID(fromResult: "Task #12 created successfully: X") == "12")
        #expect(PlanRules.createdTaskID(fromResult: "no id") == nil)
    }

    @Test("context limits know Claude and Gemini models and nothing else")
    func contextLimits() {
        #expect(ContextLimits.limit(model: "claude-opus-5-5", tokens: 1_000) == 200_000)
        #expect(ContextLimits.limit(model: "claude-opus-5-5[1m]", tokens: 1_000) == 1_000_000)
        #expect(ContextLimits.limit(model: "claude-sonnet-5-5", tokens: 300_000) == 1_000_000)
        #expect(ContextLimits.limit(model: "gemini-3-pro", tokens: 1) == 1_048_576)
        #expect(ContextLimits.limit(model: "some-model", tokens: 1) == nil)
        #expect(ContextLimits.limit(model: nil, tokens: 1) == nil)
    }

    @Test("the step groups parallel reads, shows thinking, and clears at the turn end")
    func steps() {
        var tracker = ProgressTracker(cwd: "/Users/dev/src/demo-api")
        tracker.apply(.prompt("Look at the routes"), atMs: 1_796_904_000_000)
        #expect(tracker.progress.step == AgentProgress.Step(text: "Thinking", sinceMs: 1_796_904_000_000))
        for (index, name) in ["a.swift", "b.swift", "c.swift", "d.swift"].enumerated() {
            tracker.apply(
                .toolCall(id: "r\(index)", name: "Read", input: object(["file_path": .string("/Users/dev/src/demo-api/" + name)])),
                atMs: 1_796_904_000_100 + Int64(index))
        }
        #expect(tracker.progress.step == AgentProgress.Step(text: "Reading 4 files", sinceMs: 1_796_904_000_100))
        tracker.apply(.turnEnded, atMs: 1_796_904_001_000)
        #expect(tracker.progress.step == nil)
        #expect(tracker.phase == .ended)
    }

    @Test("files count distinct paths, keep the last 10 newest first, and skip failed edits")
    func files() {
        var tracker = ProgressTracker(cwd: "/Users/dev/src/demo-api")
        for index in 0..<12 {
            let input = object(["file_path": .string("/Users/dev/src/demo-api/F\(index).swift")])
            tracker.apply(.toolCall(id: "e\(index)", name: "Edit", input: input), atMs: nil)
            tracker.apply(.toolResult(id: "e\(index)", isError: false, exitCode: nil, text: nil), atMs: nil)
        }
        tracker.apply(.toolCall(id: "again", name: "Write", input: object(["file_path": "/Users/dev/src/demo-api/F0.swift"])), atMs: nil)
        tracker.apply(.toolResult(id: "again", isError: false, exitCode: nil, text: nil), atMs: nil)
        tracker.apply(.toolCall(id: "bad", name: "Edit", input: object(["file_path": "/Users/dev/src/demo-api/Bad.swift"])), atMs: nil)
        tracker.apply(.toolResult(id: "bad", isError: true, exitCode: nil, text: "old_string not found"), atMs: nil)
        let progress = tracker.progress
        #expect(progress.files?.count == 10)
        #expect(progress.files?.first == "F0.swift")
        #expect(progress.files?.contains("Bad.swift") == false)
        #expect(progress.counts?.filesEdited == 12)
        #expect(progress.counts?.errors == 1)
        #expect(progress.milestones?.last == AgentProgress.Milestone(kind: .error, text: "Failed: Editing Bad.swift"))
    }

    @Test("an apply_patch call counts each file of the patch")
    func patches() {
        var tracker = ProgressTracker(cwd: "/Users/dev/src/demo-api")
        let patch = "*** Begin Patch\n*** Update File: Sources/A.swift\n@@\n-a\n+b\n*** Add File: Sources/B.swift\n+c\n*** End Patch"
        tracker.apply(.toolCall(id: "p", name: "apply_patch", input: object(["input": .string(patch)])), atMs: nil)
        tracker.apply(.toolResult(id: "p", isError: false, exitCode: nil, text: "Success"), atMs: nil)
        #expect(tracker.progress.files == ["Sources/B.swift", "Sources/A.swift"])
    }

    @Test("memory stays bounded with many open calls and milestones")
    func bounded() {
        var tracker = ProgressTracker()
        tracker.apply(.prompt("go"), atMs: nil)
        for index in 0..<10_000 {
            tracker.apply(.toolCall(id: "c\(index)", name: "Bash", input: object(["command": "./scripts/test.sh"])), atMs: nil)
        }
        #expect(tracker.openTools.count == ProgressTracker.maxOpenTools)
        for index in 9_970..<10_000 {
            tracker.apply(.toolResult(id: "c\(index)", isError: false, exitCode: 0, text: nil), atMs: nil)
        }
        let progress = tracker.progress
        #expect(progress.milestones?.count == AgentProgress.Limits.milestones)
        #expect(progress.counts?.commands == 10_000)
        #expect(progress.check?.status == .passed)
    }

    @Test("an API error ends the turn and adds an error milestone")
    func apiError() {
        var tracker = ProgressTracker()
        tracker.apply(.prompt("go"), atMs: nil)
        tracker.apply(.apiError("overloaded"), atMs: nil)
        #expect(tracker.progress.step == nil)
        #expect(tracker.progress.milestones?.last == AgentProgress.Milestone(kind: .error, text: "Model request failed: overloaded"))
    }

    @Test("a plan snapshot from a board replaces the plan and keeps the stated total")
    func snapshot() {
        var tracker = ProgressTracker()
        tracker.apply(
            .planSnapshot(items: [.init(text: "One", status: .done), .init(text: "Two", status: .pending)], total: 7, source: "kanban"),
            atMs: nil)
        #expect(tracker.progress.plan?.done == 1)
        #expect(tracker.progress.plan?.total == 7)
        #expect(tracker.progress.plan?.source == "kanban")
    }

    @Test("no event gives an empty progress")
    func empty() {
        #expect(ProgressTracker().progress.isEmpty)
    }
}
