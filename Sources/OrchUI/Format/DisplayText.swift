// the context share (T3) and the plan counts (T6). Each function is pure and runs off the main actor.
// The inline Markdown rules come from `ProgressText` of OrchCore, so the daemon and the app strip text the same way.
import Foundation
import OrchCore

/// The display text rules of the app.
public nonisolated enum DisplayText {
    /// The largest count of characters of a summary line. Reason: about 3 card widths, so a tooltip still helps.
    public static let summaryLimit = 160

    /// The first line of Markdown text that carries content, as plain text with no Markdown syntax (rule T1).
    ///
    /// Guarantees:
    /// - A heading, a fence, a rule, a table rule, an empty line and a line of emphasis only ("**Summary**") are skipped.
    ///   Such a heading is used only when the text has no other line.
    /// - Emphasis, code marks, link targets, image targets, list markers, quote marks and HTML tags go.
    ///   The visible text of a link stays.
    /// - A raw MCP tool name (`mcp__server__tool`) becomes "server tool".
    /// - The result is one line with no control or format character, and at most `limit` characters.
    public static func summary(_ markdown: String, limit: Int = summaryLimit) -> String {
        var fallback: String?
        var inFence = false
        for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence || line.isEmpty || isRule(line) { continue }
            if isHeading(line) || isEmphasisOnly(line) {
                if fallback == nil { fallback = plainLine(line) }
                continue
            }
            let plain = plainLine(line)
            if !plain.isEmpty { return finish(plain, limit: limit) }
        }
        return finish(fallback ?? "", limit: limit)
    }

    /// `summary`, with `nil` for an absent text and for a text with no content.
    public static func summaryIfAny(_ markdown: String?, limit: Int = summaryLimit) -> String? {
        guard let markdown else { return nil }
        let line = summary(markdown, limit: limit)
        return line.isEmpty ? nil : line
    }

    /// One plain line of untrusted text that is not Markdown, for example a path or a command:
    /// `Format.display`, the MCP rule, and the cut.
    public static func plain(_ text: String, limit: Int = summaryLimit) -> String {
        finish(Format.display(text, limit: limit + 1), limit: limit)
    }

    private static func finish(_ line: String, limit: Int) -> String {
        let clean = readableToolNames(abbreviatingHomes(Format.display(line, limit: Format.displayLimit)))
        return ProgressText.cut(clean, maxCharacters: max(1, limit))
    }

    /// The largest count of characters of a detail text. Reason: a tooltip of about 12 lines of 80 characters.
    public static let detailLimit = 1_000
    /// The largest count of lines of a detail text. Reason: a taller tooltip covers the inspector.
    public static let detailLines = 12

    /// The whole Markdown text as plain lines, for a tooltip: each content line as `summary` makes it.
    ///
    /// Guarantees: at most `detailLines` lines and `limit` characters; no empty line, fence, rule or Markdown syntax;
    /// each home folder shows as `~`. An empty text gives `nil`.
    public static func detail(_ markdown: String?, limit: Int = detailLimit) -> String? {
        guard let markdown else { return nil }
        var lines: [String] = []
        var inFence = false
        for raw in markdown.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence || line.isEmpty || isRule(line) { continue }
            let plain = finish(plainLine(line), limit: limit)
            if !plain.isEmpty { lines.append(plain) }
            if lines.count == detailLines { break }
        }
        let text = ProgressText.cut(lines.joined(separator: "\n"), maxCharacters: max(1, limit))
        return text.isEmpty ? nil : text
    }

    /// The home folders in a text as `~`: "/Users/<name>" and "/home/<name>" at the start of a path.
    ///
    /// Guarantees: only a path that starts at the start of the text or after a character that cannot be part of a
    /// path changes, so "a/Users/b" stays. "/Users/Shared" is not a home folder and stays.
    /// Reason: a prompt or a milestone names files with their full path, and the user name adds nothing (fault 4).
    public static func abbreviatingHomes(_ text: String) -> String {
        guard text.contains("/Users/") || text.contains("/home/") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if let end = homeEnd(in: text, at: index) {
                out.append("~")
                index = end
            } else {
                out.append(text[index])
                index = text.index(after: index)
            }
        }
        return out
    }

    /// The end of a home folder that starts at `index`, or `nil`.
    private static func homeEnd(in text: String, at index: String.Index) -> String.Index? {
        guard text[index] == "/" else { return nil }
        if index > text.startIndex {
            let before = text[text.index(before: index)]
            if before.isLetter || before.isNumber || "/._-~".contains(before) { return nil }
        }
        let rest = text[index...]
        let roots = ["/Users/", "/home/"]
        guard let root = roots.first(where: { rest.hasPrefix($0) }) else { return nil }
        let nameStart = text.index(index, offsetBy: root.count)
        var end = nameStart
        while end < text.endIndex, !text[end].isWhitespace, !"/\"'`)]>,;:".contains(text[end]) {
            end = text.index(after: end)
        }
        let name = text[nameStart..<end]
        guard !name.isEmpty, name != "Shared" else { return nil }
        return end
    }

    /// One Markdown line as plain text: the table cells joined with " · ", the HTML tags removed,
    /// and the inline rules of `ProgressText.plainText`.
    private static func plainLine(_ line: String) -> String {
        var text = Substring(line)
        while text.hasPrefix(">") { text = text.dropFirst().drop { $0 == " " } }
        if text.hasPrefix("|") {
            let cells = text.split(separator: "|").map { ProgressText.oneLine(ProgressText.plainText(String($0))) }
            return cells.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return ProgressText.oneLine(ProgressText.plainText(removingTags(String(text))))
    }

    /// The longest HTML tag that the strip removes. Reason: a longer run between "<" and ">" is text, such as "a < b > c".
    static let maxTagLength = 40

    /// Removes HTML tags such as `<br>`, `</b>` and `<img src="x">`. A "<" that opens no tag stays.
    static func removingTags(_ line: String) -> String {
        guard line.contains("<") else { return line }
        var out = ""
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if character == "<", let close = line[index...].firstIndex(of: ">"),
                line.distance(from: index, to: close) <= maxTagLength
            {
                let inner = line[line.index(after: index)..<close]
                if let first = inner.first, first.isLetter || first == "/",
                    inner.allSatisfy({ $0.isLetter || $0.isNumber || " /=\"'-_.:".contains($0) })
                {
                    index = line.index(after: close)
                    continue
                }
            }
            out.append(character)
            index = line.index(after: index)
        }
        return out
    }

    static func isRule(_ line: String) -> Bool {
        let marks = line.filter { !$0.isWhitespace }
        if marks.count >= 3, let first = marks.first, "-*_=".contains(first), marks.allSatisfy({ $0 == first }) {
            return true
        }
        // A table rule: "|---|:--:|".
        return line.contains("-") && line.allSatisfy { "|-: ".contains($0) }
    }

    static func isHeading(_ line: String) -> Bool {
        let hashes = line.prefix { $0 == "#" }
        return (1...6).contains(hashes.count) && (line.count == hashes.count || line.dropFirst(hashes.count).first == " ")
    }

    static func isEmphasisOnly(_ line: String) -> Bool {
        for mark in ["**", "__"] where line.hasPrefix(mark) && line.hasSuffix(mark) && line.count > 4 {
            if !line.dropFirst(2).dropLast(2).contains(mark) { return true }
        }
        return false
    }

    /// Each raw MCP tool name in the text as words: `mcp__github__create_issue` gives "github create_issue".
    /// Rule: the screen never shows a raw tool name of the form `mcp__x__y`.
    public static func readableToolNames(_ text: String) -> String {
        guard text.contains("mcp__") else { return text }
        var words: [String] = []
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            guard word.hasPrefix("mcp__") else {
                words.append(String(word))
                continue
            }
            let parts = word.dropFirst(5).split(separator: "_", maxSplits: 1, omittingEmptySubsequences: true)
            let server = parts.first.map(String.init) ?? ""
            let tool = parts.count > 1 ? parts[1].drop { $0 == "_" } : ""
            words.append([server, String(tool)].filter { !$0.isEmpty }.joined(separator: " "))
        }
        return words.joined(separator: " ")
    }

    // MARK: - Numbers

    /// The context as a share of the model limit (rule T3): "41%". With no limit: the token count, "82k".
    public static func context(tokens: Int64, limit: Int64?) -> String {
        guard let limit, limit > 0 else { return Format.tokens(tokens) }
        return "\(min(999, max(0, tokens) * 100 / limit))%"
    }

    /// A plain integer with a thousands separator (rule T5): "48,210". The separator is fixed, so a test gives one text.
    public static func integer(_ value: Int) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return value < 0 ? "-" + out : out
    }
}

