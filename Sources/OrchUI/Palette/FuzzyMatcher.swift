// The fuzzy score of the command palette. Pure code: no UI, no clock, no state.
// The method is the one of fzf (a forward pass, a backward pass, a score from the match positions),
// with a 64 bit letter mask that rejects most non-matches before any scan.
import Foundation

/// A text that is ready for fast matching: lower-case scalars, a bonus for each position, and a letter mask.
///
/// Build it once when the data changes, never once for each key stroke.
public nonisolated struct FuzzyText: Sendable, Equatable {
    /// The lower-case scalars of the text.
    let scalars: [UInt32]
    /// The score bonus of a match at each position. It depends on the character before the position.
    let bonuses: [Int16]
    /// One bit for each letter, digit and other character class. A query matches only when its bits are a subset.
    let mask: UInt64

    /// The count of scalars. Texts above `FuzzyMatcher.maxTextLength` scalars are cut.
    public var count: Int { scalars.count }
    /// `true` for an empty text.
    public var isEmpty: Bool { scalars.isEmpty }

    /// Prepares a text. Text beyond `FuzzyMatcher.maxTextLength` scalars is ignored.
    public init(_ text: String) {
        var scalars: [UInt32] = []
        var bonuses: [Int16] = []
        scalars.reserveCapacity(min(text.unicodeScalars.count, FuzzyMatcher.maxTextLength))
        bonuses.reserveCapacity(scalars.capacity)
        var previous = FuzzyMatcher.CharClass.boundary
        var mask: UInt64 = 0
        for scalar in text.unicodeScalars {
            if scalars.count >= FuzzyMatcher.maxTextLength { break }
            let current = FuzzyMatcher.charClass(scalar)
            bonuses.append(FuzzyMatcher.bonus(previous: previous, current: current))
            let lower = FuzzyMatcher.lowercase(scalar)
            scalars.append(lower)
            mask |= FuzzyMatcher.maskBit(lower)
            previous = current
        }
        self.scalars = scalars
        self.bonuses = bonuses
        self.mask = mask
    }
}

/// One word of a query, in the form that the matcher needs.
public nonisolated struct FuzzyToken: Sendable, Equatable {
    /// The lower-case scalars of the word.
    let scalars: [UInt32]
    /// The letter mask of the word.
    let mask: UInt64
    /// The word as the user typed it.
    public let text: String

    /// Prepares one word. An empty word matches nothing and is not valid for a query.
    public init(_ text: String) {
        self.text = text
        var scalars: [UInt32] = []
        var mask: UInt64 = 0
        for scalar in text.unicodeScalars {
            let lower = FuzzyMatcher.lowercase(scalar)
            scalars.append(lower)
            mask |= FuzzyMatcher.maskBit(lower)
        }
        self.scalars = scalars
        self.mask = mask
    }
}

/// A query of 0 or more words. A text matches when each word matches in order, as a subsequence.
public nonisolated struct FuzzyQuery: Sendable, Equatable {
    /// The words, in the order of typing. At most `FuzzyMatcher.maxTokens`.
    public let tokens: [FuzzyToken]

    /// Splits the text at white space. Words beyond `FuzzyMatcher.maxTokens` and scalars beyond
    /// `FuzzyMatcher.maxTokenLength` in a word are dropped, so a pasted text cannot make the search slow.
    public init(_ text: String) {
        var tokens: [FuzzyToken] = []
        var word = String.UnicodeScalarView()
        func flush() {
            if !word.isEmpty, tokens.count < FuzzyMatcher.maxTokens {
                tokens.append(FuzzyToken(String(word)))
            }
            word = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                flush()
            } else if word.count < FuzzyMatcher.maxTokenLength {
                word.append(scalar)
            }
        }
        flush()
        self.tokens = tokens
    }

    /// `true` when the query has no word. Every text matches an empty query.
    public var isEmpty: Bool { tokens.isEmpty }
}

/// The result of one match: the score and the matched positions.
public nonisolated struct FuzzyMatch: Sendable, Equatable {
    /// The score. A higher score is a better match. It can be negative.
    public let score: Int
    /// The positions of the matched scalars in the text, in ascending order. Empty when not requested.
    public let positions: [Int]
}

