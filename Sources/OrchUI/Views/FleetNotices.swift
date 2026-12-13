// The empty states and the fault states of the fleet: clear text and one next step for each.
// The texts come from pure functions, so a test can read them.
import OrchCore
import SwiftUI

/// The next step that a notice offers.
public enum NoticeStep: Equatable, Sendable {
    /// Run a command in a terminal. The text names the reason.
    case command(lead: String, command: String)
    /// Run a command in a terminal, or ask each link to dial now.
    case commandAndRetry(lead: String, command: String)
    /// Ask each link to dial now.
    case retry
    /// Clear the state, the harness and the text of the filter.
    case clearFilter
    /// Show each agent again.
    case showAll
    /// Clear the filter, or search the text in each agent of each scope.
    case clearOrSearchAll
}

/// One banner above the fleet: a fault of one device.
public struct FleetNotice: Equatable, Identifiable, Sendable {
    /// The link of the device.
    public var daemon: DaemonID
    /// The SF Symbol of the notice.
    public var symbol: String
    /// The text: what is wrong, in one or two sentences.
    public var text: String
    /// The one next step.
    public var step: NoticeStep?
    /// `true` for a fault of the link. `false` for a limit that does not make the data old.
    public var isLinkFault: Bool

    public var id: String { "\(daemon.rawValue):\(isLinkFault ? "link" : "limit")" }
}

/// What the content area shows in place of the fleet when it has no agent to show.
public struct FleetEmptyState: Equatable, Sendable {
    /// The SF Symbol.
    public var symbol: String
    /// The title, as one short sentence.
    public var title: String
    /// What the user must know.
    public var message: String
    /// The one next step.
    public var step: NoticeStep?
}

/// Builds the notices from the state of the store.
public enum FleetNotices {
    /// The command that starts the daemon in. A LaunchAgent starts it.
    public static let daemonCommand = "orchard --foreground"
    /// The command that prints the hook block.
    public static let hooksCommand = "orchctl hooks print"
    /// The command that starts a Claude Code agent.
    public static let agentCommand = "claude"

    /// The banners, in the order of the device list. A link fault of a device comes before its detection limit.
    ///
    /// A device shows a link banner only when the user sees its data, or when it is this Mac:
    /// a remote device with no daemon, no permission or no answer is only a row of the device list.
    /// So a phone of the same tailnet never gives an alert, and its state word does not flip between rounds.
    public static func banners(for store: FleetStore) -> [FleetNotice] {
        var notices: [FleetNotice] = []
        let devices = store.devices
        var holdsData = Set<DaemonID>()
        for agent in store.agents { holdsData.insert(agent.daemon.id) }
        if let note = store.discoveryNote, devices.contains(where: \.isRemote) {
            notices.append(
                FleetNotice(daemon: discoveryID, symbol: "network.slash", text: note, step: .retry, isLinkFault: true))
        }
        for daemon in devices {
            if let notice = linkBanner(daemon, holdsData: holdsData.contains(daemon.id), store: store) {
                notices.append(notice)
            }
            if daemon.link.isLive, daemon.hasLimitedDetection {
                let hooks = daemon.machine?.hooks == .partial ? "are only partly installed" : "are not installed"
                notices.append(
                    FleetNotice(
                        daemon: daemon.id, symbol: "eye.trianglebadge.exclamationmark",
                        text:
                            "State detection is limited on \(daemon.name): the Claude Code hooks \(hooks). No state has high confidence.",
                        step: .command(lead: "To see the hook block, run", command: hooksCommand), isLinkFault: false))
            }
        }
        return notices
    }

    /// The `DaemonID` of the banner of the discovery. No link has this name.
    public static let discoveryID = DaemonID("discovery")

