// The multi-line text field of the prompt input, as an NSTextView. SwiftUI's TextEditor gives no control over
// Command-Return, Esc and the caret rules of the history keys.
import AppKit
import SwiftUI

/// The NSTextView of the prompt input. It reports the keys that the prompt input owns.
final class PromptNSTextView: NSTextView {
    var onSend: () -> Void = {}
    var onEscape: () -> Bool = { false }
    var onHistoryUp: (_ caret: Int) -> Bool = { _ in false }
    var onHistoryDown: (_ caret: Int) -> Bool = { _ in false }
    var onConfirmReturn: () -> Bool = { false }
    var placeholder = ""

    /// Command-Return sends. Return alone, and Shift-Return, insert a new line.
    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isReturn, flags.contains(.command) {
            onSend()
            return
        }
        if isReturn, flags.isDisjoint(with: [.shift, .option, .control]), onConfirmReturn() {
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if !onEscape() { super.cancelOperation(sender) }
    }

    override func moveUp(_ sender: Any?) {
        let range = selectedRange()
        if range.length == 0, onHistoryUp(range.location) { return }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        let range = selectedRange()
        if range.length == 0, onHistoryDown(range.location) { return }
        super.moveDown(sender)
    }
}

/// The prompt text field inside SwiftUI.
struct PromptTextField: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let onSend: () -> Void
    let onEscape: () -> Bool
    let onHistoryUp: (Int) -> Bool
    let onHistoryDown: (Int) -> Bool
    let onConfirmReturn: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let view = PromptNSTextView()
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.drawsBackground = false
        view.font = NSFont.systemFont(ofSize: Tokens.TypeSize.body)
        view.textColor = Tokens.Palette.textPrimary.nsColor
        view.insertionPointColor = Tokens.Palette.textPrimary.nsColor
        view.textContainerInset = NSSize(width: Tokens.Space.s3, height: Tokens.Space.s3)
        view.delegate = context.coordinator
        scroll.documentView = view
        context.coordinator.textView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = context.coordinator.textView else { return }
        view.onSend = onSend
        view.onEscape = onEscape
        view.onHistoryUp = onHistoryUp
        view.onHistoryDown = onHistoryDown
        view.onConfirmReturn = onConfirmReturn
        view.isEditable = isEditable
        view.isSelectable = true
        view.alphaValue = isEditable ? 1 : 0.5
        // Do not replace text while an input method has marked text. It would cancel the composition.
        if view.string != text, !view.hasMarkedText() {
            view.string = text
            view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    @MainActor
    final class Coordinator: NSObject, @MainActor NSTextViewDelegate {
        var parent: PromptTextField
        weak var textView: PromptNSTextView?

        init(_ parent: PromptTextField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let view = textView, parent.text != view.string else { return }
            parent.text = view.string
        }
    }
}
