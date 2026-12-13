// `OrchProto shots`: pictures of the fleet views with a synthetic daemon, in dark and in light, and the open time of
// the diff tab in the real fleet window. The views have a real DaemonClient on a unix socket. The daemon serves a synthetic terminal and a synthetic diff,
// so the terminal tab and the diff tab show content. No real session data goes into a picture.
import AppKit
import Foundation
import OrchCore
import OrchTransport
import OrchUI
import Synchronization
import SwiftUI

/// The picture tool views.
@MainActor
enum Shots {
    /// The size of the window. Reason: the default window, where rule I1 opens the inspector.
    static let windowSize = CGSize(width: 1280, height: 800)
    /// The time for the first layout, in seconds. Reason: fonts and the first frames settle.
    static let settleSeconds = 1.0
    /// The time for a view to show its stream or its result, in seconds. Reason: a loopback answer takes milliseconds.
    static let contentSeconds = 0.8
    /// The longest wait for the link or a diff, in seconds. Reason: it detects a hang only.
    static let waitLimit = 10.0
    /// The lines of the large diff of the timing.
    static let largeDiffLines = 20_000
    /// The trials of each timing. Reason: enough for a median.
    static let timingTrials = 5

    /// Writes the pictures into `folder` and prints the diff open times. It never returns.
    static func run(folder: String) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let base = "/tmp/orchshot-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        do {
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            print("shots: \(error)")
            exit(1)
        }
        let daemon = SyntheticDaemon()
        let socket = base + "/d.sock"
        let server = DaemonServer(
            configuration: ServerHub.Configuration(
                daemon: DaemonInfo(version: "0.1.0", machineID: "m-shots", epoch: UUID().uuidString, os: "macOS 26.5", startedMs: 0)),
            handlers: DaemonServer.Handlers(command: { daemon.command($0) }, streams: daemon))
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: socket)),
            client: ClientInfo(name: "orchproto-shots", version: "0.1.0", instance: UUID().uuidString))
        Task {
            do {
                let listener = try await NIOListener.bind(.unixSocket(path: socket))
                Task { await server.serve(listener) }
                await client.start()
            } catch {
                print("shots: the synthetic daemon did not start: \(error)")
                exit(1)
            }
        }
        var status: Int32 = 0
        for isDark in [true, false] {
            status |= shoot(isDark: isDark, client: client, daemon: daemon, folder: folder)
        }
        status |= timeDiff(client: client, daemon: daemon)
        try? FileManager.default.removeItem(atPath: base)
        exit(status)
    }

    /// Writes the 3 pictures of one appearance. Returns 0 when each picture has content.
    ///
    /// The pictures use `FleetSnapshotView` in a borderless window off screen: the chrome of the split view and the
    /// toolbar does not draw into a bitmap, and a process may not capture the screen without a permission.
    static func shoot(isDark: Bool, client: DaemonClient, daemon: SyntheticDaemon, folder: String) -> Int32 {
        guard let store = try? FleetFixtures.store(for: .fleet1280) else {
            print("shots: the fixture is not valid")
            return 1
        }
        let actions = FleetActions(store: store) { _ in client }
        store.actions = actions
        store.isInspectorPresented = true
        if store.selection == nil { store.selection = store.layout.ordered.first }
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: FleetSnapshotView(store: store).frame(width: windowSize.width, height: windowSize.height))
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: windowSize)
        hosting.appearance = appearance
        let window = NSWindow(
            contentRect: CGRect(origin: offScreen, size: windowSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
        }
        settle(hosting, seconds: settleSeconds)
        let suffix = isDark ? "dark" : "light"
        var status: Int32 = 0
        daemon.diffText = DiffFixtures.threeFiles
        // The palette over the fleet.
        store.isPalettePresented = true
        settle(hosting, seconds: contentSeconds)
        status |= write(hosting, to: "\(folder)/fleet-palette-\(suffix).png")
        store.isPalettePresented = false
        // The terminal tab with the synthetic pane.
        store.inspectorTab = .terminal
        settle(hosting, seconds: contentSeconds)
        status |= write(hosting, to: "\(folder)/inspector-terminal-\(suffix).png")
        // The diff tab with 3 files.
        store.inspectorTab = .diff
        guard let agent = store.selection.flatMap(store.agent) else {
            print("shots: no selected agent")
            return 1
        }
        if !waitUntil({ actions.diff(for: agent).phase == .loaded }) { print("shots: the diff did not load") }
        settle(hosting, seconds: contentSeconds)
        status |= write(hosting, to: "\(folder)/inspector-diff-\(suffix).png")
        withExtendedLifetime(actions) {}
        return status
    }

    /// A place far off each screen. Reason: the picture window must not show to the user.
    static let offScreen = CGPoint(x: -20_000, y: -20_000)
    /// The scale of each picture. Reason: the size of a Retina picture on each machine.
    static let scale: CGFloat = 2

    /// Runs the layout and the run loop for `seconds`, so SwiftUI resolves each view.
    static func settle(_ hosting: NSView, seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        hosting.layoutSubtreeIfNeeded()
    }

    /// Times the open of the diff tab: from the tab change to the first draw of the loaded diff.
    /// It prints the median of each diff size. Returns 0 when each load ended.
    static func timeDiff(client: DaemonClient, daemon: SyntheticDaemon) -> Int32 {
        var status: Int32 = 0
        for (name, text) in [("3 files", DiffFixtures.threeFiles), ("\(largeDiffLines) lines", DiffFixtures.large(lines: largeDiffLines))] {
            daemon.diffText = text
            var times: [Double] = []
            for _ in 0..<timingTrials {
                let (store, window, actions) = makeWindow(isDark: true, client: client)
                guard let agent = store.selection.flatMap(store.agent) else { return 1 }
                let start = ContinuousClock.now
                store.inspectorTab = .diff
                let loaded = waitUntil({ actions.diff(for: agent).phase == .loaded })
                window.displayIfNeeded()
                let elapsed = ContinuousClock.now - start
                if !loaded { status = 1 }
                times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1_000)
                window.close()
                withExtendedLifetime(actions) {}
            }
            let sorted = times.sorted()
            print(String(format: "diff open (%@): median %.0f ms, min %.0f ms, max %.0f ms, %d trials",
                name, sorted[sorted.count / 2], sorted[0], sorted[sorted.count - 1], sorted.count))
        }
        return status
    }

    /// The real fleet window of the 20 agent fixture at 1280 pt, with the first card selected, linked to `client`.
    static func makeWindow(isDark: Bool, client: DaemonClient) -> (FleetStore, NSWindow, FleetActions) {
        guard let store = try? FleetFixtures.store(for: .fleet1280) else {
            print("shots: the fixture is not valid")
            exit(1)
        }
        let actions = FleetActions(store: store) { _ in client }
        store.actions = actions
        store.isInspectorPresented = true
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: windowSize),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: FleetWindowView(store: store))
        window.orderFrontRegardless()
        pump(settleSeconds)
        // The launch rule I1 can change the inspector. The picture wants it open.
        store.isInspectorPresented = true
        if store.selection == nil { store.selection = store.layout.ordered.first }
        pump(0.2)
        return (store, window, actions)
    }

    /// Runs the main run loop until `condition` is true or the wait limit ends. Returns `condition()`.
    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(waitLimit)
        while !condition(), Date() < end {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        return condition()
    }

    /// Runs the main run loop for `seconds`.
    static func pump(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// SwiftTerm leaves the default cell background clear and shows the color of its layer there.
    /// `cacheDisplay` does not draw a layer color, so this fills it under each terminal view (as TerminalSnapshotSupport does).
    /// The tool finds the view by its class name, because SwiftTerm is not a dependency of OrchProto.
    static func fillLayerBackgrounds(of root: NSView, in bitmap: NSBitmapImageRep) {
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
        func visit(_ view: NSView) {
            if String(describing: type(of: view)) == "TerminalView", let color = view.layer?.backgroundColor {
                let rect = root.convert(view.bounds, from: view)
                let y = root.isFlipped ? root.bounds.height - rect.maxY : rect.minY
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.compositingOperation = .destinationOver
                context.cgContext.setFillColor(color)
                context.cgContext.fill(CGRect(x: rect.minX, y: y, width: rect.width, height: rect.height))
                NSGraphicsContext.restoreGraphicsState()
            }
            view.subviews.forEach(visit)
        }
        visit(root)
    }

    /// Draws a view into a PNG file at a fixed scale. Returns 0 on success.
    static func write(_ view: NSView, to path: String) -> Int32 {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { return 1 }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        fillLayerBackgrounds(of: view, in: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            print("shot: \(path)")
            return 0
        } catch {
            print("shot: \(error)")
            return 1
        }
    }
}

