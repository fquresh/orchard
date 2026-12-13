// The terminal pane of the inspector: a status line, the terminal, and a cover for the states with no live output.
import OrchCore
import SwiftUI

/// The text of each phase of the pane.
nonisolated enum TerminalPaneText {
    /// The one-line status of a phase.
    static func status(_ phase: TerminalPhase) -> String {
        switch phase {
        case .idle: return "Not connected"
        case .connecting: return "Connecting"
        case .loading: return "Loading the screen"
        case .live: return "Live"
        case .interrupted(let lost): return lost ? "Link lost. Input may be lost." : "Link lost. Reconnecting"
        case .closed(let code): return closedReason(code)
        }
    }

    /// The reason that a stream closed, in words.
    static func closedReason(_ code: StreamCloseCode) -> String {
        switch code {
        case .closed: return "The terminal closed."
        case .targetGone: return "The agent has no terminal any more."
        case .limit: return "Too many terminals are open."
        case .forbidden: return "The daemon does not allow this terminal."
        case .error: return "The terminal stream failed."
        case .unrecognized: return "The terminal closed for an unknown reason."
        }
    }

    /// The color token of the status dot.
    static func dot(_ phase: TerminalPhase) -> ColorToken {
        switch phase {
        case .live: return Tokens.Palette.statusReady
        case .connecting, .loading: return Tokens.Palette.statusWorking
        case .interrupted: return Tokens.Palette.statusNeeds
        case .closed(let code): return code == .closed ? Tokens.Palette.statusIdle : Tokens.Palette.statusFailed
        case .idle: return Tokens.Palette.statusIdle
        }
    }
}

/// The terminal of one agent. Create one `TerminalPaneModel` for each agent that the inspector shows.
public struct TerminalPane: View {
    let model: TerminalPaneModel
    let renderer: TerminalRenderer
    @Environment(\.offscreenPicture) private var offscreenPicture

    /// Creates the pane.
    /// - Parameters:
    ///   - model: the model of the pane. The pane opens its stream when the view has a size.
    ///   - renderer: `metalIfAvailable` in the app. Snapshots use `coreGraphics`.
    public init(model: TerminalPaneModel, renderer: TerminalRenderer = .metalIfAvailable) {
        self.model = model
        self.renderer = renderer
    }

    public var body: some View {
        let _ = FleetTrace.body("TerminalPane")
        VStack(spacing: 0) {
            StatusLine(model: model)
            Divider()
            TerminalSurface(model: model, renderer: offscreenPicture ? .coreGraphics : renderer)
                .padding(.horizontal, Tokens.Space.s3)
                .frame(minHeight: 120)
                .background(Tokens.Palette.bgSunken.color)
            if let notice = model.notice {
                Divider()
                Text(notice)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.statusNeeds.color)
                    .padding(.horizontal, Tokens.Space.s4)
                    .padding(.vertical, Tokens.Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Tokens.Palette.bgRaised.color)
                    .accessibilityLabel("Terminal notice: \(notice)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal")
    }

    /// The line above the terminal: the phase, the access and the size.
    private struct StatusLine: View {
        let model: TerminalPaneModel

        var body: some View {
            HStack(spacing: Tokens.Space.s3) {
                Circle()
                    .fill(TerminalPaneText.dot(model.phase).color)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(TerminalPaneText.status(model.phase))
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                if model.access == .readOnly {
                    Label("Read-only", systemImage: "lock.fill")
                        .font(Typeface.subStrong)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .padding(.horizontal, Tokens.Space.s3)
                        .padding(.vertical, Tokens.Space.s1)
                        .background(Tokens.Palette.bgHover.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip))
                        .help("This agent has no attach capability. The terminal shows output only.")
                }
                if case .closed(let code) = model.phase, code != .targetGone, code != .forbidden {
                    Button("Open again") { model.reopen() }
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
                if let size = model.remoteSize {
                    Text("\(size.cols) x \(size.rows)")
                        .font(Typeface.monoSmall)
                        .foregroundStyle(Tokens.Palette.textTertiary.color)
                        .help("The size of the terminal at the agent, in columns and rows.")
                }
            }
            .padding(.horizontal, Tokens.Space.s4)
            .frame(height: Tokens.Size.sectionHeaderHeight)
            .background(Tokens.Palette.bgRaised.color)
        }
    }
}