    private static func linkBanner(_ daemon: DaemonModel, holdsData: Bool, store: FleetStore) -> FleetNotice? {
        guard !daemon.link.isLive else { return nil }
        if daemon.isRemote {
            guard holdsData else { return nil }
        } else if store.agents.isEmpty, daemon.link == .connecting || daemon.link.isNoService {
            // The empty state of the fleet says it. A banner would say it a second time.
            return nil
        }
        let since = daemon.dataAsOfMs.map { " The data is from \(Format.clock(ms: $0, timeZone: store.clock.timeZone))." } ?? ""
        let text: String
        switch daemon.link {
        case .live: return nil
        case .stale: text = "\(daemon.name) does not answer.\(since)"
        case .reconnecting: text = "The link to \(daemon.name) dropped. The app connects again.\(since)"
        case .noDaemon: text = "The daemon on \(daemon.name) does not run.\(since)"
        case .notAllowed: text = "The daemon on \(daemon.name) does not allow this Mac.\(since)"
        case .unreachable: text = "\(daemon.name) does not answer.\(since)"
        case .connecting:
            return FleetNotice(
                daemon: daemon.id, symbol: "dot.radiowaves.left.and.right", text: "Connecting to \(daemon.name).", step: nil,
                isLinkFault: true)
        }
        return FleetNotice(daemon: daemon.id, symbol: "wifi.slash", text: text, step: .retry, isLinkFault: true)
    }

    /// The empty state, or `nil` when the fleet has an agent to show.
    public static func emptyState(for store: FleetStore) -> FleetEmptyState? {
        if case .device(let id) = store.scope, let device = store.daemon(id), store.visibleCount == 0,
            !store.isNarrowed
        {
            return deviceEmptyState(device)
        }
        if store.agents.isEmpty {
            let links = store.devices
            let live = links.filter(\.link.isLive)
            if live.count == 1 {
                return FleetEmptyState(
                    symbol: "square.stack", title: "No agents yet", message: startMessage, step: nil)
            }
            if live.count > 1 {
                return FleetEmptyState(
                    symbol: "square.stack", title: "No agents on \(live.count) devices", message: startMessage, step: nil)
            }
            let local = links.first { !$0.isRemote }
            if links.isEmpty || local.map({ $0.link == .noDaemon }) == true
                && links.allSatisfy({ $0.link.isNoService || $0.link == .connecting })
            {
                let endpoint = local?.endpoint ?? DaemonEndpoint.defaultSocketDisplayPath
                return FleetEmptyState(
                    symbol: "bolt.horizontal.circle", title: "No daemon on this Mac",
                    message: "The app reads the fleet from the daemon at \(endpoint), and tries again on its own.",
                    step: .commandAndRetry(lead: "Start the daemon in a terminal:", command: daemonCommand))
            }
            if links.allSatisfy({ $0.link == .connecting }) {
                return FleetEmptyState(
                    symbol: "dot.radiowaves.left.and.right", title: "Connecting to the daemon",
                    message: "The socket is \(local?.endpoint ?? DaemonEndpoint.defaultSocketDisplayPath).", step: nil)
            }
            return FleetEmptyState(
                symbol: "wifi.slash", title: "No agents to show",
                message: "No link to a daemon is live. The app connects again on its own.", step: .retry)
        }
        guard store.visibleCount == 0 else { return nil }
        if store.isNarrowed {
            let text = Format.display(store.filterText, limit: filterTextLimit)
            let title = text.isEmpty ? "No agent matches the filter" : "No agent matches “\(text)”"
            let hidden = store.counts.total
            return FleetEmptyState(
                symbol: "line.3.horizontal.decrease.circle", title: title,
                message: hidden == 1 ? "1 agent is hidden." : "\(hidden) agents are hidden.",
                step: text.isEmpty || store.scope == .all ? .clearFilter : .clearOrSearchAll)
        }
        if store.scope == .needsAttention {
            return FleetEmptyState(
                symbol: "checkmark.circle", title: "Nothing needs you",
                message: "No agent waits for you, failed or looks suspect.", step: .showAll)
        }
        return FleetEmptyState(
            symbol: "square.dashed", title: "No agents in this group", message: "The group has no agent now.", step: .showAll)
    }

    /// The message of a live fleet with no agent.
    static let startMessage = "Start Claude Code, Codex, Hermes or any agent, and it shows here within 1 second."
    /// The longest filter text in a title. Reason: the title stays on one line in the narrowest content area.
    static let filterTextLimit = 40

