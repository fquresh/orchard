import OrchCore

/// Rules that classify a shell command: a build or test run (a "check"), or a git commit.
///
/// Guarantees: each function is pure and total. It reads only the command text, and a strange text gives "no".
public enum CheckRules {
    /// The longest command that the rules read, in characters. Reason: a longer text is a script, not one command.
    public static let maxCommandCharacters = 4_096

    /// The programs whose first argument decides whether the command builds or tests.
    static let subcommandChecks: [String: Set<String>] = [
        "swift": ["build", "test"],
        "cargo": ["build", "test", "check", "nextest", "clippy"],
        "go": ["build", "test", "vet"],
        "npm": ["test", "t", "build", "run-script"],
        "pnpm": ["test", "t", "build"],
        "yarn": ["test", "build"],
        "bun": ["test", "build"],
        "deno": ["test"],
        "make": ["test", "check", "build", "all", "tests", "ci"],
        "gmake": ["test", "check", "build", "all", "tests", "ci"],
        "dotnet": ["build", "test"],
        "mix": ["test", "compile"],
        "bazel": ["build", "test"],
        "bazelisk": ["build", "test"],
        "flutter": ["test", "build"],
        "gradle": ["build", "test", "check"],
        "gradlew": ["build", "test", "check"],
        "mvn": ["test", "verify", "package", "install", "compile"],
        "rake": ["test", "spec"],
        "zig": ["build", "test"],
        "uv": ["run"],
        "poetry": ["run"],
    ]

    /// The programs that always build or test.
    static let alwaysChecks: Set<String> = [
        "xcodebuild", "pytest", "py.test", "jest", "vitest", "mocha", "tsc", "tox", "nox", "rspec", "phpunit", "ctest",
        "ninja", "nextest",
    ]

    /// The script names that build or test.
    static let checkScripts: Set<String> = [
        "test.sh", "tests.sh", "gate.sh", "build.sh", "check.sh", "ci.sh", "run-tests.sh", "run_tests.sh", "test", "build",
    ]

    /// The script names of `npm run` and its kin that build or test.
    static let runScripts: Set<String> = ["test", "build", "check", "ci", "typecheck", "test:unit", "test:e2e", "verify"]

    /// `true` when one part of the command builds or tests.
    public static func isCheck(_ command: String) -> Bool {
        segments(command).contains { isCheckSegment($0) }
    }

    private static func isCheckSegment(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        let program = TextRules.lastPathComponent(first)
        if alwaysChecks.contains(program) { return true }
        if checkScripts.contains(program) && (first.hasPrefix("./") || first.contains("/")) { return true }
        if program.hasPrefix("python"), words.count >= 3, words[1] == "-m", ["pytest", "unittest", "tox"].contains(words[2]) {
            return true
        }
        if ["npx", "bunx", "pnpx"].contains(program), words.count >= 2 {
            return isCheckSegment(Array(words.dropFirst()))
        }
        if ["uv", "poetry"].contains(program), words.count >= 3, words[1] == "run" {
            return isCheckSegment(Array(words.dropFirst(2)))
        }
        guard let subcommands = subcommandChecks[program] else { return false }
        if program.hasPrefix("make") || program == "gmake", words.count == 1 { return true }
        let arguments = words.dropFirst().filter { !$0.hasPrefix("-") }
        guard let sub = arguments.first else { return false }
        if ["npm", "pnpm", "yarn", "bun"].contains(program), sub == "run" || sub == "run-script" {
            return arguments.dropFirst().first.map { runScripts.contains($0) } ?? false
        }
        if ["yarn", "pnpm"].contains(program), runScripts.contains(sub) { return true }
        return subcommands.contains(sub)
    }

