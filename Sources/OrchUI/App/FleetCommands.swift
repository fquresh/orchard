import AppKit
import OrchCore
import SwiftUI

/// The menu commands of the main window.
public struct FleetCommands: Commands {
    let store: FleetStore

    /// Creates the commands for a store.
    public init(store: FleetStore) {
        self.store = store
    }

    public var body: some Commands {
        // Control-Command-S shows or hides the sidebar. Control-Command-I shows or hides the inspector.
        // The window places its own columns (WindowColumns), so the system commands of a split view do not reach it.
        CommandGroup(after: .sidebar) {
            Button("Machines & Catch-Up") { store.isMachinesPresented.toggle() }
                .keyboardShortcut("m", modifiers: [.shift, .command])
            Button(store.isSidebarHidden ? "Show Sidebar" : "Hide Sidebar") { store.isSidebarHidden.toggle() }
                .keyboardShortcut("s", modifiers: [.control, .command])
            Button(store.isInspectorPresented ? "Hide Inspector" : "Show Inspector") {
                store.isInspectorPresented.toggle()
            }
            .keyboardShortcut("i", modifiers: [.control, .command])
        }
        CommandGroup(replacing: .help) {
            Button("Welcome & Setup Guide…") { store.isOnboardingPresented = true }
            Button("Connect a Second Mac…") { store.isTailscaleSetupPresented = true }
        }
        CommandGroup(replacing: .newItem) {
            Menu("Copy Fleet Summary") {
                Button("Hide Project and Branch Names (JSON)") { copyFleet(includeNames: false) }
                Button("Include Project and Branch Names (JSON)") { copyFleet(includeNames: true) }
            }
        }
        CommandGroup(after: .textEditing) {
            Button("Filter Agents") { store.focusFilter() }
                .keyboardShortcut("f", modifiers: .command)
            // Command-K opens the command palette.
            Button("Command Palette") { store.isPalettePresented = true }
                .keyboardShortcut("k", modifiers: .command)
            Button("Next Attention Item") { store.selectNextAttention() }
                .keyboardShortcut("a", modifiers: [.option, .command])
        }
        CommandGroup(before: .sidebar) {
            ThemePicker().pickerStyle(.menu)
            Divider()
            Toggle("Cards", isOn: modeBinding(.cards))
                .keyboardShortcut("1", modifiers: .command)
            Toggle("Table", isOn: modeBinding(.table))
                .keyboardShortcut("2", modifiers: .command)
            Divider()
            Button("Refresh Fleet State") { store.retryNow() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
        }
    }

    private func copyFleet(includeNames: Bool) {
        let json = store.fleetReport(includeNames: includeNames)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(String(decoding: json.encoded(), as: UTF8.self), forType: .string)
    }

    private func modeBinding(_ mode: FleetViewMode) -> Binding<Bool> {
        Binding(
            get: { store.viewMode == mode },
            set: { if $0 { store.viewMode = mode } })
    }
}

/// The keys of the user defaults of the app.
public nonisolated enum FleetPreferences {
    /// The view mode at launch: `cards` or `table`.
    public static let viewModeKey = "fleet.viewMode"

    /// The view mode at launch. A value that this build does not know gives the card mode.
    public static func viewMode(in defaults: UserDefaults) -> FleetViewMode {
        defaults.string(forKey: viewModeKey).flatMap(FleetViewMode.init(rawValue:)) ?? .cards
    }

    /// The manual hosts, as a list of `host:port` texts.
    public static let manualHostsKey = "fleet.manualHosts"
    /// The largest count of manual hosts. Reason: each host is one link, and the daemon allows 4 clients;
    /// 32 hosts is far above a personal fleet and bounds the links that a bad defaults file can make.
    public static let maxManualHosts = 32

    /// The manual hosts of the defaults. An entry that does not parse, and each entry after the limit, is skipped.
    public static func manualHosts(in defaults: UserDefaults) -> [ManualHost] {
        let texts = defaults.array(forKey: manualHostsKey)?.compactMap { $0 as? String } ?? []
        var seen = Set<ManualHost>()
        let hosts = texts.compactMap(ManualHost.init(parsing:)).filter { seen.insert($0).inserted }
        return Array(hosts.prefix(maxManualHosts))
    }

    /// Saves the manual hosts.
    public static func setManualHosts(_ hosts: [ManualHost], in defaults: UserDefaults) {
        defaults.set(hosts.map(\.description), forKey: manualHostsKey)
    }
}

/// The settings window: the devices and their links, the manual hosts, and the view mode at launch.
public struct FleetSettingsView: View {
    let store: FleetStore
    @AppStorage(FleetPreferences.viewModeKey) private var launchMode = FleetViewMode.cards.rawValue
    @AppStorage(LocalReport.key) private var shareReport = false
    @Environment(\.openWindow) private var openWindow
    @State private var newHost = ""

    /// The width of the settings window. Reason: fits the socket path of a test directory in one line.
    static let width: CGFloat = 480

    /// Creates the view.
    public init(store: FleetStore) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section("Appearance") { ThemePicker().pickerStyle(.segmented) }
            Section("Local agents") {
                Toggle("Share anonymous fleet status", isOn: $shareReport)
                    .onChange(of: shareReport) { _, enabled in
                        LocalReport.publish(enabled ? store.localReport() : nil)
                    }
                Text("Updates ~/.orchard/fleet.json every 15 seconds. Includes states, providers, token counts and times. Agents can send this data to their model provider. Turn off to remove the file.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Devices") {
                Button("Guided Tailscale Setup…") {
                    openWindow(id: "fleet")
                    store.isTailscaleSetupPresented = true
                }
                ForEach(store.devices) { daemon in
                    LabeledContent(daemon.name) {
                        VStack(alignment: .trailing, spacing: Tokens.Space.s1) {
                            Text(daemon.link.label)
                            Text(daemon.endpoint)
                                .font(Typeface.monoSmall)
                                .foregroundStyle(Tokens.Palette.textSecondary.color)
                                .textSelection(.enabled)
                        }
                    }
                    .help(daemon.linkDetail + (daemon.daemonVersion.map { " Daemon version \($0)." } ?? ""))
                }
                Text(
                    "Orchard checks Tailscale every minute. Allow this Mac on the other Mac first. "
                        + "The environment variable \(DaemonEndpoint.socketEnvironmentKey) replaces the socket path of this Mac."
                )
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
                if let note = store.discoveryNote {
                    Text(note)
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
            }
            Section("Extra hosts") {
                ForEach(store.manualHosts, id: \.self) { host in
                    HStack {
                        Text(host.description)
                            .font(Typeface.monoSmall)
                        Spacer()
                        Button("Remove") {
                            store.setManualHosts(store.manualHosts.filter { $0 != host })
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Remove \(host.description)")
                    }
                }
                HStack {
                    TextField("host:port", text: $newHost)
                        .font(Typeface.monoSmall)
                        .onSubmit(addHost)
                        .accessibilityLabel("New host, as host colon port")
                    Button("Add", action: addHost)
                        .disabled(ManualHost(parsing: newHost) == nil)
                }
                Text("Each host gets a link to its daemon. The default port is \(OrchProtocol.defaultPort).")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Section("Fleet") {
                Picker("View at launch", selection: $launchMode) {
                    ForEach(FleetViewMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
            }
            AttentionSettingsSection()
        }
        .formStyle(.grouped)
        .frame(width: FleetSettingsView.width)
        .frame(height: 580)
    }

    private func addHost() {
        guard let host = ManualHost(parsing: newHost) else { return }
        store.setManualHosts(store.manualHosts + [host])
        newHost = ""
    }
}
