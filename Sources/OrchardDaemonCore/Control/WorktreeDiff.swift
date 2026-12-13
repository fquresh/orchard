import Foundation
import OrchCore

/// The unified diff of a worktree against its base: `git diff` and the untracked files.
///
/// Guarantees:
/// - The diff has at most `maxBytes` (2 MB). A larger diff is cut at a line end and `truncated` is `true`.
/// - Each git call has `--no-optional-locks`, a timeout and an output limit. No call takes `index.lock` from an agent.
/// - Each git call turns off external diff programs, text conversion filters and the file system monitor, so
///   a repo config can not start a program of its own. A repo that an agent edits is untrusted.
/// - The call never writes to the repo.
public struct WorktreeDiff: Sendable {
    /// The largest diff in bytes.
    public static let maxBytes = 2 * 1_048_576
    /// The largest output of one git call, in bytes. Reason: a call that writes more is a runaway; the result is then `truncated`.
    static let maxGitOutput = 32 * 1_048_576
    /// The longest run of one git call, in milliseconds. Reason: a diff of a large repo takes a second; 10 s is a stall.
    public static let timeoutMs: Int64 = 10_000
    /// The most untracked files that the diff shows. Reason: each one costs a git call of about 5 ms.
    public static let maxUntrackedFiles = 200

    /// The result of one diff.
    public struct Result: Sendable, Equatable {
        /// The diff text as UTF-8 bytes, at most `maxBytes`.
        public var bytes: [UInt8]
        /// `true` when the diff is larger than `bytes` shows.
        public var truncated: Bool
        /// What the diff compares with: `upstream` (the merge base with the upstream branch) or `head`.
        public var base: String
        /// A hash of `bytes`. Two pages of one diff have the same value when the diff did not change between the calls.
        public var etag: String
    }

    /// Why the diff failed.
    public enum Fault: Error, Equatable, Sendable {
        /// The folder is not a git worktree, or git does not run.
        case git(String)
    }

    private let gitPath: String
    private let environment: [String: String]
    private let runner: any ProcessRunner

    /// Creates the diff maker.
    public init(gitPath: String, environment: [String: String], runner: any ProcessRunner) {
        self.gitPath = gitPath
        self.environment = environment
        self.runner = runner
    }

    /// Makes the diff of the worktree at `path`.
    /// - Parameter scope: `.upstream` compares with the merge base with the upstream branch, when the branch has one.
    ///   `.head` compares with `HEAD`: only the work that is not committed.
    public func diff(path: String, scope: Scope) async -> Swift.Result<Result, Fault> {
        await BlockingWork.run { self.diffBlocking(path: path, scope: scope) }
    }

    /// Which commit the diff starts from.
    public enum Scope: Sendable, Equatable {
        /// The merge base with the upstream branch, or `HEAD` when the branch has none.
        case upstream
        /// `HEAD`.
        case head
    }

    private func diffBlocking(path: String, scope: Scope) -> Swift.Result<Result, Fault> {
        // The base: an empty tree for a repo with no commit, else the merge base or HEAD.
        var baseName = "head"
        var base: String
        switch git(path, ["rev-parse", "--verify", "--quiet", "HEAD"]) {
        case .success: base = "HEAD"
        case .failure(let fault):
            guard case .git(let text) = fault, text == "exit 1" else { return .failure(fault) }
            guard case .success(let tree) = git(path, ["hash-object", "-t", "tree", "/dev/null"]) else {
                return .failure(.git("no base commit"))
            }
            base = String(decoding: tree, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if scope == .upstream, base == "HEAD", case .success(let merge) = git(path, ["merge-base", "HEAD", "@{upstream}"]) {
            let text = String(decoding: merge, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if isObjectName(text) {
                base = text
                baseName = "upstream"
            }
        }

        var output: [UInt8] = []
        var truncated = false
        let tracked = git(path, ["diff", "--no-color", "--no-ext-diff", "--no-textconv", base, "--"], okCodes: [0])
        switch tracked {
        case .success(let bytes): output = bytes
        case .failure(.git(let text)) where text == "output too large": truncated = true
        case .failure(let fault): return .failure(fault)
        }

        // The untracked files: one `--no-index` diff against /dev/null for each. Exit code 1 means "there is a difference".
        if output.count < Self.maxBytes, !truncated {
            switch git(path, ["ls-files", "--others", "--exclude-standard", "-z"]) {
            case .success(let list):
                let names = list.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                if names.count > Self.maxUntrackedFiles { truncated = true }
                for name in names.prefix(Self.maxUntrackedFiles) where !name.hasPrefix("-") && !name.isEmpty {
                    if output.count >= Self.maxBytes { break }
                    let arguments = ["diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "--", "/dev/null", name]
                    if case .success(let bytes) = git(path, arguments, okCodes: [0, 1]) { output += bytes }
                }
            case .failure:
                truncated = true
            }
        }

        if output.count > Self.maxBytes {
            output = Self.cut(output, to: Self.maxBytes)
            truncated = true
        }
        return .success(Result(bytes: output, truncated: truncated, base: baseName, etag: Self.fingerprint(output)))
    }

    /// Cuts the bytes to at most `limit`, at a line end. A text with no line end in the range is cut at `limit`.
    static func cut(_ bytes: [UInt8], to limit: Int) -> [UInt8] {
        guard bytes.count > limit else { return bytes }
        if let end = bytes[..<limit].lastIndex(of: 0x0A) { return Array(bytes[...end]) }
        return Array(bytes[..<limit])
    }

    /// FNV-1a, 64 bit, as 16 hex digits. It detects a change between two pages. It is not a security hash.
    static func fingerprint(_ bytes: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let text = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - text.count) + text
    }

    private func isObjectName(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.allSatisfy { $0.isHexDigit }
    }

    /// Runs one git call. `okCodes` lists the exit codes that count as a result.
    private func git(_ folder: String, _ arguments: [String], okCodes: Set<Int32> = [0]) -> Swift.Result<[UInt8], Fault> {
        let request = ProcessRequest(
            executable: gitPath,
            arguments: ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.quotepath=off", "-C", folder] + arguments,
            environment: environment.merging(["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"]) { _, new in new },
            timeoutMs: Self.timeoutMs, maxOutputBytes: Self.maxGitOutput)
        switch runner.run(request) {
        case .exited(let code, let stdout, _):
            if okCodes.contains(code) { return .success(stdout) }
            return .failure(.git("exit \(code)"))
        case .outputTooLarge: return .failure(.git("output too large"))
        case .timedOut: return .failure(.git("git did not answer in time"))
        case .signaled(let signal): return .failure(.git("git ended with signal \(signal)"))
        case .failedToStart(let text): return .failure(.git("git did not start: \(TextRules.singleLine(text, maxLength: 80))"))
        case .unknownExit: return .failure(.git("the end of git is not known"))
        }
    }
}
