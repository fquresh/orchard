import OrchCore

/// Rules that find a hidden prompt of a child process in terminal text.
///
/// Guarantees: each function is pure and total. It reads at most `AttentionThresholds.maxTailCharacters`
/// from the end of the text, so an untrusted text of any size is safe.
public enum PromptRules {
    /// The kind of a hidden prompt.
    public enum Kind: Sendable, Equatable {
        /// The child asks for a secret: a password, a passphrase or a PIN.
        case password
        /// The child waits for other keyboard input: a yes or no, or a key.
        case stdin
    }

    /// A prompt and the line that shows it.
    public struct Match: Sendable, Equatable {
        /// The kind.
        public var kind: Kind
        /// The last line of the text, with control sequences removed.
        public var line: String
    }

    /// The end of a line that asks for a yes or no, in lower case.
    static let yesNoSuffixes = ["[y/n]", "[y/n]?", "(y/n)", "(y/n)?", "[yes/no]", "(yes/no)", "(yes/no)?", "(yes/no/[fingerprint])", "(yes/no/[fingerprint])?"]

    /// The prompt at the end of `text`, or `nil` when the last line is no prompt.
    public static func classify(_ text: String) -> Match? {
        guard let line = lastLine(of: text) else { return nil }
        let lower = line.lowercased()
        if lower.hasSuffix(":") {
            // The keyword sits in the part after the previous colon, as in the pattern `(password|passphrase|pin)[^:]*:\s*$`.
            let body = lower.dropLast()
            let segment = body.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            if segment.contains("password") || segment.contains("passphrase") || containsWord("pin", in: segment) {
                return Match(kind: .password, line: line)
            }
        }
        if yesNoSuffixes.contains(where: { lower.hasSuffix($0) }) || lower.contains("press any key") {
            return Match(kind: .stdin, line: line)
        }
        return nil
    }

    /// The last non-empty line of the end of `text`. A carriage return keeps the text after it. Escape sequences go away.
    public static func lastLine(of text: String) -> String? {
        let tail = String(text.suffix(AttentionThresholds.maxTailCharacters))
        let clean = stripEscapes(tail)
        for rawLine in clean.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" }).reversed() {
            let overwritten = rawLine.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\r" }).last ?? rawLine
            let line = ProgressText.oneLine(String(overwritten))
            if !line.isEmpty { return line }
        }
        return nil
    }

    /// The text with each CSI sequence (`ESC [ ... final byte`) and each other `ESC` plus one character removed.
    static func stripEscapes(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\u{1B}" else {
                out.append(scalar)
                continue
            }
            guard let next = iterator.next() else { break }
            if next == "[" {
                while let code = iterator.next() {
                    if code.value >= 0x40 && code.value <= 0x7E { break }
                }
            }
        }
        return String(out)
    }

    private static func containsWord(_ word: String, in text: String) -> Bool {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0 == word }
    }
}
