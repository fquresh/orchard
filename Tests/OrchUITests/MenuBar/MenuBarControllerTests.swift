// The controller of the status item with a fake source: the title, the image and the stop.
// The test process is no app, so the item does not show on screen. The test reads the button of the item.
import AppKit
import Testing

@testable import OrchUI

@MainActor
@Suite("Menu bar controller")
struct MenuBarControllerTests {
    @Test("the item shows the count of Needs you and follows the source")
    func followsSource() async throws {
        _ = NSApplication.shared
        let source = FakeAttentionSource()
        let controller = MenuBarController(source: source)
        controller.start()
        defer { controller.stop() }
        let button = try #require(controller.statusItem?.button)
        #expect(button.attributedTitle.string.isEmpty)
        #expect(button.image != nil)

        source.items = [entry("1"), entry("2", reason: .question), entry("3", reason: .failure)]
        await settle()
        #expect(button.attributedTitle.string == " 2")
        #expect(button.accessibilityLabel() == "Agent fleet, 2 agents need you, 1 failed")

        source.items = []
        await settle()
        #expect(button.attributedTitle.string.isEmpty)
        #expect(button.accessibilityLabel() == "Agent fleet, all clear")
    }

    @Test("the popover is as tall as its rows, and it is bounded")
    func popoverSize() async throws {
        _ = NSApplication.shared
        let source = FakeAttentionSource(items: PopoverFixtures.items(3))
        let controller = MenuBarController(source: source)
        controller.start()
        defer { controller.stop() }
        await settle()
        #expect(controller.popover?.contentSize.height == PopoverMetrics.height(rows: 3))
        source.items = PopoverFixtures.items(200)
        await settle()
        #expect(controller.popover?.contentSize.height == PopoverMetrics.height(rows: 200))
        #expect(controller.popover?.contentSize.width == PopoverMetrics.width)
    }

    @Test("stop removes the item, and a second start works")
    func stopAndRestart() throws {
        _ = NSApplication.shared
        let controller = MenuBarController(source: FakeAttentionSource())
        controller.start()
        controller.start()
        #expect(controller.statusItem != nil)
        controller.stop()
        #expect(controller.statusItem == nil)
        controller.stop()
        controller.start()
        #expect(controller.statusItem != nil)
        controller.stop()
    }

    @Test("the surfaces object starts and stops the 3 surfaces with no crash and no permission prompt")
    func surfaces() async {
        _ = NSApplication.shared
        let source = FakeAttentionSource(items: [entry("1")])
        let defaults = UserDefaults(suiteName: "orch.test.\(UUID().uuidString)")!
        let surfaces = AttentionSurfaces(source: source, defaults: defaults)
        surfaces.start()
        await settle()
        surfaces.stop()
    }
}
