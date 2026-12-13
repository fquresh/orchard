// The notifier with a fake notification center and a fake timer: permission timing, grouping, actions, withdraw.
import Foundation
import Testing

@testable import OrchUI

@MainActor
final class FakeNotificationClient: AttentionNotificationClient {
    var state: NotificationAuthorization = .notDetermined
    /// What the user answers to the permission prompt.
    var userAllows = true
    var activated = 0
    var authorizationAsks = 0
    var posted: [AttentionNotificationRequest] = []
    var withdrawn: [String] = []
    var respond: (@MainActor (String, AttentionCommand) -> Void)?

    func activate(onResponse: @escaping @MainActor (String, AttentionCommand) -> Void) {
        activated += 1
        respond = onResponse
    }

    func authorization() async -> NotificationAuthorization { state }

    /// Runs while the prompt is open. A test uses it to change the source in that time.
    var onRequestAuthorization: (@MainActor () -> Void)?

    func requestAuthorization() async -> Bool {
        authorizationAsks += 1
        onRequestAuthorization?()
        state = userAllows ? .allowed : .denied
        return userAllows
    }

    func post(_ request: AttentionNotificationRequest) async { posted.append(request) }

    func withdraw(ids: [String]) { withdrawn.append(contentsOf: ids) }
}

/// A timer that does not run. The test fires it by hand.
@MainActor
final class FakeWakeTimer {
    var scheduled: [(delay: TimeInterval, fire: @MainActor () -> Void)] = []
    var cancelled = 0

    var scheduler: AttentionNotifier.WakeScheduler {
        { [self] delay, fire in
            scheduled.append((delay, fire))
            return { [self] in cancelled += 1 }
        }
    }
}

@MainActor
@Suite("Attention notifier")
struct AttentionNotifierTests {
    /// A defaults suite in memory for each test. The real defaults stay untouched (build context, rule 9).
    static func makeDefaults() -> UserDefaults {
        let name = "orch.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor
    struct Rig {
        let source: FakeAttentionSource
        let client = FakeNotificationClient()
        let timer = FakeWakeTimer()
        let defaults: UserDefaults
        let notifier: AttentionNotifier
        var now: Date

        init(items: [AttentionEntry] = []) {
            source = FakeAttentionSource(items: items)
            defaults = AttentionNotifierTests.makeDefaults()
            let clockBox = ClockBox(referenceDate)
            self.clockBox = clockBox
            notifier = AttentionNotifier(
                source: source, client: client, defaults: defaults, clock: { clockBox.now }, scheduleWake: timer.scheduler)
            now = referenceDate
        }

        let clockBox: ClockBox

        func advance(_ seconds: TimeInterval) { clockBox.now = clockBox.now.addingTimeInterval(seconds) }
    }

    final class ClockBox: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    @Test("start registers the actions and asks for no permission")
    func startAsksNothing() async {
        let rig = Rig(items: [])
        rig.notifier.start()
        await rig.notifier.flush()
        #expect(rig.client.activated == 1)
        #expect(rig.client.authorizationAsks == 0)
        #expect(rig.client.posted.isEmpty)
    }

    @Test("the first attention item asks for permission once and then posts")
    func permissionAtFirstItem() async {
        let rig = Rig()
        rig.notifier.start()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 0)

        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 1)
        #expect(rig.client.posted.map(\.id) == ["1"])

