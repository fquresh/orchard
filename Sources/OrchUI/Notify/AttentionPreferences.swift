// The preference that turns the notifications off, and its row for the settings window.
import Foundation
import SwiftUI

/// The keys of the user defaults of the attention surfaces.
public nonisolated enum AttentionPreferences {
    /// `true` (the default) lets the app post notifications of attention items.
    public static let notificationsKey = "attention.notifications"

    /// The value of the preference. An absent value gives `true`.
    public static func notificationsEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: notificationsKey) as? Bool ?? true
    }

    /// Sets the preference.
    public static func setNotificationsEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: notificationsKey)
    }
}

/// A settings section with the switch for the notifications. The app puts it into its settings window.
public struct AttentionSettingsSection: View {
    @AppStorage(AttentionPreferences.notificationsKey) private var enabled = true

    /// Creates the section.
    public init() {}

    public var body: some View {
        Section("Notifications") {
            Toggle("Notify when an agent needs me or fails", isOn: $enabled)
            Text("One notification for each request, at most one each 10 seconds for one agent. The menu bar and the Dock badge stay on.")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
    }
}
