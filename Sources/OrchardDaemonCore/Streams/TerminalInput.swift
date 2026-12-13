/// Turns the input bytes of a terminal view into the text and the named keys of a pane.
///
/// The bytes come from a peer, so the decoder drops what it does not know. It never fails.
/// Guarantees:
/// - The order of the output equals the order of the input.
/// - A sequence that a chunk cuts in two joins its parts. A lone escape byte at the end of a chunk is the key `esc`.
/// - The state is bounded: at most `maxPending` bytes wait for the rest of a sequence.
public struct TerminalInputDecoder: Sendable {
    /// The largest count of bytes that wait for the end of a sequence. Reason: the longest sequence that the decoder knows has 6 bytes.
    public static let maxPending = 16
    /// The start of bracketed paste. The text up to the end marker is literal text.
    private static let pasteStart: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]
    /// The end of bracketed paste.
    private static let pasteEnd: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]

    private var pending: [UInt8] = []
    private var pasting = false
    private var text: [UInt8] = []
    /// The count of bytes that the decoder dropped, because it did not know them.
    public private(set) var dropped = 0

    /// Creates a decoder with no state.
    public init() {}

    /// Decodes one chunk of input.
    public mutating func decode(_ chunk: [UInt8]) -> [PaneInput] {
        var out: [PaneInput] = []
        let bytes = pending + chunk
        pending = []
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if pasting {
                if byte == 0x1B {
                    switch Self.match(Self.pasteEnd, in: bytes, at: i) {
                    case .full:
                        flushText(&out)
                        pasting = false
                        i += Self.pasteEnd.count
                        continue
                    case .partial:
                        pending = Array(bytes[i...])
                        i = bytes.count
                        continue
                    case .none:
                        // An escape inside a paste is not text: a pane must not get a control sequence from a paste.
                        dropped += 1
                        i += 1
                        continue
                    }
                }
                // A paste keeps the line breaks and the tabs. Other control bytes are dropped.
                if byte >= 0x20 && byte != 0x7F || byte == 0x0A || byte == 0x09 {
                    text.append(byte)
                } else if byte == 0x0D {
                    text.append(0x0A)
                } else {
                    dropped += 1
                }
                i += 1
                continue
            }
            switch byte {
            case 0x1B:
                switch escape(bytes, at: i) {
                case .complete(let key, let length):
                    flushText(&out)
                    if let key {
                        out.append(.key(key))
                    } else if length == Self.pasteStart.count, Self.match(Self.pasteStart, in: bytes, at: i) == .full {
                        pasting = true
                    } else {
                        dropped += length
                    }
                    i += length
                case .incomplete:
                    flushText(&out)
                    pending = Array(bytes[i...])
                    i = bytes.count
                }
            case 0x0D, 0x0A:
                flushText(&out)
                out.append(.key("enter"))
                i += 1
            case 0x09:
                flushText(&out)
                out.append(.key("tab"))
                i += 1
            case 0x7F, 0x08:
                flushText(&out)
                out.append(.key("backspace"))
                i += 1
            case 0x01...0x1A:
                flushText(&out)
                out.append(.key("ctrl+" + String(UnicodeScalar(byte + 0x60))))
                i += 1
            case 0x00, 0x1C...0x1F:
                dropped += 1
                i += 1
            default:
                text.append(byte)
                i += 1
            }
        }
        if pasting {
            flushText(&out)
        } else {
            flushTextKeepingPartialCharacter(&out)
        }
        return out
    }

    private enum Escape {
        case complete(key: String?, length: Int)
        case incomplete
    }

    private enum Match {
        case full, partial, none
    }

    private static func match(_ pattern: [UInt8], in bytes: [UInt8], at start: Int) -> Match {
        var k = 0
        while k < pattern.count {
            guard start + k < bytes.count else { return .partial }
            if bytes[start + k] != pattern[k] { return .none }
            k += 1
        }
        return .full
    }

    /// The keys of the sequences `ESC [ <final>` and `ESC O <final>`.
    private static let finalKeys: [UInt8: String] = [
        0x41: "up", 0x42: "down", 0x43: "right", 0x44: "left", 0x48: "home", 0x46: "end", 0x5A: "shift+tab",
    ]

    /// The keys of the sequences `ESC [ <number> ~`.
    private static let tildeKeys: [String: String] = [
        "1": "home", "3": "delete", "4": "end", "5": "pageup", "6": "pagedown", "7": "home", "8": "end",
    ]

    private func escape(_ bytes: [UInt8], at start: Int) -> Escape {
        let next = start + 1
        // A lone escape byte at the end of the chunk is the escape key.
        guard next < bytes.count else { return .complete(key: "esc", length: 1) }
        switch bytes[next] {
        case 0x5B:
            // A CSI sequence: parameters 0x30...0x3F, intermediates 0x20...0x2F, one final byte 0x40...0x7E.
            var j = next + 1
            while j < bytes.count, bytes[j] >= 0x20, bytes[j] <= 0x3F { j += 1 }
            guard j < bytes.count else {
                return bytes.count - start > Self.maxPending ? .complete(key: nil, length: bytes.count - start) : .incomplete
            }
            let length = j - start + 1
            guard bytes[j] >= 0x40, bytes[j] <= 0x7E else { return .complete(key: nil, length: length - 1) }
            let params = String(decoding: bytes[(next + 1)..<j], as: UTF8.self)
            if bytes[j] == 0x7E {
                if Self.match(Self.pasteStart, in: bytes, at: start) == .full { return .complete(key: nil, length: Self.pasteStart.count) }
                return .complete(key: Self.tildeKeys[params], length: length)
            }
            if params.isEmpty || params == "1", let key = Self.finalKeys[bytes[j]] { return .complete(key: key, length: length) }
            return .complete(key: nil, length: length)
        case 0x4F:
            guard next + 1 < bytes.count else { return .incomplete }
            return .complete(key: Self.finalKeys[bytes[next + 1]], length: 3)
        default:
            // `ESC` and one more byte is the alt key. A pane gets no alt key from a remote view in version 1.
            return .complete(key: nil, length: 2)
        }
    }

    private mutating func flushText(_ out: inout [PaneInput]) {
        guard !text.isEmpty else { return }
        out.append(.text(String(decoding: text, as: UTF8.self)))
        text = []
    }

    /// Flushes the text, but holds the bytes of a UTF-8 character that the chunk cut in two.
    private mutating func flushTextKeepingPartialCharacter(_ out: inout [PaneInput]) {
        let held = Self.incompleteTailLength(text)
        if held > 0 {
            let tail = Array(text.suffix(held))
            text.removeLast(held)
            flushText(&out)
            text = tail
        } else {
            flushText(&out)
        }
    }

    /// The count of bytes at the end of `bytes` that start a UTF-8 character and miss its last bytes.
    private static func incompleteTailLength(_ bytes: [UInt8]) -> Int {
        var back = 0
        var index = bytes.count - 1
        while index >= 0, back < 4 {
            let byte = bytes[index]
            back += 1
            if byte & 0xC0 == 0x80 {
                index -= 1
                continue
            }
            let needed = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return needed > back ? back : 0
        }
        return 0
    }
}
