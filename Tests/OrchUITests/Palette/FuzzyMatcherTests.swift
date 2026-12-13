// The fuzzy score: which texts match, how they rank, and which positions they give.
import Testing

@testable import OrchUI

@Suite("FuzzyMatcher")
struct FuzzyMatcherTests {
    private func score(_ word: String, _ text: String) -> Int? {
        FuzzyMatcher.match(FuzzyToken(word), in: FuzzyText(text))?.score
    }

    @Test("a word matches only as a subsequence, ignoring case")
    func subsequence() {
        #expect(score("auth", "Fix flaky auth tests") != nil)
        #expect(score("ffa", "Fix flaky auth tests") != nil)
        #expect(score("AUTH", "fix auth") != nil)
        #expect(score("htua", "fix auth") == nil)
        #expect(score("authx", "fix auth") == nil)
        #expect(score("x", "") == nil)
        #expect(score("", "abc") == nil)
        // A word longer than the text cannot match.
        #expect(score("abcd", "abc") == nil)
    }

    @Test("letters that lie far apart do not match")
    func spanLimit() {
        // "ap": the "a" and the "p" are 40 scalars apart, over the limit of 3 * 2 + 12 = 18.
        let far = "a" + String(repeating: "x", count: 40) + "p"
        #expect(score("ap", far) == nil)
        #expect(score("ap", "a" + String(repeating: "x", count: 10) + "p") != nil)
        // An abbreviation of 3 words stays inside the limit.
        #expect(score("ffa", "Fix flaky auth tests") != nil)
        #expect(FuzzyMatcher.maxSpan(forWordLength: 2) == 18)
        // A tight match later in the text counts, also when an earlier pair of letters lies too far apart.
        let later = FuzzyText("a" + String(repeating: "x", count: 40) + "ap")
        let match = FuzzyMatcher.match(FuzzyToken("ap"), in: later, wantPositions: true)
        #expect(match?.positions == [41, 42])
    }

    @Test("a word start ranks above the middle of a word")
    func wordStartBeatsMiddle() throws {
        let start = try #require(score("bill", "billing api"))
        let middle = try #require(score("bill", "rebilling api"))
        #expect(start > middle)
        let afterSeparator = try #require(score("ap", "billing-api"))
        let inside = try #require(score("ap", "billing-xapi"))
        #expect(afterSeparator > inside)
    }

    @Test("a camel-case hump counts as a word start")
    func camelCase() throws {
        let hump = try #require(score("fs", "FleetStore"))
        let plain = try #require(score("fs", "fleetstore"))
        #expect(hump > plain)
    }

    @Test("consecutive letters rank above letters with gaps")
    func consecutive() throws {
        let together = try #require(score("main", "x main"))
        let apart = try #require(score("main", "x m-a-i-n"))
        #expect(together > apart)
    }

    @Test("an exact text ranks above a longer text, and a prefix above an infix")
    func exactAndPrefix() throws {
        let exact = try #require(score("main", "main"))
        let longer = try #require(score("main", "maintenance"))
        let infix = try #require(score("main", "domain-main-x"))
        #expect(exact > longer)
        #expect(longer > infix || exact > infix)
        let prefix = try #require(score("fix", "fix tests"))
        let later = try #require(score("fix", "the fix tests"))
        #expect(prefix > later)
    }

    @Test("the backward pass finds the tight match, not the first letters")
    func tightMatch() throws {
        let match = try #require(FuzzyMatcher.match(FuzzyToken("ab"), in: FuzzyText("a____ab"), wantPositions: true))
        #expect(match.positions == [5, 6])
    }

    @Test("positions are returned only when asked, and the score does not change")
    func positions() throws {
        let text = FuzzyText("Fix flaky auth")
        let plain = try #require(FuzzyMatcher.match(FuzzyToken("fla"), in: text))
        let with = try #require(FuzzyMatcher.match(FuzzyToken("fla"), in: text, wantPositions: true))
        #expect(plain.positions.isEmpty)
        #expect(with.positions == [4, 5, 6])
        #expect(plain.score == with.score)
    }

    @Test("each word of a query must match, and the positions merge")
    func multiWord() throws {
        let text = FuzzyText("billing-api main laptop")
        let match = try #require(FuzzyMatcher.match(FuzzyQuery("api laptop"), in: text, wantPositions: true))
        #expect(match.positions == [8, 9, 10, 17, 18, 19, 20, 21, 22])
        #expect(FuzzyMatcher.match(FuzzyQuery("api worker"), in: text) == nil)
        #expect(FuzzyMatcher.match(FuzzyQuery("   "), in: text) == nil)
    }

    @Test("the query keeps at most 6 words of 48 scalars")
    func queryLimits() {
        let many = FuzzyQuery("a b c d e f g h i")
        #expect(many.tokens.count == FuzzyMatcher.maxTokens)
        let long = FuzzyQuery(String(repeating: "x", count: 500))
        #expect(long.tokens.first?.scalars.count == FuzzyMatcher.maxTokenLength)
        #expect(FuzzyQuery("  one \t two\n").tokens.map(\.text) == ["one", "two"])
    }

    @Test("a text is cut at 256 scalars")
    func longText() {
        let text = FuzzyText(String(repeating: "a", count: 1_000) + "z")
        #expect(text.count == FuzzyMatcher.maxTextLength)
        #expect(FuzzyMatcher.match(FuzzyToken("z"), in: text) == nil)
    }

    @Test("non-ASCII text matches and folds case")
    func unicode() {
        #expect(score("über", "Über-Test") != nil)
        #expect(score("test", "repo › Test") != nil)
        // The separator "›" gives the next word a boundary bonus.
        #expect(score("t", "repo › Test") ?? 0 > score("t", "repo ›xTest") ?? 0)
    }

    @Test("the letter mask rejects a word with a letter that the text lacks")
    func mask() {
        let text = FuzzyText("abc")
        #expect(FuzzyToken("abd").mask & ~text.mask != 0)
        #expect(FuzzyToken("cab").mask & ~text.mask == 0)
    }
}
