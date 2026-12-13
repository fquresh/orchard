// The filter field does not take the keyboard focus at launch. Command-F, a click or Tab moves the focus to it.
import AppKit
import Testing

@testable import OrchUI

/// The filter field does not take the focus at launch.
@MainActor
@Suite struct FilterFieldFocusTests {
    @Test func theFieldRefusesTheFocusUntilTheUserAsks() {
        let field = FilterSearchField()
        #expect(!field.acceptsFirstResponder)
        field.acceptsFocus = true
        #expect(field.acceptsFirstResponder)
    }

    @Test func aClickAndTheTabKeyAreUserRequests() throws {
        let click = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(FilterSearchField.isUserRequest(click))
        func key(_ code: UInt16, _ text: String) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        #expect(FilterSearchField.isUserRequest(try key(FilterSearchField.tabKeyCode, "\t")))
        #expect(!FilterSearchField.isUserRequest(try key(0, "a")))
        #expect(!FilterSearchField.isUserRequest(nil))
    }
}