    /// The empty state of a device with no agent: its link state and the cause.
    static func deviceEmptyState(_ device: DaemonModel) -> FleetEmptyState {
        switch device.link {
        case .live:
            return FleetEmptyState(
                symbol: "square.stack", title: "No agents on \(device.name)", message: startMessage, step: .showAll)
        case .noDaemon, .notAllowed, .unreachable:
            return FleetEmptyState(
                symbol: device.link.symbol, title: "\(device.link.label) on \(device.name)",
                message: "\(device.linkDetail)\nThe address is \(device.endpoint).", step: .retry)
        case .connecting, .reconnecting, .stale:
            return FleetEmptyState(
                symbol: device.link.symbol, title: "\(device.name): \(device.link.label)",
                message: "\(device.linkDetail)\nThe address is \(device.endpoint).", step: .retry)
        }
    }
}

/// The view of a next step.
struct NoticeStepView: View {
    let step: NoticeStep
    let store: FleetStore

    var body: some View {
        switch step {
        case .command(let lead, let command):
            HStack(spacing: Tokens.Space.s3) {
                Text(lead)
                    .font(Typeface.callout)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
                CommandChip(command: command)
            }
            .fixedSize()
        case .commandAndRetry(let lead, let command):
            VStack(spacing: Tokens.Space.s4) {
                HStack(spacing: Tokens.Space.s3) {
                    Text(lead)
                        .font(Typeface.callout)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                        .lineLimit(1)
                    CommandChip(command: command)
                }
                .fixedSize()
                Button("Retry Now") { store.retryNow() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint("Connects to the daemon again now")
            }
        case .clearOrSearchAll:
            HStack(spacing: Tokens.Space.s3) {
                Button("Clear Filter") { store.clearNarrowing() }
                    .controlSize(.small)
                Button("Search All Agents") { store.scope = .all }
                    .controlSize(.small)
            }
        case .retry:
            Button("Retry Now") { store.retryNow() }
                .controlSize(.small)
                .accessibilityHint("Connects to the daemon again now")
        case .clearFilter:
            Button("Clear Filter") { store.clearNarrowing() }
                .controlSize(.small)
        case .showAll:
            Button("Show All Agents") { store.scope = .all }
                .controlSize(.small)
        }
    }
}

/// The banners of the fleet. Each banner is one row.
struct NoticeBanners: View {
    let store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("NoticeBanners")
        let notices = FleetNotices.banners(for: store)
        if !notices.isEmpty {
            VStack(spacing: 0) {
                ForEach(notices) { notice in
                    HStack(spacing: Tokens.Space.s3) {
                        Image(systemName: notice.symbol)
                            .font(.system(size: Tokens.TypeSize.callout, weight: .semibold))
                            .foregroundStyle(Tokens.Palette.textSecondary.color)
                            .frame(width: Tokens.Size.glyphCard)
                            .accessibilityHidden(true)
                        Text(notice.text)
                            .font(Typeface.callout)
                            .foregroundStyle(Tokens.Palette.textPrimary.color)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Tokens.Space.s4)
                        if let step = notice.step {
                            NoticeStepView(step: step, store: store)
                        }
                    }
                    .padding(.horizontal, Tokens.Space.s5)
                    .padding(.vertical, Tokens.Space.s3)
                    .frame(minHeight: Tokens.Size.countStripHeight)
                    .background(Tokens.Palette.bgRaised.color)
                    .accessibilityElement(children: .contain)
                    Hairline()
                }
            }
        }
    }
}

/// The empty state: an icon, a title, a message and one next step, in the middle of the content area.
struct EmptyStateView: View {
    let state: FleetEmptyState
    let store: FleetStore

    /// The size of the symbol of an empty state.
    static let symbolSize: CGFloat = 36
    /// The largest width of the text of an empty state. Reason: about 60 characters for each line at 13 pt.
    static let textWidth: CGFloat = 420

    var body: some View {
        VStack(spacing: Tokens.Space.s4) {
            Image(systemName: state.symbol)
                .font(.system(size: EmptyStateView.symbolSize, weight: .light))
                .foregroundStyle(Tokens.Palette.textTertiary.color)
                .accessibilityHidden(true)
            VStack(spacing: Tokens.Space.s2) {
                Text(state.title)
                    .font(Typeface.title)
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                    .accessibilityAddTraits(.isHeader)
                Text(state.message)
                    .font(Typeface.body)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: EmptyStateView.textWidth)
            if let step = state.step {
                NoticeStepView(step: step, store: store)
                    .padding(.top, Tokens.Space.s2)
            }
        }
        .padding(Tokens.Space.s7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Tokens.Palette.bgWindow.color)
    }
}
