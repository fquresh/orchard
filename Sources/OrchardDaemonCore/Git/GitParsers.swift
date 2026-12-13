import OrchCore

// VERSION NOTE - documented output of git.
// `git status --porcelain=v2 --branch` is a stable format (git 2.11 or later, `man git-status`, "Porcelain Format Version 2").
// `git rev-parse --path-format=absolute` needs git 2.31 or later. Seen with git 2.54.0 (macOS, 2026-12-10).
// Each parser accepts unknown header lines and unknown entry kinds, and it skips damaged lines.

/// The facts of one `git status --porcelain=v2 --branch` output.
public struct GitStatus: Sendable, Equatable {
    /// The commit of `HEAD`, or `nil` for a repo with no commit.
    public var oid: String?
    /// The branch, or `nil` for a detached head.
    public var branch: String?
    /// The upstream branch, for example `origin/main`.
    public var upstream: String?
    /// The commits ahead of the upstream.
    public var ahead: Int64 = 0
    /// The commits behind the upstream.
    public var behind: Int64 = 0
    /// The files with staged changes.
    public var staged: Int64 = 0
    /// The files with changes that are not staged, and the files with a merge conflict.
    public var unstaged: Int64 = 0
    /// The files that git does not track.
    public var untracked: Int64 = 0

    /// Creates the value.
    public init(
        oid: String? = nil, branch: String? = nil, upstream: String? = nil, ahead: Int64 = 0, behind: Int64 = 0, staged: Int64 = 0,
        unstaged: Int64 = 0, untracked: Int64 = 0
    ) {
        self.oid = oid
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
    }
}

/// The one parser of `git status --porcelain=v2 --branch`.
public enum GitStatusParser {
    /// Parses the output. Damaged lines are skipped, so the call never fails.
    public static func parse(_ bytes: [UInt8]) -> GitStatus {
        var status = GitStatus()
        for raw in bytes.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let line = String(decoding: raw, as: UTF8.self)
            if line.hasPrefix("# ") {
                header(line, into: &status)
                continue
            }
            guard let kind = line.first else { continue }
            switch kind {
            case "1", "2", "u":
                // `<kind> <XY> ...`: X is the index side, Y is the work tree side. `.` means "no change".
                let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count >= 2, fields[1].count == 2, let x = fields[1].first, let y = fields[1].last else { continue }
                if kind == "u" {
                    status.unstaged += 1
                } else {
                    if x != "." { status.staged += 1 }
                    if y != "." { status.unstaged += 1 }
                }
            case "?":
                status.untracked += 1
            default:
                // `!` (ignored) and each future kind.
                continue
            }
        }
        return status
    }

    private static func header(_ line: String, into status: inout GitStatus) {
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return }
        let value = String(parts[2])
        switch parts[1] {
        case "branch.oid":
            status.oid = value == "(initial)" ? nil : TextRules.singleLine(value, maxLength: 64)
        case "branch.head":
            status.branch = value == "(detached)" ? nil : TextRules.singleLine(value, maxLength: 255)
        case "branch.upstream":
            status.upstream = TextRules.singleLine(value, maxLength: 255)
        case "branch.ab":
            let numbers = value.split(separator: " ")
            guard numbers.count == 2, numbers[0].hasPrefix("+"), numbers[1].hasPrefix("-"),
                let ahead = Int64(numbers[0].dropFirst()), let behind = Int64(numbers[1].dropFirst()), ahead >= 0, behind >= 0
            else { return }
            status.ahead = ahead
            status.behind = behind
        default:
            return
        }
    }
}

/// Where one folder sits in git.
public struct GitLocation: Sendable, Equatable {
    /// The root of the worktree. It is the `id` of the `worktree` entity.
    public var worktree: String
    /// The root of the repo: the main worktree, or the git folder of a bare repo with linked worktrees.
    public var repoRoot: String

    /// Creates the value.
    public init(worktree: String, repoRoot: String) {
        self.worktree = worktree
        self.repoRoot = repoRoot
    }
}

/// The one parser of `git rev-parse --path-format=absolute --show-toplevel --git-common-dir`.
public enum GitLocationParser {
    /// Parses the two lines of the output, or returns `nil` when the output has another shape.
    public static func parse(_ bytes: [UInt8]) -> GitLocation? {
        let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == 2 else { return nil }
        let top = String(lines[0])
        var common = String(lines[1])
        guard top.hasPrefix("/"), common.hasPrefix("/"), top.utf8.count <= TextRules.maxPathBytes,
            common.utf8.count <= TextRules.maxPathBytes
        else { return nil }
        while common.count > 1 && common.hasSuffix("/") { common.removeLast() }
        // A normal repo keeps its git folder in `<root>/.git`. A bare repo is its own git folder.
        let repoRoot = common.hasSuffix("/.git") ? String(common.dropLast(5)) : common
        return GitLocation(worktree: top, repoRoot: repoRoot.isEmpty ? "/" : repoRoot)
    }
}

/// The one parser of `git log -1 --format=%H%x1f%ct%x1f%s`.
public enum GitCommitParser {
    /// The longest commit subject that the daemon keeps.
    public static let maxSubjectLength = 200

    /// Parses the output, or returns `nil` when the output has another shape.
    public static func parse(_ bytes: [UInt8]) -> CommitInfo? {
        let fields = bytes.split(separator: 0x1F, maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let hash = TextRules.singleLine(String(decoding: fields[0], as: UTF8.self), maxLength: 64)
        guard hash.count >= 7, hash.allSatisfy({ $0.isHexDigit }) else { return nil }
        let seconds = Int64(TextRules.singleLine(String(decoding: fields[1], as: UTF8.self), maxLength: 20))
        let subject = TextRules.singleLine(String(decoding: fields[2], as: UTF8.self), maxLength: maxSubjectLength)
        return CommitInfo(hash: hash, subject: subject, tsMs: seconds.map { $0 * 1_000 })
    }
}
