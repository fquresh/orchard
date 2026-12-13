// The context menu of a card in the grid.
import AppKit
import OrchCore

/// One item of the context menu of a card.
nonisolated struct GridMenuItem: Equatable, Sendable {
    /// What the item does.
    enum Command: Equatable, Sendable {
        /// Selects the agent and opens it.
        case open
        /// Runs a card action through the runner of the grid.
        case run(AgentCardContent.Action)
        /// Puts a text on the general pasteboard.
        case copy(String)
        /// An item with no capability in this app yet. It is always disabled.
        case missing
    }

    let title: String
    let command: Command
    let isEnabled: Bool
    /// `true` when a separator comes before the item.
    let startsGroup: Bool

    /// A missing capability disables its item: a stale card, no runner, or an action the runner cannot run.
    @MainActor
    static func items(for key: AgentKey, isStale: Bool, runner: (any CardActionRunning)?) -> [GridMenuItem] {
        func run(_ title: String, _ action: AgentCardContent.Action, group: Bool = false) -> GridMenuItem {
            let state = CardButtonState.make(action, isStale: isStale, canRun: runner.map { $0.canRun(action, for: key) })
            return GridMenuItem(title: title, command: .run(action), isEnabled: state.isEnabled, startsGroup: group)
        }
        func missing(_ title: String, group: Bool = false) -> GridMenuItem {
            GridMenuItem(title: title, command: .missing, isEnabled: false, startsGroup: group)
        }
        return [
            GridMenuItem(title: "Open", command: .open, isEnabled: true, startsGroup: false),
            missing("Open in Terminal"),
            run("Send Prompt", .reply, group: true),
            run("Interrupt", .interrupt),
            missing("Snooze", group: true),
            missing("Mute"),
            missing("Pin"),
            missing("Mark Seen"),
            GridMenuItem(title: "Copy Session ID", command: .copy(sessionID(of: key)), isEnabled: true, startsGroup: true),
            missing("End Session", group: true),
        ]
    }

    /// The session part of an agent id: the text after the first colon of `cc:<sessionId>`, else the whole id.
    static func sessionID(of key: AgentKey) -> String {
        guard let colon = key.id.firstIndex(of: ":") else { return key.id }
        let rest = key.id[key.id.index(after: colon)...]
        return rest.isEmpty ? key.id : String(rest)
    }
}

/// The AppKit menu of one card. Each item keeps a strong reference to this object through `representedObject`.
@MainActor
final class GridMenuTarget: NSObject {
    private let key: AgentKey
    private weak var grid: FleetGridController?

    init(key: AgentKey, grid: FleetGridController) {
        self.key = key
        self.grid = grid
    }

    /// Makes the menu. The menu does not validate items by itself: each item has the state of the model.
    func menu(_ items: [GridMenuItem]) -> NSMenu {
        let menu = NSMenu(title: "Agent")
        menu.autoenablesItems = false
        for (index, item) in items.enumerated() {
            if item.startsGroup, !menu.items.isEmpty { menu.addItem(.separator()) }
            let entry = NSMenuItem(title: item.title, action: #selector(choose(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            entry.isEnabled = item.isEnabled
            entry.representedObject = Box(item.command, owner: self)
            menu.addItem(entry)
        }
        return menu
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? Box, let grid else { return }
        switch box.command {
        case .open:
            grid.open(key)
        case .run(let action):
            grid.actions?.run(action, for: key)
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .missing:
            break
        }
    }

    /// The command of an item. It also holds the target, which the menu item holds only weakly.
    private final class Box: NSObject {
        let command: GridMenuItem.Command
        let owner: GridMenuTarget

        init(_ command: GridMenuItem.Command, owner: GridMenuTarget) {
            self.command = command
            self.owner = owner
        }
    }
}
