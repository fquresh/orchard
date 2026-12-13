// The border to the system notification center. A protocol lets the tests use a fake,
// because `UNUserNotificationCenter` needs an app bundle and the test process has none.
import Foundation
@preconcurrency import UserNotifications

/// The identifiers of the categories, the actions and the keys of the notifications of this app.
public nonisolated enum AttentionNotificationID {
    /// The category of a permission item: Approve, Deny and Open.
    public static let decisionCategory = "orch.attention.decision"
    /// The category of each other item: Open.
    public static let openCategory = "orch.attention.open"
    /// The action Approve.
    public static let approve = "orch.attention.approve"
    /// The action Deny.
    public static let deny = "orch.attention.deny"
    /// The action Open.
    public static let open = "orch.attention.open.action"
    /// The key of the item id in the user info.
    public static let itemKey = "itemID"

    /// The command for the action id of a response. A click on the body is the default action and opens the agent.
    /// A dismiss and an unknown action give `nil`.
    public static func command(forAction action: String) -> AttentionCommand? {
        switch action {
        case approve: return .approve
        case deny: return .deny
        case open, UNNotificationDefaultActionIdentifier: return .open
        default: return nil
        }
    }
}

/// One notification, as plain values.
public nonisolated struct AttentionNotificationRequest: Sendable, Equatable {
    /// The request id. It equals the item id, so the same item never posts twice and a withdraw finds it.
    public let id: String
    /// The thread id. The notification center groups the notifications of one agent.
    public let threadID: String
    /// The title: the agent.
    public let title: String
    /// The subtitle: what the agent needs.
    public let subtitle: String
    /// The body: the request in one line.
    public let body: String
    /// The category id. It decides the action buttons.
    public let category: String

    /// Builds the request for an item.
    public init(_ entry: AttentionEntry) {
        id = entry.id
        threadID = entry.agentID
        title = AttentionText.notificationTitle(entry)
        subtitle = AttentionText.notificationSubtitle(entry)
        body = AttentionText.detailLine(entry)
        category = entry.canDecide ? AttentionNotificationID.decisionCategory : AttentionNotificationID.openCategory
    }
}

/// The permission state of the notification center, in the 3 cases that the notifier needs.
public nonisolated enum NotificationAuthorization: Sendable, Equatable {
    /// The user did not decide. The notifier asks once, at the first attention item.
    case notDetermined
    /// Notifications can show.
    case allowed
    /// The user refused, or the app has no bundle. The notifier posts nothing.
    case denied
}

/// The notification center as the notifier uses it.
@MainActor
public protocol AttentionNotificationClient: AnyObject {
    /// Registers the categories and sets the delegate. It never asks for permission.
    /// `onResponse` gets the item id and the command that the user chose.
    func activate(onResponse: @escaping @MainActor (String, AttentionCommand) -> Void)
    /// The permission state now.
    func authorization() async -> NotificationAuthorization
    /// Asks the user for permission. It returns `true` when the user allows.
    func requestAuthorization() async -> Bool
    /// Posts one notification. A failure is not shown to the user.
    func post(_ request: AttentionNotificationRequest) async
    /// Removes the delivered and the pending notifications with these ids.
    func withdraw(ids: [String])
}

/// The real notification center. Outside an app bundle (a test, `swift run`) it does nothing and says `denied`.
@MainActor
public final class SystemNotificationClient: NSObject, AttentionNotificationClient, UNUserNotificationCenterDelegate {
    private var onResponse: (@MainActor (String, AttentionCommand) -> Void)?

    /// Creates the client. It does not touch the notification center.
    public override init() {
        super.init()
    }

    /// `true` when the process is an app bundle. `UNUserNotificationCenter.current()` fails without a bundle.
    private static var hasBundle: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    private var center: UNUserNotificationCenter? {
        Self.hasBundle ? UNUserNotificationCenter.current() : nil
    }

    public func activate(onResponse: @escaping @MainActor (String, AttentionCommand) -> Void) {
        self.onResponse = onResponse
        guard let center else { return }
        center.delegate = self
        // Approve and Deny need an unlocked device. Open brings the app to the front.
        let approve = UNNotificationAction(
            identifier: AttentionNotificationID.approve, title: "Approve", options: [.authenticationRequired])
        let deny = UNNotificationAction(
            identifier: AttentionNotificationID.deny, title: "Deny", options: [.authenticationRequired])
        let open = UNNotificationAction(identifier: AttentionNotificationID.open, title: "Open", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: AttentionNotificationID.decisionCategory, actions: [approve, deny, open],
                intentIdentifiers: [], options: []),
            UNNotificationCategory(
                identifier: AttentionNotificationID.openCategory, actions: [open], intentIdentifiers: [], options: []),
        ])
    }

    public func authorization() async -> NotificationAuthorization {
        guard let center else { return .denied }
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: return .notDetermined
        case .authorized, .provisional, .ephemeral: return .allowed
        default: return .denied
        }
    }

    public func requestAuthorization() async -> Bool {
        guard let center else { return false }
        return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    public func post(_ request: AttentionNotificationRequest) async {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.subtitle = request.subtitle
        content.body = request.body
        content.threadIdentifier = request.threadID
        content.categoryIdentifier = request.category
        content.sound = .default
        content.userInfo = [AttentionNotificationID.itemKey: request.id]
        try? await center.add(UNNotificationRequest(identifier: request.id, content: content, trigger: nil))
    }

    public func withdraw(ids: [String]) {
        guard let center, !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    // The center calls the delegate on a background queue, so these methods are not main actor isolated.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let itemID = response.notification.request.content.userInfo[AttentionNotificationID.itemKey] as? String
        guard let itemID, let command = AttentionNotificationID.command(forAction: action) else { return }
        await MainActor.run { self.onResponse?(itemID, command) }
    }
}