/// The title of an agent.
public nonisolated enum TitleRule {
    /// The largest count of characters of a title. Reason: one card line at the smallest card width of 300 pt.
    public static let limit = 60

    /// The inputs of the rule. Each one is untrusted daemon text and can be absent.
    public struct Input: Sendable {
        /// The session name, for example from `/rename` or the herdr pane name.
        public var sessionName: String?
        /// `true` when the user set the session name. A user name wins even when it looks generated.
        public var nameIsUserSet: Bool
        /// The goal of the progress record.
        public var goal: String?
        /// The first user prompt.
        public var request: String?
        /// The working folder.
        public var cwd: String?
        /// The harness name, for example "Claude Code".
        public var harness: String
        /// The process id.
        public var pid: Int64?

        /// Creates the input.
        public init(
            sessionName: String? = nil, nameIsUserSet: Bool = false, goal: String? = nil, request: String? = nil,
            cwd: String? = nil, harness: String, pid: Int64? = nil
        ) {
            self.sessionName = sessionName
            self.nameIsUserSet = nameIsUserSet
            self.goal = goal
            self.request = request
            self.cwd = cwd
            self.harness = harness
            self.pid = pid
        }
    }

    /// The title: a user name, then a name that is not generated, then the goal, then the first prompt,
    /// then the folder name, then the harness with the pid. Each candidate goes through `DisplayText.summary`.
    public static func title(_ input: Input) -> String {
        let name = DisplayText.summaryIfAny(input.sessionName, limit: limit)
        if let name, input.nameIsUserSet || !isGenerated(name) { return name }
        if let goal = DisplayText.summaryIfAny(input.goal, limit: limit) { return goal }
        if let request = DisplayText.summaryIfAny(input.request, limit: limit) { return request }
        if let folder = Format.lastFolder(input.cwd) { return DisplayText.plain(folder, limit: limit) }
        return input.pid.map { "\(input.harness) \($0)" } ?? input.harness
    }

    /// `true` for a name that a harness made up: lower-case words joined with "-" and a number at the end,
    /// for example "research-57" or "api-tests-16", or a name of 8 or more hex digits.
    public static func isGenerated(_ name: String) -> Bool {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count >= 2, let last = parts.last, !last.isEmpty, last.allSatisfy(\.isNumber),
            parts.dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLowercase || $0.isNumber } })
        {
            return true
        }
        return name.count >= 8 && name.allSatisfy(\.isHexDigit)
    }
}
