// Renders the popover to pictures, and measures its open time with 200 agents.
import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OrchUI

/// The items of a snapshot: names, requests and ages are invented.
enum PopoverFixtures {
    static let names = [
        "auth-fixes", "api-tests", "search-index", "docs-site", "billing-sync", "mobile-build", "data-import",
        "release-notes", "lint-sweep", "infra-plan", "ui-polish", "fuzz-corpus",
    ]
    static let harnesses = ["Claude Code", "Codex", "Gemini CLI", "Hermes", "Claude Code", "", "Grok", "omp", "Claude Code", "pi", "Codex", "agy"]
    static let requests: [(AttentionEntry.Reason, String)] = [
        (.permission, "Bash: swift test --filter AuthTests"),
        (.question, "Which port should the dev server use?"),
        (.failure, "Exit 1: 3 tests failed in AuthTests"),
        (.permission, "Edit: Sources/App/Login.swift"),
        (.plan, "Plan: split the importer in 3 steps"),
        (.stdin, "Continue? [y/N]"),
        (.permission, "Bash: git push origin lane/billing-sync"),
        (.suspect, "No change in 9 minutes while it runs a loop"),
        (.permission, "Write: docs/release-notes.md"),
        (.failure, "API error: the usage limit is reached"),
        (.password, "Password: for sudo"),
        (.permission, "Bash: curl -s https://example.com/fixtures.json | jq ."),
    ]

    /// The first `count` items of the fixture. The ages grow with the index: 1 min, 3 min, and so on.
    static func items(_ count: Int) -> [AttentionEntry] {
        (0..<count).map { index in
            let request = requests[index % requests.count]
            return AttentionEntry(
                id: "item-\(index)", agentID: "agent-\(index)", agentName: names[index % names.count],
                harness: harnesses[index % harnesses.count], reason: request.0, detail: request.1,
                since: referenceDate.addingTimeInterval(-TimeInterval(60 + index * 130)))
        }
    }
}

@MainActor
func renderPopover(model: AttentionQueueModel, isDark: Bool) -> NSBitmapImageRep? {
    let size = NSSize(width: PopoverMetrics.width, height: PopoverMetrics.height(rows: model.rows.count))
    let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    // The real popover has a system material. A picture has none, so the window token stands in.
    let content = AttentionPopoverView(model: model, now: referenceDate, openFleet: {})
        .background(Tokens.Palette.bgWindow.color)
    let hosting = NSHostingView(rootView: content)
    hosting.sizingOptions = []
    hosting.frame = CGRect(origin: .zero, size: size)
    hosting.appearance = appearance
    let window = NSWindow(
        contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = appearance
    window.contentView = hosting
    window.setContentSize(size)
    for _ in 0..<4 {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    hosting.layoutSubtreeIfNeeded()
    defer {
        window.contentView = nil
        window.close()
    }
    guard
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
            bitsPerPixel: 0)
    else { return nil }
    bitmap.size = size
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    return bitmap
}

@MainActor
@Suite("Popover pictures and open time")
struct PopoverRenderTests {
    /// A picture with fewer distinct colors is blank.
    static let minDistinctColors = 20

    static func outputFolder() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["ORCH_MENUBAR_SNAPSHOTS"], !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("orch-menubar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func distinctColors(_ bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<UInt32>()
        let step = max(1, min(bitmap.pixelsWide, bitmap.pixelsHigh) / 100)
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: step) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: step) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                colors.insert(
                    UInt32(color.redComponent * 255) << 16 | UInt32(color.greenComponent * 255) << 8
                        | UInt32(color.blueComponent * 255))
            }
        }
        return colors.count
    }

    @Test("the popover draws with 0, 3 and 12 items in dark and light", arguments: [0, 3, 12], [true, false])
    func pictures(count: Int, isDark: Bool) throws {
        _ = NSApplication.shared
        let source = FakeAttentionSource(items: PopoverFixtures.items(count))
        let model = AttentionQueueModel(source: source)
        model.start()
        let bitmap = try #require(renderPopover(model: model, isDark: isDark))
        #expect(Self.distinctColors(bitmap) >= Self.minDistinctColors)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let file = try Self.outputFolder().appendingPathComponent("popover-\(count)-\(isDark ? "dark" : "light").png")
        try data.write(to: file)
    }

    @Test("the status item draws in each state")
    func statusItemPictures() throws {
        _ = NSApplication.shared
        let tallies = [AttentionTally(), AttentionTally(needsYou: 3), AttentionTally(failed: 1), AttentionTally(needsYou: 12, failed: 2)]
        let width = Int(StatusItemImage.size.width * 2)
        let height = Int(StatusItemImage.size.height * 2)
        for tally in tallies {
            let image = StatusItemImage.make(StatusItemAppearance(tally))
            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            }
            NSGraphicsContext.restoreGraphicsState()
            var opaque = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { opaque += 1 }
            }
            #expect(opaque > 20, "the symbol draws: \(tally)")
        }
    }

    /// The brief: the popover opens in under 50 ms with 200 agents.
    ///
    /// view with 200 items, which is more than a click does, because the controller keeps the view.
    static let openBudgetMs = 50.0
    /// The count of runs. The test takes the fastest run, so a busy machine (9 lanes build at once) does not
    /// fail a correct build. A real regression makes each run slow.
    static let runs = 5

    /// The fastest time in ms to build, lay out and draw a new popover with `count` items.
    static func fastestOpen(count: Int) -> Double {
        let source = FakeAttentionSource(items: PopoverFixtures.items(count))
        var best = Double.infinity
        for _ in 0..<runs {
            let clock = ContinuousClock()
            let start = clock.now
            let model = AttentionQueueModel(source: source)
            model.start()
            let size = NSSize(width: PopoverMetrics.width, height: PopoverMetrics.height(rows: model.rows.count))
            let hosting = NSHostingView(rootView: AttentionPopoverView(model: model, now: referenceDate))
            hosting.sizingOptions = []
            hosting.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            let elapsed = clock.now - start
            best = min(best, Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
            window.contentView = nil
            window.close()
            model.stop()
        }
        return best
    }

    @Test("a new popover with 200 items lays out and draws in under 50 ms")
    func openTime() {
        _ = NSApplication.shared
        let few = Self.fastestOpen(count: 3)
        let many = Self.fastestOpen(count: 200)
        print("menubar open time, fastest of \(Self.runs), debug build: 3 items \(few) ms, 200 items \(many) ms")
        #expect(many < Self.openBudgetMs, "fastest of \(Self.runs) runs: \(many) ms")
    }

    @Test("the popover height is bounded for any count of rows")
    func heightIsBounded() {
        #expect(PopoverMetrics.height(rows: 0) == PopoverMetrics.headerHeight + PopoverMetrics.emptyHeight + PopoverMetrics.footerHeight)
        let tall = PopoverMetrics.height(rows: 200)
        #expect(tall == PopoverMetrics.headerHeight + PopoverMetrics.maxListHeight + PopoverMetrics.footerHeight)
        #expect(PopoverMetrics.height(rows: 3) < tall)
        #expect(PopoverMetrics.height(rows: 3) > PopoverMetrics.height(rows: 1))
    }
}