/// A synthetic daemon: a terminal stream with a fixed pane, a timeline stream with one line, and `worktree.diff`.
final class SyntheticDaemon: StreamProvider {
    private let state = Mutex<String>("")

    /// The text of the next `worktree.diff` answer.
    var diffText: String {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    /// The fixed pane: a shell prompt and a short test run with colors. Synthetic text only.
    static let pane = [
        "\u{1B}[1;32m~/src/web-app\u{1B}[0m $ swift test --filter LoginTests\r\n",
        "Building for debugging...\r\n",
        "[12/12] Linking web-appPackageTests\r\n",
        "Test Suite 'LoginTests' started.\r\n",
        "\u{1B}[32m✔\u{1B}[0m Test loginWithValidToken() passed after 0.012 seconds.\r\n",
        "\u{1B}[32m✔\u{1B}[0m Test loginRefreshesExpiredToken() passed after 0.031 seconds.\r\n",
        "\u{1B}[31m✘\u{1B}[0m Test loginRejectsOldSession() failed: expected 401, got 200\r\n",
        "Test Suite 'LoginTests' failed: 3 tests, 1 failure.\r\n",
        "\u{1B}[1;32m~/src/web-app\u{1B}[0m $ ",
    ].joined()

    /// Answers a command. Only `worktree.diff` has content; each other command succeeds.
    func command(_ request: ServerHub.CommandRequest) -> CommandReply {
        guard request.action == CommandAction.worktreeDiff else { return .ok }
        let text = diffText
        return CommandReply(status: .ok, detail: [
            "diff": .string(text), "offset": .int(0), "more": .bool(false), "truncated": false, "etag": "shots",
        ])
    }

    func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        if request.kind == .timeline {
            await sink.write(Array(#"{"seq":1,"kind":"user","text":"Fix the login test"}"#.utf8) + [10])
            return .opened(cols: 0, rows: 0, snapshot: .none)
        }
        await sink.write(Array(Self.pane.utf8))
        return .opened(cols: request.cols, rows: request.rows, snapshot: .none)
    }

    func input(stream: String, bytes: [UInt8]) async {}
    func resize(stream: String, cols: Int, rows: Int) async {}
    func snapshot(stream: String) async {}
    func close(stream: String) async {}
}
