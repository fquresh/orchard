import OrchCore
import Testing

@Suite("Observed workspace collisions")
struct CollisionTests {
    @Test func normalizedEvidence() throws {
        let a = CollisionParticipant(
            id: "z", worktree: "//repo//wt/", editedFiles: ["./foo.swift", "same", "same"], isWorking: true)
        let b = CollisionParticipant(
            id: "a", worktree: "/repo/wt", editedFiles: ["/repo/wt//foo.swift", "same"], isWorking: true)
        let matches = CollisionDetector.detect(participants: [a, a, b])
        #expect(matches.count == 1)
        let match = try #require(matches.first)
        #expect(match.id == "overlapping_files:/repo/wt:")
        #expect(match.agentIDs == ["a", "z"])
        #expect(match.overlappingFiles == ["foo.swift", "same"])
        #expect(CollisionDetector.detect(participants: [b, a]) == matches)
        #expect(CollisionDetector.detect(participants: [a, a]).isEmpty)
    }

    @Test func disjointFilesAndBranchOrdering() {
        let agents: [CollisionParticipant] = [
            .init(id: "b", worktree: "/w/", repoRoot: "/repo", branch: "main",
                  editedFiles: ["a", "./a", ""], isWorking: true),
            .init(id: "a", worktree: "/w", repoRoot: "/repo/", branch: "main",
                  editedFiles: ["/w2/a", "b", ""], isWorking: true),
            .init(id: "c", worktree: "/other", repoRoot: "/repo", branch: "main",
                  editedFiles: ["a"], isWorking: true),
            .init(id: "d", worktree: "", cwd: "./notes/", isWorking: true),
            .init(id: "e", cwd: "notes", isWorking: true),
        ]
        let matches = CollisionDetector.detect(participants: agents)
        #expect(matches.map(\.id) == ["shared_workspace:/w:main", "shared_workspace:notes:", "same_branch:/repo:main"])
        #expect(matches.last?.agentIDs == ["a", "b", "c"])
        #expect(matches.allSatisfy { $0.overlappingFiles.isEmpty })
    }

    @Test func sortedCapAndRoot() {
        let files = (0...12).map { "file\($0)" }
        let matches = CollisionDetector.detect(participants: [
            .init(id: "a", cwd: "/", editedFiles: files, isWorking: true),
            .init(id: "b", cwd: "//", editedFiles: files.map { "/" + $0 }, isWorking: true),
        ])
        #expect(matches.first?.overlappingFiles == Array(files.sorted().prefix(10)))
    }

    @Test func stepEvidence() {
        let a = AgentRecord(cwd: "/repo", state: .working, progress: .init(files: ["foo.swift"]))
        for step in ["Editing foo.swift", "Writing ./foo.swift (2 lines)"] {
            let b = AgentRecord(cwd: "/repo", state: .working, progress: .init(step: .init(text: step)))
            let matches = CollisionDetector.collisions(records: [("a", a, nil), ("b", b, nil)])
            #expect(matches.first?.severity == .overlappingFiles)
            #expect(matches.first?.overlappingFiles == ["foo.swift"])
        }
        for step in ["Editing 1 file", "Editing 3 files", "Writing 2 files", "Editing a.swift and b.swift",
                     "Editing   ", "Reading foo.swift"] {
            let record = AgentRecord(state: .working, progress: .init(step: .init(text: step)))
            #expect(CollisionDetector.editedFiles(of: record).isEmpty)
        }
    }

    @Test func onlyWorkingAgents() {
        let tree = WorktreeRecord(repoRoot: "/repo", branch: "main")
        let active = AgentRecord(worktree: "/w", state: .working, progress: .init(files: ["foo"]))
        for state in [AgentState.ready, .idle, .ended, .needsInput] {
            var other = active
            other.state = state
            for path in ["/w", "/other"] {
                other.worktree = path
                #expect(CollisionDetector.collisions(records: [("a", active, tree), ("b", other, tree)]).isEmpty)
            }
        }
    }
}
