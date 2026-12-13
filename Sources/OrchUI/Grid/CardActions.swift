// The buttons of an attention card.
// The grid does not know the command path of the app. The session gives it a `CardActionRunning` through the
// environment value `cardActions`; with none, only "Open" acts, as before.
import SwiftUI

/// Runs the buttons of the attention cards.
///
/// Guarantees of a conforming type:
/// - `canRun` is cheap and reads only observable state, so a card button turns on or off when that state changes.
/// - `run` returns at once. A command to a daemon runs in a task, and its result shows in the observable state.
@MainActor
public protocol CardActionRunning: AnyObject, Sendable {
    /// `true` when the button of `action` acts for the agent of `key` now.
    func canRun(_ action: AgentCardContent.Action, for key: AgentKey) -> Bool
    /// Runs the button of `action` for the agent of `key`.
    func run(_ action: AgentCardContent.Action, for key: AgentKey)
}

/// The key of `EnvironmentValues.cardActions`. Reason for no `@Entry`: the Command Line Tools have no
/// plugin for the SwiftUI macros.
private struct CardActionsKey: EnvironmentKey {
    static let defaultValue: (any CardActionRunning)? = nil
}

extension EnvironmentValues {
    /// The runner of the card buttons, or `nil`. With `nil`, only "Open" acts.
    public var cardActions: (any CardActionRunning)? {
        get { self[CardActionsKey.self] }
        set { self[CardActionsKey.self] = newValue }
    }
}

/// The state of one card button: on or off, and its tooltip.
nonisolated struct CardButtonState: Equatable, Sendable {
    var isEnabled: Bool
    var help: String

    /// The state of a button. "Open" acts on each card that is not stale. Each other button needs a runner
    /// that can run it now.
    static func make(_ action: AgentCardContent.Action, isStale: Bool, canRun: Bool?) -> CardButtonState {
        if isStale { return CardButtonState(isEnabled: false, help: "The device of this agent is not live") }
        if action == .open { return CardButtonState(isEnabled: true, help: "Open the agent (Return)") }
        guard let canRun else {
            return CardButtonState(isEnabled: false, help: "\(action.title) needs the command path of the app")
        }
        return CardButtonState(
            isEnabled: canRun, help: canRun ? action.title : "\(action.title) cannot run now for this agent")
    }
}
