// The keyboard path of the palette in a real window: key events go through `NSWindow.sendEvent` to the
// real text field. No screen permission and no system event post is needed. The window is far off screen.
import AppKit
import SwiftUI
import Testing

@testable import OrchUI

/// A borderless window that can become the key window, so the text field can take the focus.
final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor @Suite("Palette keys in a real window", .serialized)
struct PaletteKeyTests {
    /// Everything that a test needs. `close()` ends the window.
    @MainActor
    final class Rig {
        let window: KeyWindow
        let model: PaletteModel
        let recorder = FakeHandler()
        var closed = 0

        init(context: String? = nil) {
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.accessory)
            model = PaletteModel(agents: PaletteFixtures.small, contextAgentID: context, handler: recorder)
            let size = CGSize(width: 900, height: 620)
            window = KeyWindow(
                contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: AnyView(EmptyView()))
            hosting.sizingOptions = []
            window.contentView = hosting
            hosting.rootView = AnyView(
                PaletteView(model: model, onClose: { [unowned self] in closed += 1 }).frame(width: size.width, height: size.height))
            window.makeKeyAndOrderFront(nil)
            settle()
        }

        func settle() {
            for _ in 0..<4 {
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        func close() {
            window.contentView = nil
            window.orderOut(nil)
            PaletteSnapshotSupport.retired.append(window)
        }

        /// Sends a key down and a key up to the window, as the system does.
        func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
                else { continue }
                window.sendEvent(event)
            }
            settle()
        }

        func type(_ text: String) {
            for character in text { press(String(character), keyCode: 0) }
        }
    }

    static let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
    static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)

    @Test("typing reaches the model and the field has the focus at once")
    func typing() {
        let rig = Rig()
        defer { rig.close() }
        rig.type("bill")
        #expect(rig.model.query == "bill")
        #expect(rig.model.rows.first?.id == "agent.a2")
    }

    @Test("the arrow keys move the selection and Return opens the agent")
    func arrowsAndReturn() {
        let rig = Rig()
        defer { rig.close() }
        rig.press(Self.down, keyCode: 125)
        rig.press(Self.down, keyCode: 125)
        #expect(rig.model.selectedIndex == 2)
        rig.press(Self.up, keyCode: 126)
        #expect(rig.model.selectedIndex == 1)
        rig.press("\r", keyCode: 36)
        #expect(rig.recorder.commands == [.openAgent("a2")])
        #expect(rig.closed == 1)
    }

    @Test("Control-N and Control-P move the selection too")
    func controlKeys() {
        let rig = Rig()
        defer { rig.close() }
        rig.press("n", keyCode: 45, modifiers: .control)
        #expect(rig.model.selectedIndex == 1)
        rig.press("p", keyCode: 35, modifiers: .control)
        #expect(rig.model.selectedIndex == 0)
        #expect(rig.model.query.isEmpty)
    }

    @Test("Escape leaves a stage first, then closes")
    func escape() {
        let rig = Rig()
        defer { rig.close() }
        rig.type("approve")
        rig.press("\r", keyCode: 36)
        #expect(rig.model.stage == .pickAgent(.approve))
        #expect(rig.closed == 0)
        rig.press("\u{1B}", keyCode: 53)
        #expect(rig.model.stage == .root)
        #expect(rig.closed == 0)
        rig.press("\u{1B}", keyCode: 53)
        #expect(rig.closed == 1)
        #expect(rig.recorder.commands.isEmpty)
    }

    @Test("a selected agent takes Approve at once")
    func approveWithContext() {
        let rig = Rig(context: "a1")
        defer { rig.close() }
        rig.type("approve")
        rig.press("\r", keyCode: 36)
        #expect(rig.recorder.commands == [.approve("a1")])
        #expect(rig.closed == 1)
    }
}
