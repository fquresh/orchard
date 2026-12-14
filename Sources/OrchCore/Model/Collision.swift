public enum CollisionSeverity: String, Codable, Sendable, Equatable, Hashable, Comparable, CaseIterable {
    case sameBranch = "same_branch"
    case sharedWorkspace = "shared_workspace"
    case overlappingFiles = "overlapping_files"

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch lhs {
        case .sameBranch: rhs != .sameBranch
        case .sharedWorkspace: rhs == .overlappingFiles
        case .overlappingFiles: false
        }
    }
}

public struct CollisionParticipant: Sendable, Equatable, Hashable {
    public var id: String
    public var title: String
    public var harness: String
    public var worktree: String?
    public var cwd: String?
    public var repoRoot: String?
    public var branch: String?
    public var editedFiles: [String]
    public var isWorking: Bool

    public init(
        id: String, title: String = "", harness: String = "", worktree: String? = nil, cwd: String? = nil,
        repoRoot: String? = nil, branch: String? = nil, editedFiles: [String] = [], isWorking: Bool = false
    ) {
        self.id = id
        self.title = title
        self.harness = harness
        self.worktree = worktree
        self.cwd = cwd
        self.repoRoot = repoRoot
        self.branch = branch
        self.editedFiles = editedFiles
        self.isWorking = isWorking
    }
}

public struct FleetCollision: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(severity.rawValue):\(workspace):\(branch ?? "")" }
    public var severity: CollisionSeverity
    public var workspace: String
    public var branch: String?
    public var agentIDs: [String]
    public var overlappingFiles: [String]
}

public enum CollisionDetector {
    private struct BranchKey: Hashable {
        let root: String
        let branch: String
    }

    /// Lexical only. Resolving symlinks or parent components would require knowledge of the remote disk.
    private static func normalized(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let absolute = path.hasPrefix("/")
        var parts = path.split(separator: "/")[...]
        if !absolute {
            while parts.first == "." { parts = parts.dropFirst() }
        }
        guard !parts.isEmpty else { return absolute ? "/" : nil }
        return (absolute ? "/" : "") + parts.joined(separator: "/")
    }

    private static func overlaps(_ group: [CollisionParticipant], in workspace: String) -> [String] {
        let prefix = workspace == "/" ? "/" : workspace + "/"
        var seen = Set<String>()
        var shared = Set<String>()
        for agent in group {
            var files = Set<String>()
            for raw in agent.editedFiles {
                guard var file = normalized(raw), file != "/" else { continue }
                if file.hasPrefix(prefix) {
                    guard let relative = normalized(String(file.dropFirst(prefix.count))) else { continue }
                    file = relative
                }
                files.insert(file)
            }
            for file in files where !seen.insert(file).inserted { shared.insert(file) }
        }
        return Array(shared.sorted().prefix(10))
    }

    public static func detect(participants: [CollisionParticipant]) -> [FleetCollision] {
        var ids = Set<String>()
        var workspaces: [String: [CollisionParticipant]] = [:]
        var branches: [BranchKey: [String: [String]]] = [:]
        for agent in participants where agent.isWorking && ids.insert(agent.id).inserted {
            let tree = normalized(agent.worktree)
            if let workspace = tree ?? normalized(agent.cwd) {
                workspaces[workspace, default: []].append(agent)
            }
            if let tree, let root = normalized(agent.repoRoot), let branch = agent.branch, !branch.isEmpty {
                let key = BranchKey(root: root, branch: branch)
                branches[key, default: [:]][tree, default: []].append(agent.id)
            }
        }

        var result: [FleetCollision] = []
        for (workspace, group) in workspaces where group.count >= 2 {
            let files = overlaps(group, in: workspace)
            result.append(FleetCollision(
                severity: files.isEmpty ? .sharedWorkspace : .overlappingFiles,
                workspace: workspace, branch: group.compactMap(\.branch).first,
                agentIDs: group.map(\.id).sorted(), overlappingFiles: files))
        }
        for (key, trees) in branches where trees.count >= 2 {
            result.append(FleetCollision(
                severity: .sameBranch, workspace: key.root, branch: key.branch,
                agentIDs: trees.values.joined().sorted(), overlappingFiles: []))
        }
        return result.sorted { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            return (lhs.workspace, lhs.branch ?? "", lhs.id) < (rhs.workspace, rhs.branch ?? "", rhs.id)
        }
    }

    public static func editedFiles(of record: AgentRecord) -> [String] {
        var files = record.progress?.files ?? []
        guard let step = record.progress?.step?.text,
              step.hasPrefix("Editing ") || step.hasPrefix("Writing ") else { return files }
        let suffix = step.dropFirst("Editing ".count).drop(while: \.isWhitespace)
        var candidate = suffix.prefix(upTo: suffix.firstRange(of: " (")?.lowerBound ?? suffix.endIndex)
        while candidate.last?.isWhitespace == true { candidate.removeLast() }
        let path = String(candidate)
        guard !path.isEmpty, !path.contains(where: { $0.isWhitespace && $0 != " " }) else { return files }
        if path.contains(" ") {
            // Require path evidence for spaced names. Reject counts and multi-file summaries.
            guard path.contains("/") || path.contains("."), !path.contains(" and "), !path.contains(", "),
                  !path.hasSuffix(" file"), !path.contains(" files") else { return files }
        }
        files.append(path)
        return files
    }

    public static func collisions(
        records: [(id: String, record: AgentRecord, worktree: WorktreeRecord?)]
    ) -> [FleetCollision] {
        detect(participants: records.compactMap { id, record, tree in
            guard record.state == .working else { return nil }
            return CollisionParticipant(
                id: id, title: record.title, harness: record.harness, worktree: record.worktree, cwd: record.cwd,
                repoRoot: tree?.repoRoot, branch: tree?.branch, editedFiles: editedFiles(of: record), isWorking: true)
        })
    }
}
