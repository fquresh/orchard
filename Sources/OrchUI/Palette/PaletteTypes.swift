// The data of the command palette: the agents it searches, the actions it offers, and the commands it sends.
// The palette has its own value types, so it depends on no model of another part of the app.
import Foundation

/// The state of an agent, as the palette needs it. The adapter maps the fleet state to one of these.
public nonisolated enum PaletteState: String, Sendable, CaseIterable, Equatable {
    case needsYou, failed, suspect, working, ready, idle, ended, unknown

    /// The word of the state, for example "Needs you".
    public var label: String {
        switch self {
        case .needsYou: return "Needs you"
        case .failed: return "Failed"
        case .suspect: return "Suspect"
        case .working: return "Working"
        case .ready: return "Ready"
        case .idle: return "Idle"
        case .ended: return "Ended"
        case .unknown: return "Unknown"
        }
    }

    /// The SF Symbol of the state. The same shapes as the cards.
    public var symbol: String {
        switch self {
        case .needsYou: return "hand.raised.fill"
        case .failed: return "xmark.octagon.fill"
        case .suspect: return "questionmark.diamond.fill"
        case .working: return "play.fill"
        case .ready: return "circle.fill"
        case .idle: return "circle"
        case .ended: return "stop.circle"
        case .unknown: return "questionmark.circle.dashed"
        }
    }

    /// The color token of the state.
    public var color: ColorToken {
        switch self {
        case .needsYou: return Tokens.Palette.statusNeeds
        case .failed: return Tokens.Palette.statusFailed
        case .suspect: return Tokens.Palette.statusSuspect
        case .working: return Tokens.Palette.statusWorking
        case .ready: return Tokens.Palette.statusReady
        case .idle, .ended, .unknown: return Tokens.Palette.statusIdle
        }
    }
}

/// How the fleet window shows the agents.
public nonisolated enum PaletteViewMode: String, Sendable, CaseIterable, Equatable {
    case cards, table

    /// The name of the mode in the menu.
    public var label: String { self == .cards ? "Cards" : "Table" }
}

/// One agent, as the palette searches it.
public nonisolated struct PaletteAgent: Sendable, Equatable, Identifiable {
    /// A key that is stable for the life of the agent. The palette gives it back in each command.
    public let id: String
    /// The title that the card shows.
    public var title: String
    /// The goal of the agent, or `nil`.
    public var goal: String?
    /// The repo name, or `nil`.
    public var repo: String?
    /// The branch name, or `nil`.
    public var branch: String?
    /// The harness name, for example "Claude Code".
    public var harness: String
    /// The device name, or `nil`.
    public var device: String?
    /// The state.
    public var state: PaletteState

    /// Creates an agent record.
    public init(
        id: String, title: String, goal: String? = nil, repo: String? = nil, branch: String? = nil,
        harness: String, device: String? = nil, state: PaletteState
    ) {
        self.id = id
        self.title = title
        self.goal = goal
        self.repo = repo
        self.branch = branch
        self.harness = harness
        self.device = device
        self.state = state
    }

    /// "repo › branch", or the one that exists, or `nil`.
    public var place: String? {
        switch (repo, branch) {
        case let (repo?, branch?): return "\(repo) › \(branch)"
        case let (repo?, nil): return repo
        case let (nil, branch?): return branch
        case (nil, nil): return nil
        }
    }
}

/// The kind of an action. The palette offers each kind.
public nonisolated enum PaletteActionKind: String, Sendable, CaseIterable, Equatable {
    case approve, deny, prompt, interrupt, openTerminal, showDiff, filterByState, switchView

    /// The name in the list.
    public var title: String {
        switch self {
        case .approve: return "Approve"
        case .deny: return "Deny"
        case .prompt: return "Prompt"
        case .interrupt: return "Interrupt"
        case .openTerminal: return "Open terminal"
        case .showDiff: return "Show diff"
        case .filterByState: return "Filter by state"
        case .switchView: return "Switch view"
        }
    }

    /// The SF Symbol of the action.
    public var symbol: String {
        switch self {
        case .approve: return "checkmark.circle"
        case .deny: return "xmark.circle"
        case .prompt: return "text.bubble"
        case .interrupt: return "stop.circle"
        case .openTerminal: return "terminal"
        case .showDiff: return "plusminus"
        case .filterByState: return "line.3.horizontal.decrease.circle"
        case .switchView: return "square.grid.2x2"
        }
    }

    /// `true` when the action acts on one agent. The others act on the window.
    public var needsAgent: Bool {
        switch self {
        case .filterByState, .switchView: return false
        default: return true
        }
    }

    /// Whether the action can run on this agent now. It gives a reason when it cannot.
    ///
    /// Approve and Deny need an open request. Interrupt needs a live agent. The others always work.
    public func availability(for agent: PaletteAgent) -> PaletteAvailability {
        switch self {
        case .approve, .deny:
            return agent.state == .needsYou ? .available : .unavailable("Not waiting for an answer")
        case .interrupt:
            switch agent.state {
            case .working, .needsYou, .suspect: return .available
            default: return .unavailable("Not running")
            }
        default:
            return .available
        }
    }
}

/// Whether an action can run.
public nonisolated enum PaletteAvailability: Sendable, Equatable {
    case available
    /// The action cannot run. The text says why, in a few words.
    case unavailable(String)

    /// `true` for `.available`.
    public var isAvailable: Bool { self == .available }
}

/// What the palette asks the app to do. The handler maps each case to the real action.
public nonisolated enum PaletteCommand: Sendable, Equatable {
    case openAgent(String)
    case approve(String)
    case deny(String)
    case prompt(String)
    case interrupt(String)
    case openTerminal(String)
    case showDiff(String)
    case filterByState(PaletteState)
    case switchView(PaletteViewMode)
}

/// The object that runs the commands of the palette. The app implements it. Tests use a fake.
public protocol PaletteHandler: AnyObject {
    /// Runs one command. The palette has closed when this call happens.
    func perform(_ command: PaletteCommand)
}
