import OrchardDaemonCore
import Testing

@Suite("Terminal input decoder")
struct TerminalInputTests {
    private func decode(_ text: String) -> [PaneInput] {
        var decoder = TerminalInputDecoder()
        return decoder.decode(Array(text.utf8))
    }

    @Test("text and the usual keys")
    func basics() {
        #expect(decode("ls -la") == [.text("ls -la")])
        #expect(decode("ab\rcd") == [.text("ab"), .key("enter"), .text("cd")])
        #expect(decode("\t") == [.key("tab")])
        #expect(decode("\u{7F}") == [.key("backspace")])
        #expect(decode("\u{03}") == [.key("ctrl+c")])
        #expect(decode("\u{04}") == [.key("ctrl+d")])
        #expect(decode("\u{1B}") == [.key("esc")])
        #expect(decode("héllo ✓") == [.text("héllo ✓")])
    }

    @Test("arrows, home, end and paging keys")
    func cursorKeys() {
        #expect(decode("\u{1B}[A\u{1B}[B\u{1B}[C\u{1B}[D") == [.key("up"), .key("down"), .key("right"), .key("left")])
        #expect(decode("\u{1B}OA\u{1B}OD") == [.key("up"), .key("left")])
        #expect(decode("\u{1B}[H\u{1B}[F") == [.key("home"), .key("end")])
        #expect(decode("\u{1B}[3~") == [.key("delete")])
        #expect(decode("\u{1B}[5~\u{1B}[6~") == [.key("pageup"), .key("pagedown")])
        #expect(decode("\u{1B}[Z") == [.key("shift+tab")])
    }

    @Test("a sequence that a chunk cuts in two joins its parts")
    func splitSequence() {
        var decoder = TerminalInputDecoder()
        #expect(decoder.decode([0x1B, 0x5B]) == [])
        #expect(decoder.decode([0x41]) == [.key("up")])
        #expect(decoder.decode([0x1B]) == [.key("esc")])
        // A multi-byte character that a chunk cuts in two stays whole.
        let bytes = Array("é".utf8)
        #expect(decoder.decode([bytes[0]]) == [])
        #expect(decoder.decode([bytes[1], 0x21]) == [.text("é!")])
    }

    @Test("bracketed paste is literal text with its line breaks")
    func paste() {
        #expect(decode("\u{1B}[200~one\ntwo\r\nthree\u{1B}[201~\r") == [.text("one\ntwo\n\nthree"), .key("enter")])
        // An escape inside a paste is dropped, so a paste cannot send a control sequence.
        #expect(decode("\u{1B}[200~a\u{1B}[Ab\u{1B}[201~") == [.text("a[Ab")])
    }

    @Test("unknown sequences are dropped and counted, and the pending state stays bounded")
    func unknown() {
        var decoder = TerminalInputDecoder()
        #expect(decoder.decode(Array("\u{1B}[1;5A".utf8)) == [])
        #expect(decoder.decode(Array("\u{1B}x".utf8)) == [])
        #expect(decoder.dropped > 0)
        // A CSI start with no end does not wait for ever.
        var flood = Array("\u{1B}[".utf8)
        flood.append(contentsOf: [UInt8](repeating: 0x31, count: 200))
        #expect(decoder.decode(flood) == [])
        #expect(decoder.decode(Array("x".utf8)) == [.text("x")])
    }

    @Test("input of one stream keeps its order")
    func order() {
        var decoder = TerminalInputDecoder()
        var out: [PaneInput] = []
        for part in ["a", "\u{1B}[", "B", "b\r"] { out += decoder.decode(Array(part.utf8)) }
        #expect(out == [.text("a"), .key("down"), .text("b"), .key("enter")])
    }
}