    /// The message of a `git commit` command, `""` when the command commits with no message that the rules can read,
    /// or `nil` when the command does not commit. `--dry-run` does not commit.
    public static func commitMessage(_ command: String) -> String? {
        for words in segments(command) {
            guard let first = words.first, TextRules.lastPathComponent(first) == "git" else { continue }
            var index = 1
            // Global options of git come before the subcommand.
            while index < words.count, words[index].hasPrefix("-") {
                let option = words[index]
                index += (option == "-C" || option == "-c" || option == "--git-dir" || option == "--work-tree") ? 2 : 1
            }
            guard index < words.count, words[index] == "commit" else { continue }
            let rest = Array(words[(index + 1)...])
            if rest.contains("--dry-run") { return nil }
            var j = 0
            while j < rest.count {
                let word = rest[j]
                if (word == "-m" || word == "--message") && j + 1 < rest.count { return messageLine(rest[j + 1]) }
                if word.hasPrefix("--message=") { return messageLine(String(word.dropFirst("--message=".count))) }
                if word.hasPrefix("-m") && word.count > 2 && !word.hasPrefix("--") { return messageLine(String(word.dropFirst(2))) }
                if word.hasPrefix("-") && !word.hasPrefix("--") && word.contains("m") && j + 1 < rest.count && word.last == "m" {
                    return messageLine(rest[j + 1])
                }
                j += 1
            }
            return ""
        }
        return nil
    }

    /// The subject of a commit from the output of `git commit`: `[main 1a2b3c4] Fix the login check`.
    public static func commitSubject(fromOutput text: String) -> String? {
        for line in text.split(whereSeparator: { $0.isNewline }).prefix(8) {
            let trimmed = line.drop { $0 == " " }
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let inside = trimmed[trimmed.index(after: trimmed.startIndex)..<close].split(separator: " ")
            guard let hash = inside.last, (4...40).contains(hash.count), hash.allSatisfy(\.isHexDigit) else { continue }
            let subject = ProgressText.oneLine(String(trimmed[trimmed.index(after: close)...]))
            if !subject.isEmpty { return subject }
        }
        return nil
    }

    /// The first line of a commit message. A heredoc form `$(cat <<'EOF' ... EOF)` gives its first text line.
    static func messageLine(_ raw: String) -> String {
        var lines = raw.split(whereSeparator: { $0.isNewline }).map { ProgressText.oneLine(String($0)) }.filter { !$0.isEmpty }
        if let first = lines.first, first.hasPrefix("$(") && first.contains("<<") { lines.removeFirst() }
        let line = lines.first ?? ""
        return line == "EOF" || line == ")" ? "" : line
    }

    // MARK: - Words

    /// The simple commands of a command line, each as a list of words with quotes removed.
    /// The separators are `&&`, `||`, `;`, `|` and a newline outside quotes. Leading `VAR=value` words,
    /// `time`, `env`, `nice` and `exec` are dropped, and a `cd` command is skipped.
    static func segments(_ command: String) -> [[String]] {
        let text = String(command.prefix(maxCommandCharacters))
        var result: [[String]] = []
        var words: [String] = []
        var word = ""
        var hasWord = false
        var quote: Character?
        var chars = Array(text)
        chars.append("\n")
        var i = 0
        func endWord() {
            if hasWord { words.append(word) }
            word = ""
            hasWord = false
        }
        func endSegment() {
            endWord()
            var cleaned = words
            while let first = cleaned.first,
                isAssignment(first) || ["time", "env", "nice", "exec", "command", "sudo", "caffeinate"].contains(first)
            {
                cleaned.removeFirst()
            }
            if let first = cleaned.first, first != "cd" { result.append(cleaned) }
            words = []
        }
        while i < chars.count {
            let c = chars[i]
            if let open = quote {
                if c == open {
                    quote = nil
                } else if c == "\\" && open == "\"" && i + 1 < chars.count {
                    word.append(chars[i + 1])
                    i += 1
                } else {
                    word.append(c)
                }
                i += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c
                hasWord = true
            case "\\":
                if i + 1 < chars.count {
                    word.append(chars[i + 1])
                    hasWord = true
                    i += 1
                }
            case " ", "\t":
                endWord()
            case "\n", ";":
                endSegment()
            case "&", "|":
                endSegment()
                if i + 1 < chars.count, chars[i + 1] == c { i += 1 }
            case "(", ")":
                endSegment()
            default:
                word.append(c)
                hasWord = true
            }
            i += 1
        }
        if quote != nil { endSegment() }
        return result
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex else { return false }
        return word[..<eq].allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }
}
