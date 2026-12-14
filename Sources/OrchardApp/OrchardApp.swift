// The app target: the scenes only. Each view, each command and the session live in OrchUI.
import AppKit
import OrchUI
import SwiftUI

@main
struct OrchardApp: App {
    @AppStorage(OrchardTheme.key) private var theme = OrchardTheme.orchard
    @State private var session: FleetSession

    /// Turns off the window restoration of AppKit, then starts the link before the first view.
    ///
    /// Restoration: macOS keeps a saved state for each app. A state with no window (an app that quit with its window
    /// closed) made each later launch open no window until a Dock click, and `.defaultLaunchBehavior` did not win
    /// over it. The app has one window, and its frame comes from the frame autosave, so restoration adds nothing.
    /// It also drops the restoration snapshot of about 16 MB.
    ///
    /// The link: the first replica arrives while the window builds.
    init() {
        UserDefaults.standard.register(defaults: [OrchardApp.ignoreStateKey: true])
        let saved = UserDefaults.standard.string(forKey: OrchardTheme.key) ?? ""
        (OrchardTheme(rawValue: saved) ?? .orchard).activate()
        let session = FleetSession()
        session.startLink()
        session.waitForFirstReplica()
        _session = State(initialValue: session)
    }

    /// The AppKit key that skips the saved state at launch and saves none at quit.
    static let ignoreStateKey = "ApplePersistenceIgnoreState"

    var body: some Scene {
        Window("Orchard", id: "fleet") {
            FleetRoot(session: session)
                .preferredColorScheme(theme == .light ? .light : .dark)
                .tint(theme == .orchard ? Tokens.Palette.accentSelection.color : .accentColor)
        }
        .defaultSize(Tokens.Size.windowDefault)
        .commands { FleetCommands(store: session.store) }

        Settings {
            FleetSettingsView(store: session.store)
                .preferredColorScheme(theme == .light ? .light : .dark)
                .tint(theme == .orchard ? Tokens.Palette.accentSelection.color : .accentColor)
        }
    }
}

/// The root of the fleet window. After the first fleet frame it starts the rest of the session and the attention
/// surfaces: the menu bar item, the notifications and the Dock badge.
private struct FleetRoot: View {
    let session: FleetSession
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        FleetWindowView(store: session.store)
            // The card buttons and the card menu send their commands through the session.
            .environment(\.cardActions, session.cardActions)
            .onAppear {
                let session = session
                let openWindow = openWindow
                session.store.launch.afterFirstFleetFrame {
                    session.startDeferred()
                    if OnboardingPreferences.shouldShowOnLaunch() {
                        session.store.isOnboardingPresented = true
                    }
                    session.startAttention {
                        openWindow(id: "fleet")
                        NSApp.activate()
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                session.stop()
            }
    }
}
