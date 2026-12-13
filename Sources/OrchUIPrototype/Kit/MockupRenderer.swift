// Renders the mockups to PNG files, with the off-screen method of OrchSnapshot.
import AppKit
import OrchCore
import OrchUI
import SwiftUI

/// Renders the mockups.
public enum MockupRenderer {
    /// The scale of each picture. Reason: 2x keeps text sharp enough to check a cut letter.
    static let scale: CGFloat = 2
    /// Run loop turns and their length before the capture.
    static let settleTurns = 3
    static let settleSeconds = 0.1

    struct Mockup {
        let name: String
        let size: CGSize
        let dark: Bool
        let view: AnyView
    }

    static func window(_ config: MockWindowConfig) -> AnyView { AnyView(MockWindow(config: config)) }

    static var mockups: [Mockup] {
        var list: [Mockup] = []
        for dark in [true, false] {
            let suffix = dark ? "dark" : "light"
            list.append(
                Mockup(
                    name: "01-fleet-1280-\(suffix)", size: CGSize(width: 1_280, height: 800), dark: dark,
                    view: window(MockWindowConfig(width: 1_280, height: 800, selected: MockFleet.claudeWorking.title))))
            list.append(
                Mockup(name: "03-card-states-\(suffix)", size: CGSize(width: 1_120, height: 520), dark: dark, view: AnyView(cardSheet)))
        }
        list.append(
            Mockup(
                name: "02-fleet-900-dark", size: CGSize(width: 900, height: 720), dark: true,
                view: window(MockWindowConfig(width: 900, height: 720))))
        list.append(
            Mockup(
                name: "04-inspector-progress-dark", size: CGSize(width: 1_280, height: 800), dark: true,
                view: window(
                    MockWindowConfig(
                        width: 1_280, height: 800, inspector: MockFleet.claudeWorking, selected: MockFleet.claudeWorking.title))))
        list.append(
            Mockup(
                name: "05-harness-cards-dark", size: CGSize(width: 1_080, height: 184), dark: true, view: AnyView(harnessSheet)))
        list.append(
            Mockup(name: "06-empty-and-error-dark", size: CGSize(width: 1_200, height: 760), dark: true, view: AnyView(emptySheet)))
        list.append(
            Mockup(
                name: "07-stale-link-dark", size: CGSize(width: 1_280, height: 800), dark: true,
                view: window(
                    MockWindowConfig(
                        width: 1_280, height: 800, attention: MockFleet.attention.map(staleOnWorker),
                        active: MockFleet.active.map(staleOnWorker),
                        banner: "No link to worker since 16:20. Its 7 cards show old data."))))
        list.append(
            Mockup(
                name: "08-fleet-1728-dark", size: CGSize(width: 1_728, height: 1_000), dark: true,
                view: window(MockWindowConfig(width: 1_728, height: 1_000))))
        return list
    }

    /// Marks each agent on the device "worker" as stale, for the stale-link mockup.
    static func staleOnWorker(_ agent: MockAgent) -> MockAgent {
        var agent = agent
        if agent.device == "worker" { agent.isStale = true }
        return agent
    }

    /// Each main card state, 3 columns, with one hover and one selection.
    static var cardSheet: some View {
        let agents: [MockAgent] = [
            MockFleet.needsPermission, MockFleet.needsQuestion, MockFleet.failed, MockFleet.suspect, MockFleet.claudeWorking,
            MockFleet.hermesWorking, MockFleet.processNoPlan, MockFleet.ready, MockFleet.readyNoPlan, MockFleet.staleWorking,
            MockFleet.idle[0], MockFleet.idle[1],
        ]
        return sheet(agents, columns: 4, width: 260, selected: MockFleet.claudeWorking.title, hovered: MockFleet.ready.title)
    }

    static var harnessSheet: some View {
        sheet([MockFleet.claudeWorking, MockFleet.hermesWorking, MockFleet.processNoPlan], columns: 3, width: 336)
    }

    static func sheet(_ agents: [MockAgent], columns: Int, width: CGFloat, selected: String? = nil, hovered: String? = nil)
        -> some View
    {
        let rows = stride(from: 0, to: agents.count, by: columns).map { Array(agents[$0..<min(agents.count, $0 + columns)]) }
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 12) {
                    ForEach(rows[index]) { agent in
                        MockCard(agent: agent, isSelected: agent.title == selected, isHovered: agent.title == hovered)
                            .frame(width: width)
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Tokens.Palette.bgWindow.color)
    }

    static var emptySheet: some View {
        let kinds = MockEmptyState.Kind.allCases
        return VStack(spacing: 1) {
            HStack(spacing: 1) {
                MockEmptyState(kind: kinds[0])
                MockEmptyState(kind: kinds[1])
            }
            HStack(spacing: 1) {
                MockEmptyState(kind: kinds[2])
                MockEmptyState(kind: kinds[3])
            }
        }
        .background(Tokens.Palette.borderSubtle.color)
    }

    /// Renders each mockup into the folder. Returns the exit status: 0 when each picture has content.
    public static func renderAll(into folder: URL) -> Int32 {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            print("OrchProto mockups: cannot create \(folder.path)")
            return 1
        }
        var failures = 0
        for mockup in mockups {
            guard let data = render(mockup) else {
                print("FAIL  \(mockup.name)")
                failures += 1
                continue
            }
            do {
                try data.write(to: folder.appendingPathComponent("\(mockup.name).png"), options: .atomic)
                print("ok    \(mockup.name).png")
            } catch {
                print("FAIL  \(mockup.name): \(error.localizedDescription)")
                failures += 1
            }
        }
        return failures == 0 ? 0 : 1
    }

    static func render(_ mockup: Mockup) -> Data? {
        let size = mockup.size
        let appearance = NSAppearance(named: mockup.dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: mockup.view.frame(width: size.width, height: size.height))
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.appearance = appearance
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        for _ in 0..<settleTurns {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(settleSeconds))
        }
        defer {
            window.contentView = nil
            window.close()
        }
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        bitmap.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }
}
