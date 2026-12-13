// Pictures of the terminal pane in the dark and the light appearance. Set ORCH_SNAPSHOT_DIR to keep them.
import AppKit
import OrchCore
import SwiftUI
import Testing

@testable import OrchUI

/// Synthetic terminal text of a coding agent. It holds no real name, path or prompt.
enum SampleScreen {
    static let text: String = [
        "\u{1b}[1;36m*\u{1b}[0m \u{1b}[1mWelcome to the agent\u{1b}[0m  \u{1b}[2mauth-fixes - worker\u{1b}[0m",
        "",
        "\u{1b}[2m> \u{1b}[0mMake the failing login test pass",
        "",
        "\u{1b}[32m+\u{1b}[0m \u{1b}[1mRead\u{1b}[0m Sources/Auth/Login.swift \u{1b}[2m(212 lines)\u{1b}[0m",
        "\u{1b}[32m+\u{1b}[0m \u{1b}[1mBash\u{1b}[0m swift test --filter LoginTests",
        "  \u{1b}[31mFAIL\u{1b}[0m LoginTests.expiredTokenIsRejected",
        "  \u{1b}[2mexpected .expired, got .valid\u{1b}[0m",
        "",
        "\u{1b}[33m!\u{1b}[0m The token check ignores the expiry date.",
        "\u{1b}[32m+\u{1b}[0m \u{1b}[1mEdit\u{1b}[0m Sources/Auth/Token.swift",
        "  \u{1b}[31m-    return token.isSigned\u{1b}[0m",
        "  \u{1b}[32m+    return token.isSigned && token.expiry > clock.now\u{1b}[0m",
        "",
        "\u{1b}[34m*\u{1b}[0m Running tests \u{1b}[2m(12 s)\u{1b}[0m",
        "  \u{1b}[32mPASS\u{1b}[0m 41  \u{1b}[31mFAIL\u{1b}[0m 0  \u{1b}[33mSKIP\u{1b}[0m 2",
        "",
    ].joined(separator: "\r\n")
}

@MainActor
@Suite("Terminal snapshots")
struct TerminalSnapshotTests {
    static let size = CGSize(width: 560, height: 340)

    /// A model whose pump the test runs by hand. A nested run loop inside a test cannot run the main queue.
    private func manualModel(access: TerminalAccess) -> (TerminalPaneModel, FakeTerminalProvider, ManualScheduler) {
        let provider = FakeTerminalProvider()
        let scheduler = ManualScheduler()
        let model = TerminalPaneModel(
            target: testAgent, access: access, provider: provider,
            makePump: { feed, consumed in
                TerminalPump(feed: feed, consumed: consumed, schedule: { scheduler.schedule($0, $1) })
            })
        return (model, provider, scheduler)
    }

    /// Renders a pane that shows the sample screen.
    private func render(access: TerminalAccess, dark: Bool) -> NSBitmapImageRep? {
        let (model, provider, scheduler) = manualModel(access: access)
        let stage = TerminalSnapshotSupport.stage(
            TerminalPane(model: model, renderer: .coreGraphics), size: Self.size, dark: dark)
        defer { stage.close() }
        // The first layout gives the size of the view. The pane opens its stream then.
        stage.settle(turns: 2)
        guard let control = provider.last else {
            Issue.record("the pane did not open a stream")
            return nil
        }
        control.emit(.opened(StreamInfo(stream: "s", resumed: false, cols: 80, rows: 24, snapshot: .screen)))
        control.emit(.reset)
        control.emit(.output(Array(SampleScreen.text.utf8)))
        control.emit(.snapshotComplete)
        _ = scheduler.runAll()
        stage.settle()
        return stage.capture()
    }

    @Test("terminal with text, dark and light", arguments: [true, false])
    func withText(dark: Bool) async {
        await MainThreadExclusion.shared.run {
            TerminalSnapshotSupport.write(self.render(access: .interactive, dark: dark), name: "terminal-text-\(dark ? "dark" : "light")")
        }
    }

    @Test("read-only terminal, dark and light", arguments: [true, false])
    func readOnly(dark: Bool) async {
        await MainThreadExclusion.shared.run {
            TerminalSnapshotSupport.write(self.render(access: .readOnly, dark: dark), name: "terminal-readonly-\(dark ? "dark" : "light")")
        }
    }

    @Test("a closed terminal shows its reason, dark and light", arguments: [true, false])
    func closed(dark: Bool) async {
        await MainThreadExclusion.shared.run { self.renderClosed(dark: dark) }
    }

    private func renderClosed(dark: Bool) {
        let (model, provider, scheduler) = manualModel(access: .interactive)
        let stage = TerminalSnapshotSupport.stage(
            TerminalPane(model: model, renderer: .coreGraphics), size: Self.size, dark: dark)
        defer { stage.close() }
        stage.settle(turns: 2)
        provider.last?.emit(.opened(StreamInfo(stream: "s", resumed: false, cols: 80, rows: 24, snapshot: .screen)))
        provider.last?.emit(.output(Array(SampleScreen.text.utf8)))
        _ = scheduler.runAll()
        provider.last?.emit(.closed(.targetGone))
        stage.settle()
        TerminalSnapshotSupport.write(stage.capture(), name: "terminal-closed-\(dark ? "dark" : "light")")
    }
}