        rig.advance(30)
        rig.source.items.append(entry("2", agent: "other", age: 1))
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 1, "the user decided once")
        #expect(rig.client.posted.map(\.id) == ["1", "2"])
    }

    @Test("an item that is resolved while the permission prompt waits is not posted")
    func resolvedDuringPrompt() async {
        let rig = Rig()
        rig.client.onRequestAuthorization = { rig.source.items = [] }
        rig.notifier.start()
        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 1)
        #expect(rig.client.posted.isEmpty)
    }

    @Test("a user who refuses gets no notification, and no second prompt")
    func refused() async {
        let rig = Rig()
        rig.client.userAllows = false
        rig.notifier.start()
        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        rig.advance(30)
        rig.source.items.append(entry("2", agent: "other", age: 1))
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 1)
        #expect(rig.client.posted.isEmpty)
    }

    @Test("the preference off posts nothing and asks nothing")
    func preferenceOff() async {
        let rig = Rig()
        AttentionPreferences.setNotificationsEnabled(false, in: rig.defaults)
        rig.notifier.start()
        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.authorizationAsks == 0)
        #expect(rig.client.posted.isEmpty)
        #expect(AttentionPreferences.notificationsEnabled(in: rig.defaults) == false)
    }

    @Test("the preference is on when absent")
    func preferenceDefault() {
        #expect(AttentionPreferences.notificationsEnabled(in: Self.makeDefaults()))
    }

    @Test("a permission item gets the decision category, other items get the open category, and the agent is the thread")
    func categoriesAndThread() async {
        let rig = Rig()
        rig.client.state = .allowed
        rig.notifier.start()
        rig.source.items = [entry("p", agent: "a1", age: 1), entry("q", agent: "a2", reason: .question, age: 1), entry("f", agent: "a3", reason: .failure, age: 1)]
        await settle()
        await rig.notifier.flush()
        let byID = Dictionary(uniqueKeysWithValues: rig.client.posted.map { ($0.id, $0) })
        #expect(byID["p"]?.category == AttentionNotificationID.decisionCategory)
        #expect(byID["q"]?.category == AttentionNotificationID.openCategory)
        #expect(byID["f"]?.category == AttentionNotificationID.openCategory)
        #expect(byID["p"]?.threadID == "a1")
        #expect(byID["p"]?.title == "auth-fixes")
        #expect(byID["p"]?.body == "Bash: swift test")
    }

    @Test("a second item of one agent inside 10 s waits for the timer, and posts when the timer fires")
    func rateLimitWithTimer() async {
        let rig = Rig()
        rig.client.state = .allowed
        rig.notifier.start()
        rig.source.items = [entry("1", agent: "a", age: 1)]
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.posted.map(\.id) == ["1"])

        rig.advance(4)
        rig.source.items.append(entry("2", agent: "a", reason: .question, age: 1))
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.posted.map(\.id) == ["1"])
        guard let timer = rig.timer.scheduled.last else {
            Issue.record("no timer was scheduled")
            return
        }
        #expect(abs(timer.delay - 6) < 0.001, "10 s after the first, 4 s have passed")

        rig.advance(6)
        timer.fire()
        await rig.notifier.flush()
        #expect(rig.client.posted.map(\.id) == ["1", "2"])
    }

    @Test("a new look cancels the old timer")
    func timerCancelled() async {
        let rig = Rig()
        rig.client.state = .allowed
        rig.notifier.start()
        rig.source.items = [entry("1", agent: "a", age: 1)]
        await settle()
        rig.advance(1)
        rig.source.items.append(entry("2", agent: "a", age: 1))
        await settle()
        let before = rig.timer.cancelled
        rig.source.items.append(entry("3", agent: "b", age: 1))
        await settle()
        #expect(rig.timer.cancelled > before)
        rig.notifier.stop()
    }

    @Test("an item that is resolved leaves the notification center")
    func withdrawOnResolve() async {
        let rig = Rig()
        rig.client.state = .allowed
        rig.notifier.start()
        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        rig.source.items = []
        await settle()
        #expect(rig.client.withdrawn == ["1"])
    }

    @Test("Approve, Deny and Open of a notification run the command on the source")
    func responses() async {
        let rig = Rig(items: [entry("1", age: 1)])
        rig.client.state = .allowed
        rig.notifier.start()
        rig.client.respond?("1", .approve)
        await settle()
        rig.client.respond?("1", .open)
        await settle()
        #expect(rig.source.commands.map(\.command) == [.approve, .open])
        #expect(rig.source.commands.map(\.id) == ["1", "1"])
    }

    @Test("the action ids map to commands, a click on the body opens, and a dismiss does nothing")
    func actionMapping() {
        #expect(AttentionNotificationID.command(forAction: AttentionNotificationID.approve) == .approve)
        #expect(AttentionNotificationID.command(forAction: AttentionNotificationID.deny) == .deny)
        #expect(AttentionNotificationID.command(forAction: AttentionNotificationID.open) == .open)
        #expect(AttentionNotificationID.command(forAction: "com.apple.UNNotificationDefaultActionIdentifier") == .open)
        #expect(AttentionNotificationID.command(forAction: "com.apple.UNNotificationDismissActionIdentifier") == nil)
        #expect(AttentionNotificationID.command(forAction: "something.else") == nil)
    }

    @Test("a stopped notifier posts nothing")
    func stopped() async {
        let rig = Rig()
        rig.client.state = .allowed
        rig.notifier.start()
        rig.notifier.stop()
        rig.source.items = [entry("1", age: 1)]
        await settle()
        await rig.notifier.flush()
        #expect(rig.client.posted.isEmpty)
    }

    @Test("outside an app bundle the system client says denied and does nothing")
    func systemClientWithoutBundle() async {
        let client = SystemNotificationClient()
        client.activate { _, _ in }
        #expect(await client.authorization() == .denied)
        #expect(await client.requestAuthorization() == false)
        await client.post(AttentionNotificationRequest(entry("1")))
        client.withdraw(ids: ["1"])
    }
}

@MainActor
final class FakeDockTile: DockBadgeTarget {
    var badgeLabel: String?
    var writes = 0
}

@MainActor
@Suite("Dock badge")
struct DockBadgeTests {
    @Test("the label is the count, nothing for 0, and 99+ above 99")
    func labels() {
        #expect(DockBadge.label(needsYou: 0) == nil)
        #expect(DockBadge.label(needsYou: -3) == nil)
        #expect(DockBadge.label(needsYou: 1) == "1")
        #expect(DockBadge.label(needsYou: 99) == "99")
        #expect(DockBadge.label(needsYou: 100) == "99+")
    }

    @Test("the badge follows the count of Needs you, not the failures")
    func follows() async {
        let source = FakeAttentionSource(items: [entry("1"), entry("2", reason: .failure)])
        let tile = FakeDockTile()
        let controller = DockBadgeController(source: source, target: tile)
        controller.start()
        #expect(tile.badgeLabel == "1")
        source.items.append(entry("3", reason: .question))
        await settle()
        #expect(tile.badgeLabel == "2")
        source.items.removeAll { $0.reason.needsYou }
        await settle()
        #expect(tile.badgeLabel == nil)
        controller.stop()
        source.items.append(entry("4"))
        await settle()
        #expect(tile.badgeLabel == nil, "a stopped controller does not write")
    }

    @Test("stop removes the badge")
    func stopClears() {
        let source = FakeAttentionSource(items: [entry("1")])
        let tile = FakeDockTile()
        let controller = DockBadgeController(source: source, target: tile)
        controller.start()
        #expect(tile.badgeLabel == "1")
        controller.stop()
        #expect(tile.badgeLabel == nil)
    }
}
