// How a state shows: one shape, one color and one word.
// The shape and the word are always visible. Color is never the only signal.
import OrchCore

/// The shape, the color and the word of one agent state.
public nonisolated struct StateStyle: Sendable, Equatable {
    /// The color family of a state. Three states share `idle`.
    public enum Hue: Sendable, Equatable, CaseIterable {
        case needs, failed, suspect, working, ready, idle
    }

    /// The SF Symbol name. Each name exists on macOS 26.
    public let symbol: String
    /// The word of the state, for example "Needs you". The app never shows "Done" and never "Blocked".
    public let label: String
    /// The color family.
    public let hue: Hue
    /// `true` for the ranks 1 to 3. Only these get a leading bar and a tint.
    public let isSalient: Bool

    /// The style of a state. A state that this build does not know shows as "Unknown".
    public init(_ state: AgentState) {
        switch state {
        case .needsInput:
            self.init(symbol: "hand.raised.fill", label: "Needs you", hue: .needs, isSalient: true)
        case .failed:
            self.init(symbol: "xmark.octagon.fill", label: "Failed", hue: .failed, isSalient: true)
        case .suspect:
            self.init(symbol: "questionmark.diamond.fill", label: "Suspect", hue: .suspect, isSalient: true)
        case .working:
            self.init(symbol: "play.fill", label: "Working", hue: .working, isSalient: false)
        case .ready:
            self.init(symbol: "circle.fill", label: "Ready", hue: .ready, isSalient: false)
        case .unknown, .unrecognized:
            self.init(symbol: "questionmark.circle.dashed", label: "Unknown", hue: .idle, isSalient: false)
        case .idle:
            self.init(symbol: "circle", label: "Idle", hue: .idle, isSalient: false)
        case .ended:
            self.init(symbol: "stop.circle", label: "Ended", hue: .idle, isSalient: false)
        }
    }

    private init(symbol: String, label: String, hue: Hue, isSalient: Bool) {
        self.symbol = symbol
        self.label = label
        self.hue = hue
        self.isSalient = isSalient
    }

    /// The color token of the state.
    public var color: ColorToken { ColorToken.status(hue) }

    /// The largest count of characters of a tool name in a substate label.
    /// Reason: the label shares one card line with the state word and the age.
    static let maxToolNameLength = 16

    /// The label of a substate on a card.
    ///
    /// - Parameters:
    ///   - substate: the substate, or `nil`.
    ///   - confidence: high confidence removes the question mark of a suspect label, except for "Done?".
    ///   - activity: the activity line. For the substate `tool` it gives the tool name.
    /// - Returns: the label, or `nil` when the card shows the state word alone.
    ///   A substate that this build does not know gives "Unknown".
    public static func substateLabel(_ substate: AgentSubstate?, confidence: Confidence, activity: String?) -> String? {
        guard let substate else { return nil }
        switch substate {
        case .permission: return "permission"
        case .question: return "question"
        case .plan: return "plan"
        case .form: return "form"
        case .password: return "password"
        case .stdin: return "input"
        case .crashed: return "crashed"
        case .auth: return "not logged in"
        case .billing: return "billing"
        case .api: return "API error"
        case .outputLimit: return "output limit"
        case .limit: return "usage limit"
        case .loop: return confidence == .high ? "Loop" : "Loop?"
        case .stall: return confidence == .high ? "Stalled" : "Stalled?"
        case .burn: return confidence == .high ? "Burn" : "Burn?"
        // The app never shows the bare word "Done".
        case .falseDone: return "Done?"
        case .drift: return confidence == .high ? "Drift" : "Drift?"
        case .thinking: return "Thinking"
        case .tool: return toolName(activity) ?? "Tool"
        case .subagents: return "subagents"
        case .background: return "background"
        case .scheduled: return "scheduled"
        case .compacting: return "Compacting"
        case .retrying: return "Retrying"
        case .limitWait: return "waits for limit"
        case .turnEnded: return "turn ended"
        case .asks: return "asks"
        case .interrupted: return "Interrupted"
        // The state word already says "Idle" and "Ended".
        case .recent, .exited: return nil
        case .dormant: return "dormant"
        case .killed: return "Stopped"
        case .unrecognized: return "Unknown"
        }
    }

    /// The tool name at the start of an activity line, for example "Bash" from "Bash: swift test".
    static func toolName(_ activity: String?) -> String? {
        guard let activity else { return nil }
        let head = activity.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        guard !head.isEmpty, head.count <= maxToolNameLength, head.first?.isLetter == true else { return nil }
        return String(head)
    }

    /// The text that VoiceOver reads for the state, for example "Needs you, permission, 4 minutes".
    public static func spoken(state: AgentState, substate: AgentSubstate?, confidence: Confidence, activity: String?, ageMs: Int64?) -> String {
        var parts: [String]
        if state == .suspect, let substate {
            switch substate {
            case .loop: parts = ["Possible loop"]
            case .stall: parts = ["Possible stall"]
            case .burn: parts = ["Possible token burn"]
            case .falseDone: parts = ["Possible false result"]
            case .drift: parts = ["Possible drift"]
            default: parts = ["Suspect"]
            }
        } else if state == .unknown || !state.isRecognized {
            parts = ["State unknown"]
        } else {
            parts = [StateStyle(state).label]
            if state == .ready { parts.append("not seen") }
            if let label = substateLabel(substate, confidence: confidence, activity: activity), state != .ready {
                parts.append(label)
            }
        }
        if let ageMs { parts.append(Format.spokenAge(milliseconds: ageMs)) }
        return parts.joined(separator: ", ")
    }
}

