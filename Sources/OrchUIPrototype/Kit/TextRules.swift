// The text rules, section 6, as pure functions with tests.
import Foundation

/// Markdown to one plain line.
public nonisolated enum PlainText {
    /// The largest count of characters of a summary line. Reason: about 3 card widths, so a tooltip still helps.
    public static let limit = 160

    /// The first line of Markdown text that carries content, as plain text with no Markdown syntax.
    ///
    /// Guarantees:
    /// - A heading line, a fence, a rule, a table rule and an empty line are skipped.
    ///   A heading is used only when the text has no other line.
    /// - Emphasis marks, code marks, link targets, image targets, list markers, quote marks and HTML tags go.
    ///   The visible text of a link stays.
    /// - The result has no line end, no run of spaces and at most `limit` characters; a cut line ends with "...".
    public static func summary(_ markdown: String, limit: Int = limit) -> String {
        var firstHeading: String?
        var inFence = false
        for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence || line.isEmpty || isRule(line) { continue }
            if let heading = headingText(line) {
                if firstHeading == nil { firstHeading = heading }
                continue
            }
            let plain = inline(stripBlockMarker(line))
            // A line of emphasis only, such as "**Summary**", acts as a heading.
            if isEmphasisOnly(line) {
                if firstHeading == nil { firstHeading = plain }
                continue
            }
            if !plain.isEmpty { return cut(plain, limit: limit) }
        }
        return cut(firstHeading.map(inline) ?? "", limit: limit)
    }

    static func isRule(_ line: String) -> Bool {
        let marks = line.filter { !$0.isWhitespace }
        if marks.count >= 3, let first = marks.first, "-*_=".contains(first), marks.allSatisfy({ $0 == first }) {
            return true
        }
        // A table rule: "|---|:--:|".
        return line.hasPrefix("|") && line.allSatisfy { "|-: ".contains($0) }
    }

    static func headingText(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).first == " " else { return nil }
        return line.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
    }

    static func isEmphasisOnly(_ line: String) -> Bool {
        for mark in ["**", "__"] where line.hasPrefix(mark) && line.hasSuffix(mark) && line.count > 4 {
            let inner = line.dropFirst(2).dropLast(2)
            if !inner.contains(mark) { return true }
        }
        return false
    }

    static func stripBlockMarker(_ line: String) -> String {
        var text = Substring(line)
        while text.hasPrefix(">") { text = text.dropFirst().drop { $0 == " " } }
        for marker in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where text.hasPrefix(marker) {
            return String(text.dropFirst(marker.count))
        }
        let digits = text.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = text.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return String(rest.dropFirst(2)) }
        }
        if text.hasPrefix("|") {
            // A table row: the cells, joined with " · ".
            return text.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                .joined(separator: " · ")
        }
        return String(text)
    }

    /// Removes the inline syntax of one line.
    static func inline(_ line: String) -> String {
        var out = ""
        var chars = Array(line)
        var i = 0
        // Links and images: "[text](target)" and "![alt](target)" keep only the text.
        var linked = ""
        while i < chars.count {
            let c = chars[i]
            if c == "!" && i + 1 < chars.count && chars[i + 1] == "[" {
                i += 1
                continue
            }
            if c == "[", let close = chars[i...].firstIndex(of: "]"), close + 1 < chars.count, chars[close + 1] == "(",
                let end = chars[(close + 1)...].firstIndex(of: ")")
            {
                linked += String(chars[(i + 1)..<close])
                i = end + 1
                continue
            }
            if c == "<", let end = chars[i...].firstIndex(of: ">"), end - i < 40,
                chars[(i + 1)..<end].allSatisfy({ $0.isLetter || $0 == "/" || $0 == " " || $0 == "=" || $0 == "\"" })
            {
                // An HTML tag such as "<br>" or "</b>".
                i = end + 1
                continue
            }
            linked.append(c)
            i += 1
        }
        chars = Array(linked)
        i = 0
        while i < chars.count {
            let c = chars[i]
            // Emphasis and code marks. A "*" or "_" inside a word (snake_case, 2*3) stays.
            if c == "`" || c == "~" && i + 1 < chars.count && chars[i + 1] == "~" {
                i += c == "~" ? 2 : 1
                continue
            }
            if c == "*" || c == "_" {
                let before = i > 0 ? chars[i - 1] : " "
                let after = i + 1 < chars.count ? chars[i + 1] : " "
                let inWord = (before.isLetter || before.isNumber) && (after.isLetter || after.isNumber)
                if !inWord {
                    i += 1
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func cut(_ text: String, limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(max(1, limit))) + "..."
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
        /// `true` when the user set the session name. A name that the harness made up is used only when it is not generated.
        public var nameIsUserSet: Bool
        /// The goal of the progress record.
        public var goal: String?
        /// The first user prompt (the request of the progress record).
        public var request: String?
        /// The working folder.
        public var cwd: String?
        /// The harness label, for example "Claude Code".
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
    /// then the folder name, then the harness with the pid. Each candidate goes through `PlainText.summary` first.
    public static func title(_ input: Input) -> String {
        let name = clean(input.sessionName)
        if let name, input.nameIsUserSet || !isGenerated(name) { return name }
        if let goal = clean(input.goal) { return goal }
        if let request = clean(input.request) { return request }
        if let cwd = input.cwd, let folder = cwd.split(separator: "/").last.map(String.init), !folder.isEmpty {
            return folder
        }
        return input.pid.map { "\(input.harness) \($0)" } ?? input.harness
    }

    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = PlainText.summary(text, limit: limit)
        return line.isEmpty ? nil : line
    }

    /// `true` for a name that a harness made up: lower-case words joined with "-" and a number at the end,
    /// for example "research-57" or "api-tests-16", or a name of hex digits of 8 or more.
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

/// The number formats of the card.
public nonisolated enum NumberText {
    /// The context as a share of the limit: "41%". With no limit: the token count, "82k".
    public static func context(tokens: Int64, limit: Int64?) -> String {
        guard let limit, limit > 0 else { return compact(tokens) }
        return "\(min(999, max(0, tokens) * 100 / limit))%"
    }

    /// A count with at most 3 digits and a unit: "999", "1.2k", "214k", "9.4M".
    public static func compact(_ count: Int64) -> String {
        let value = max(0, count)
        if value < 1_000 { return "\(value)" }
        let units: [(Int64, String)] = [(1_000, "k"), (1_000_000, "M"), (1_000_000_000, "B")]
        for (index, (base, unit)) in units.enumerated() {
            let next = index + 1 < units.count ? units[index + 1].0 : Int64.max
            guard value < next else { continue }
            let whole = value / base
            if whole < 10 {
                let tenth = (value % base) * 10 / base
                return tenth == 0 ? "\(whole)\(unit)" : "\(whole).\(tenth)\(unit)"
            }
            return "\(whole)\(unit)"
        }
        return "\(value)"
    }

    /// An age in one unit: "45s", "12m", "5h", "3d".
    public static func age(seconds: Int64) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        if s < 3_600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3_600)h" }
        return "\(s / 86_400)d"
    }
}
