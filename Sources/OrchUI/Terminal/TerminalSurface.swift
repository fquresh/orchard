// SwiftTerm inside SwiftUI. The AppKit part: the view, the delegate, the renderer and the colors.
import AppKit
import SwiftTerm
import SwiftUI

/// The renderer of the terminal view.
public nonisolated enum TerminalRenderer: Sendable, Equatable {
    /// The Metal renderer when the machine has it, and CoreGraphics otherwise.
    case metalIfAvailable
    /// The CoreGraphics renderer. Snapshots use it: a bitmap capture does not read a Metal layer.
    case coreGraphics
}

/// The AppKit container of the terminal view. It reports the size in cells and keeps the colors in step with the appearance.
final class TerminalHostView: NSView, TerminalSink {
    let terminalView: TerminalView
    /// Called after each layout with the size in cells.
    var onSized: ((Int, Int) -> Void)?
    private var lastReported: (cols: Int, rows: Int)?

    init(terminalFont: NSFont) {
        terminalView = TerminalView(frame: .zero, font: terminalFont)
        super.init(frame: .zero)
        addSubview(terminalView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func layout() {
        super.layout()
        if terminalView.frame != bounds { terminalView.frame = bounds }
        let terminal = terminalView.getTerminal()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if lastReported?.cols != terminal.cols || lastReported?.rows != terminal.rows {
            lastReported = (terminal.cols, terminal.rows)
            onSized?(terminal.cols, terminal.rows)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Sets the foreground, the background and the ANSI palette for the current appearance.
    func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            terminalView.nativeBackgroundColor = Tokens.Palette.bgSunken.nsColor.usingColorSpace(.sRGB) ?? .black
            terminalView.nativeForegroundColor = Tokens.Palette.textPrimary.nsColor.usingColorSpace(.sRGB) ?? .white
            terminalView.caretColor = Tokens.Palette.accentSelection.nsColor.usingColorSpace(.sRGB) ?? .systemBlue
        }
        terminalView.installColors(TerminalPalette.colors(dark: isDark))
        terminalView.needsDisplay = true
    }

    // MARK: TerminalSink

    func feed(_ bytes: ArraySlice<UInt8>) {
        terminalView.feed(byteArray: bytes)
    }

    func clearScreen() {
        terminalView.getTerminal().resetToInitialState()
        terminalView.needsDisplay = true
    }
}

/// SwiftTerm's `TerminalView` inside SwiftUI.
///
/// Security: the delegate ignores the clipboard, the title, the links and the
/// iTerm content that the output asks for. Output cannot read or write the clipboard and cannot open a link.
struct TerminalSurface: NSViewRepresentable {
    let model: TerminalPaneModel
    let renderer: TerminalRenderer

    /// The font of the terminal. Reason: the mono size of the type scale of the app.
    static let fontSize = Tokens.TypeSize.callout

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> TerminalHostView {
        let font = NSFont.monospacedSystemFont(ofSize: Self.fontSize, weight: .regular)
        let host = TerminalHostView(terminalFont: font)
        let view = host.terminalView
        view.terminalDelegate = context.coordinator
        // A read-only pane has no input. The mouse reports of a program in the pane stay off.
        view.allowMouseReporting = model.access == .interactive
        if renderer == .metalIfAvailable {
            // A failure leaves CoreGraphics in place. The pane works with both.
            try? view.setUseMetal(true)
        }
        model.bind(host)
        host.onSized = { [model] cols, rows in model.viewSized(cols: cols, rows: rows) }
        host.applyColors()
        return host
    }

    func updateNSView(_ host: TerminalHostView, context: Context) {
        context.coordinator.model = model
    }

    static func dismantleNSView(_ host: TerminalHostView, coordinator: Coordinator) {
        coordinator.model.stop()
    }

    // SwiftTerm 1.21.0 uses the Swift 5 language mode. Its delegate protocol has no isolation.
    // `@MainActor TerminalViewDelegate` is an isolated conformance (SE-0470, Swift 6.2).
    // It is correct here because `TerminalView` calls its delegate on the main thread.
    @MainActor
    final class Coordinator: NSObject, @MainActor TerminalViewDelegate {
        var model: TerminalPaneModel

        init(model: TerminalPaneModel) {
            self.model = model
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.userInput(data)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