/// How sure the daemon is, as a word for the inspector.
public nonisolated enum ConfidenceStyle {
    /// The word of a confidence value. A value that this build does not know gives "Unknown".
    public static func label(_ confidence: Confidence) -> String {
        switch confidence {
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .unrecognized: return "Unknown"
        }
    }
}

/// How a harness shows on a card: a short label in SF Mono, or a symbol for a plain process.
/// No brand mark and no brand color. The full name is for the tooltip, the inspector and VoiceOver.
public nonisolated struct HarnessStyle: Sendable, Equatable, Hashable {
    /// The harness name of the daemon, clean, for example `claude-code`. Empty when the daemon sent none.
    public let id: String
    /// The chip label: 2 or 3 capitals, for example "CC". Empty when `symbol` is set.
    public let chip: String
    /// The SF Symbol of a plain process, or `nil`.
    public let symbol: String?
    /// The full name, for example "Claude Code".
    public let name: String

    /// The label of each known harness, by the harness name of the daemon (`docs/adapters.md`).
    static let known: [String: (chip: String, name: String)] = [
        "claude-code": ("CC", "Claude Code"),
        "codex": ("CDX", "Codex"),
        "gemini-cli": ("GEM", "Gemini CLI"),
        "grok": ("GRK", "Grok"),
        "hermes": ("HER", "Hermes"),
        "omp": ("OMP", "omp"),
        "pi": ("PI", "pi"),
        "antigravity": ("AGY", "Antigravity"),
        "opencode": ("OPC", "opencode"),
        "aider": ("AID", "aider"),
        "cursor-agent": ("CUR", "Cursor Agent"),
        "amp": ("AMP", "Amp"),
        "droid": ("DRD", "Droid"),
        "goose": ("GSE", "goose"),
    ]

    /// The harness names that mean a plain process with no agent adapter.
    static let processNames: Set<String> = ["", "process"]

    /// The largest count of characters of the chip of a harness that this build does not know.
    static let maxChipCharacters = 3

    /// The style of a harness name from the daemon. The name is untrusted: it goes through `Format.display`.
    public init(harness raw: String) {
        let clean = Format.display(raw, limit: AgentProgress.Limits.nameCharacters)
        id = clean
        if let known = HarnessStyle.known[clean] {
            chip = known.chip
            symbol = nil
            name = known.name
        } else if HarnessStyle.processNames.contains(clean) {
            chip = ""
            symbol = "terminal"
            name = "Process"
        } else {
            let letters = clean.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            chip = letters.isEmpty ? "" : String(letters.prefix(HarnessStyle.maxChipCharacters)).uppercased()
            symbol = letters.isEmpty ? "terminal" : nil
            name = clean
        }
    }
}