/// The fuzzy matcher.
///
/// Guarantees:
/// - `match` returns a result exactly when the word is a subsequence of the text, ignoring case, within the span limit.
/// - The score of a match at a word start, after a separator or on a camel-case hump is higher than the score
///   of the same letters in the middle of a word.
/// - Consecutive letters score higher than letters with gaps.
/// - A word whose letters lie wider than `maxSpan(forWordLength:)` apart does not match, so a short word finds no noise.
/// - The cost of one match is linear in the text length.
public nonisolated enum FuzzyMatcher {
    /// The longest text that the matcher reads, in scalars. Reason: a goal can be a whole prompt, and the
    /// first 256 scalars hold the words that a user types to find it.
    public static let maxTextLength = 256
    /// The most words of a query. Reason: a longer query is a paste, not a search.
    public static let maxTokens = 6
    /// The longest word of a query, in scalars.
    public static let maxTokenLength = 48

    /// The widest span that a word may cover in a text, in scalars: 3 times the word length plus 12.
    /// Reason: with no limit, the word "ap" matches each goal that has an "a" and later a "p", and the list fills with
    /// noise. A span of 3n + 12 keeps abbreviations ("ffa" for "Fix flaky auth" spans 12) and drops scattered letters.
    static func maxSpan(forWordLength length: Int) -> Int { length * 3 + 12 }

    // The values follow fzf (algo.go), so the ranking feels the same as the tools that people know.
    static let scoreMatch = 16
    static let scoreGapStart = -3
    static let scoreGapExtension = -1
    static let bonusBoundary = 8
    static let bonusCamel = 7
    static let bonusConsecutive = 4
    static let bonusFirstScalarMultiplier = 2
    /// The score that an exact match of the whole text gets on top. Reason: "main" must rank "main" above "maintenance".
    static let bonusWholeText = 24
    /// The score that a match at the start of the text gets on top.
    static let bonusPrefix = 12

    enum CharClass { case boundary, lower, upper, digit, other }

    static func charClass(_ scalar: Unicode.Scalar) -> CharClass {
        let value = scalar.value
        if value < 128 {
            switch value {
            case 0x61...0x7A: return .lower
            case 0x41...0x5A: return .upper
            case 0x30...0x39: return .digit
            default: return .boundary
            }
        }
        if scalar.properties.isLowercase { return .lower }
        if scalar.properties.isUppercase { return .upper }
        if scalar.properties.numericType != nil { return .digit }
        if scalar.properties.isAlphabetic { return .other }
        // The "›" of "repo › branch", the "·" separator and other symbols or marks.
        return .boundary
    }

    static func bonus(previous: CharClass, current: CharClass) -> Int16 {
        if current == .boundary { return 0 }
        switch previous {
        case .boundary: return Int16(bonusBoundary)
        case .lower where current == .upper: return Int16(bonusCamel)
        case .lower where current == .digit: return Int16(bonusCamel)
        default: return 0
        }
    }

    static func lowercase(_ scalar: Unicode.Scalar) -> UInt32 {
        let value = scalar.value
        if value < 128 { return (0x41...0x5A).contains(value) ? value + 32 : value }
        // Non-ASCII: the first scalar of the lower-case mapping. Rare, so the cost does not matter.
        return scalar.properties.lowercaseMapping.unicodeScalars.first?.value ?? value
    }

    /// One of 64 bits for a scalar: 26 letters, 10 digits, 28 buckets for each other scalar.
    static func maskBit(_ lower: UInt32) -> UInt64 {
        switch lower {
        case 0x61...0x7A: return 1 << UInt64(lower - 0x61)
        case 0x30...0x39: return 1 << UInt64(26 + lower - 0x30)
        default: return 1 << UInt64(36 + lower % 28)
        }
    }

    /// Matches one word against one text.
    ///
    /// - Parameters:
    ///   - token: the word.
    ///   - text: the prepared text.
    ///   - wantPositions: `true` to fill `FuzzyMatch.positions`. The score is the same either way.
    /// - Returns: the match, or `nil` when the word is not a subsequence of the text.
    public static func match(_ token: FuzzyToken, in text: FuzzyText, wantPositions: Bool = false) -> FuzzyMatch? {
        let pattern = token.scalars
        let count = pattern.count
        let length = text.scalars.count
        if count == 0 || count > length { return nil }
        if token.mask & ~text.mask != 0 { return nil }
        return text.scalars.withUnsafeBufferPointer { chars in
            pattern.withUnsafeBufferPointer { word in
                text.bonuses.withUnsafeBufferPointer { bonuses in
                    scan(word, chars, bonuses, wantPositions: wantPositions)
                }
            }
        }
    }

    private static func scan(
        _ word: UnsafeBufferPointer<UInt32>, _ chars: UnsafeBufferPointer<UInt32>,
        _ bonuses: UnsafeBufferPointer<Int16>, wantPositions: Bool
    ) -> FuzzyMatch? {
        let count = word.count
        let length = chars.count
        let limit = maxSpan(forWordLength: count)
        var positions = [Int](repeating: 0, count: count)
        var from = 0
        // Each round finds the tightest match that ends first, from `from`. When that match is too wide,
        // the next round starts after its first letter, because a tighter match can come later in the text.
        while from + count <= length {
            // Forward pass: the earliest end of a match.
            var index = 0
            var end = -1
            var position = from
            while position < length {
                if chars[position] == word[index] {
                    index += 1
                    if index == count {
                        end = position
                        break
                    }
                }
                position += 1
            }
            if end < 0 { return nil }
            // Backward pass: from that end, the tightest start.
            index = count - 1
            position = end
            while position >= from {
                if chars[position] == word[index] {
                    positions[index] = position
                    if index == 0 { break }
                    index -= 1
                }
                position -= 1
            }
            if end - positions[0] + 1 <= limit {
                let value = score(positions, bonuses, length: length, count: count)
                return FuzzyMatch(score: value, positions: wantPositions ? positions : [])
            }
            from = positions[0] + 1
        }
        return nil
    }

    private static func score(_ positions: [Int], _ bonuses: UnsafeBufferPointer<Int16>, length: Int, count: Int) -> Int {
        var score = 0
        var chunkBonus = 0
        var previous = -2
        for (offset, position) in positions.enumerated() {
            var bonus = Int(bonuses[position])
            if position == previous + 1 {
                // A consecutive letter takes the best of: its own bonus, the bonus of the chunk start,
                // and the consecutive bonus. So "main" in "main-loop" keeps the word start bonus on each letter.
                bonus = max(bonus, chunkBonus, bonusConsecutive)
            } else {
                chunkBonus = bonus
                if offset > 0 {
                    let gap = position - previous - 1
                    score += scoreGapStart + scoreGapExtension * (gap - 1)
                }
            }
            if offset == 0 { bonus *= bonusFirstScalarMultiplier }
            score += scoreMatch + bonus
            previous = position
        }
        if positions[0] == 0 { score += bonusPrefix }
        if count == length { score += bonusWholeText }
        // A shorter text ranks above a longer one with the same match. The cap keeps a long goal from losing to noise.
        score -= min(length - count, 32) / 4
        return score
    }

    /// Matches each word of the query against the text. Each word must match.
    ///
    /// - Returns: the sum of the scores and the positions of all words (sorted, with no duplicates),
    ///   or `nil` when a word does not match. An empty query gives `nil`.
    public static func match(_ query: FuzzyQuery, in text: FuzzyText, wantPositions: Bool = false) -> FuzzyMatch? {
        if query.isEmpty { return nil }
        var total = 0
        var positions: [Int] = []
        for token in query.tokens {
            guard let found = match(token, in: text, wantPositions: wantPositions) else { return nil }
            total += found.score
            positions.append(contentsOf: found.positions)
        }
        if wantPositions { positions = Array(Set(positions)).sorted() }
        return FuzzyMatch(score: total, positions: positions)
    }
}
