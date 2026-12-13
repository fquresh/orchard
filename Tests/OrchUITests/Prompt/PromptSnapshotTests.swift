// Pictures of the prompt input in the dark and the light appearance. Set ORCH_SNAPSHOT_DIR to keep them.
import AppKit
import OrchCore
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
@Suite("Prompt snapshots")
struct PromptSnapshotTests {
    /// The width of the inspector at its ideal size, and a height that fits the input with its messages.
    static let size = CGSize(width: Tokens.Size.inspector.ideal, height: 190)

    private func render(
        text: String = "", availability: PromptAvailability = .ready, canInterrupt: Bool = true,
        confirm: Bool = false, failure: CommandStatus? = nil, dark: Bool, name: String
    ) async {
        let sender = FakePromptSender()
        let model = PromptInputModel(target: testAgent, sender: sender)
        model.text = text
        if let failure {
            sender.status = failure
            sender.code = "not_live"
            await model.send(availability: availability)
        }
        if confirm { model.escapePressed(canInterrupt: canInterrupt) }
        let size = Self.size
        await MainThreadExclusion.shared.run {
            let stage = TerminalSnapshotSupport.stage(
                PromptInput(model: model, availability: availability, canInterrupt: canInterrupt), size: size, dark: dark)
            defer { stage.close() }
            stage.settle()
            TerminalSnapshotSupport.write(stage.capture(), name: "\(name)-\(dark ? "dark" : "light")")
        }
    }

    @Test("empty input", arguments: [true, false])
    func empty(dark: Bool) async {
        await render(dark: dark, name: "prompt-empty")
    }

    @Test("input with a multi-line text", arguments: [true, false])
    func withText(dark: Bool) async {
        await render(text: "Run the login tests again.\nIf one fails, show me the diff before you change it.", dark: dark, name: "prompt-text")
    }

    @Test("disabled input with the reason", arguments: [true, false])
    func disabled(dark: Bool) async {
        let reason = PromptAvailability.evaluate(capabilities: [.attach], state: .working, linkLive: true)
        await render(availability: reason, canInterrupt: false, dark: dark, name: "prompt-disabled")
    }

    @Test("interrupt confirm", arguments: [true, false])
    func confirm(dark: Bool) async {
        await render(text: "Stop and wait", confirm: true, dark: dark, name: "prompt-confirm")
    }

    @Test("a failed send keeps the text and shows the reason", arguments: [true, false])
    func failed(dark: Bool) async {
        await render(text: "Run the login tests again.", failure: .rejected, dark: dark, name: "prompt-failed")
    }
}
