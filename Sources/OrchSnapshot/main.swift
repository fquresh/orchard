// Renders the OrchUI views with synthetic fixture data to PNG files.
// It needs no Screen Recording permission: the process draws its own views into a bitmap.
//
// Usage:
//   OrchSnapshot [<output folder>]         writes the 6 pictures of milestones 1 and 2, in dark.
//   OrchSnapshot --all [<output folder>]   writes each scene, in dark and in light.
//   OrchSnapshot --window [<output folder>]   writes the window at 900, 1280 and 1600 pt, with the inspector open and
//                                          closed, in dark and in light (12 pictures).
//   OrchSnapshot serve <socket>            serves the 20 synthetic agents on a unix socket, until SIGINT or SIGTERM.
// Default folder: build/snapshots
//
// Exit status: 0 when each picture has content. 1 when a picture is blank or a file cannot be written. 2 for a usage error.
import AppKit
import OrchUI
import SwiftUI

/// One picture: a scene in one appearance.
struct Shot {
    let scene: FleetScene
    let isDark: Bool
    /// The window width of a picture of `--window`, or `nil` for the size of the scene.
    var width: CGFloat? = nil
    /// The inspector of a picture of `--window`, or `nil` for the inspector of the scene.
    var inspectorOpen: Bool? = nil

    var fileName: String {
        let appearance = isDark ? "dark" : "light"
        guard let width, let inspectorOpen else { return "\(scene.fileName)-\(appearance).png" }
        return "window-\(Int(width))-inspector-\(inspectorOpen ? "open" : "closed")-\(appearance).png"
    }

    /// The size of the picture in points. The scenes with 20 agents need more room than the default window.
    var size: CGSize {
        if let width { return CGSize(width: width, height: Tokens.Size.windowDefault.height) }
        switch scene {
        case .twentyAgents, .table: return Snapshot.largeSize
        case .fleet900: return CGSize(width: 900, height: Tokens.Size.windowDefault.height)
        case .harnessCards: return CardGalleryView.size(count: 4)
        default: return Tokens.Size.windowDefault
        }
    }
}

enum Snapshot {
    /// The pictures of the default run, dark only: 4 local scenes
    /// and the 2 scenes of the tailnet.
    static let sliceScenes: [FleetScene] = [.emptyFleet, .twentyAgents, .staleLink, .inspector, .twoDevices, .staleDevice]
    /// The size of the pictures with 20 agents. Reason: 4 card columns, and each section in view with no scroll.
    static let largeSize = CGSize(width: 1_440, height: 900)
    /// A picture with fewer distinct colors is blank.
    static let minDistinctColors = 20
    /// The count of run loop turns before the capture, and the length of one turn in seconds.
    /// SwiftUI resolves `List` and `Table` over a few run loop turns.
    static let settleTurns = 4
    static let settleSeconds = 0.15
    /// The position of the window that is never on screen. Reason: far outside each screen.
    static let offScreen = CGPoint(x: -30_000, y: -30_000)
    /// The scale of each picture in pixels for each point. Reason: text at 2x is sharp enough to check a cut letter.
    static let scale: CGFloat = 2
}

/// Draws one view into a bitmap. The window is borderless, far outside each screen, and never ordered in.
@MainActor
func render(_ view: some View, size: CGSize, isDark: Bool) -> NSBitmapImageRep? {
    let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
    // A fixed frame, and no automatic sizing: the hosting view must not resize the window.
    hosting.sizingOptions = []
    hosting.frame = CGRect(origin: .zero, size: size)
    hosting.appearance = appearance
    let window = NSWindow(
        contentRect: CGRect(origin: Snapshot.offScreen, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = appearance
    window.contentView = hosting
    window.setContentSize(size)
    for _ in 0..<Snapshot.settleTurns {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(Snapshot.settleSeconds))
    }
    hosting.layoutSubtreeIfNeeded()
    defer {
        window.contentView = nil
        window.close()
    }
    // A bitmap with a fixed scale, so the pixel size does not depend on the display of the machine.
    guard
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * Snapshot.scale), pixelsHigh: Int(size.height * Snapshot.scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)
    else { return nil }
    bitmap.size = size
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    return bitmap
}

/// The count of distinct colors on a grid of sample points. A blank picture has 1.
func distinctColors(_ bitmap: NSBitmapImageRep) -> Int {
    var colors = Set<UInt32>()
    let step = max(1, min(bitmap.pixelsWide, bitmap.pixelsHigh) / 200)
    for y in stride(from: 0, to: bitmap.pixelsHigh, by: step) {
        for x in stride(from: 0, to: bitmap.pixelsWide, by: step) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            let red = UInt32(color.redComponent * 255), green = UInt32(color.greenComponent * 255)
            let blue = UInt32(color.blueComponent * 255), alpha = UInt32(color.alphaComponent * 255)
            colors.insert(red << 24 | green << 16 | blue << 8 | alpha)
        }
    }
    return colors.count
}

/// Writes each picture into the folder. `keepTimeline` keeps the fixture timeline of the inspector.
/// Returns the exit status.
@MainActor
func renderAll(_ shots: [Shot], keepTimeline: Bool, into folder: URL) -> Int32 {
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write(Data("OrchSnapshot: cannot create \(folder.path): \(error.localizedDescription)\n".utf8))
        return 1
    }
    var failures = 0
    var written = 0
    for shot in shots {
        let scene = shot.scene
        let isDark = shot.isDark
        let store: FleetStore
        do {
            store = try FleetFixtures.store(for: scene)
            // The slice app has no live timeline. Its pictures show the tab as the app shows it.
            if !keepTimeline { store.timelineSource = nil }
            if let inspectorOpen = shot.inspectorOpen { store.isInspectorPresented = inspectorOpen }
        } catch {
            print("FAIL  \(shot.fileName): the fixture is not valid: \(error)")
            failures += 1
            continue
        }
        let view = scene == .harnessCards ? AnyView(CardGalleryView(store: store)) : AnyView(FleetSnapshotView(store: store))
        guard let bitmap = render(view, size: shot.size, isDark: isDark) else {
            print("FAIL  \(shot.fileName): no bitmap")
            failures += 1
            continue
        }
        let colors = distinctColors(bitmap)
        guard colors >= Snapshot.minDistinctColors else {
            print("FAIL  \(shot.fileName): blank picture, \(colors) distinct colors")
            failures += 1
            continue
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            print("FAIL  \(shot.fileName): no PNG data")
            failures += 1
            continue
        }
        do {
            try data.write(to: folder.appendingPathComponent(shot.fileName), options: .atomic)
            written += 1
            print("ok    \(shot.fileName)  \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)  \(colors) distinct colors")
        } catch {
            print("FAIL  \(shot.fileName): \(error.localizedDescription)")
            failures += 1
        }
    }
    print("OrchSnapshot: \(written) pictures in \(folder.path), \(failures) failures")
    return failures == 0 && written > 0 ? 0 : 1
}

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "serve" {
    guard arguments.count == 2 else {
        print("Usage: OrchSnapshot serve <socket>")
        exit(2)
    }
    FixtureServer.run(socket: arguments[1])
}
let renderEach = arguments.first == "--all"
if renderEach { arguments.removeFirst() }
let renderWindow = arguments.first == "--window"
if renderWindow { arguments.removeFirst() }
if arguments.first == "--help" || arguments.first == "-h" || arguments.count > 1 || arguments.first?.hasPrefix("-") == true {
    print("Usage: OrchSnapshot [--all | --window] [<output folder>] | OrchSnapshot serve <socket>")
    exit(arguments.first == "--help" || arguments.first == "-h" ? 0 : 2)
}
/// The pictures of `--window`: the window widths, with the inspector open and closed.
let windowShots = [CGFloat(900), 1280, 1600].flatMap { width in
    [true, false].flatMap { open in
        [true, false].map { Shot(scene: .fleet1280, isDark: $0, width: width, inspectorOpen: open) }
    }
}
let shots =
    renderWindow
    ? windowShots
    : renderEach
        ? FleetScene.allCases.flatMap { scene in [true, false].map { Shot(scene: scene, isDark: $0) } }
        : Snapshot.sliceScenes.map { Shot(scene: $0, isDark: true) }
// No Dock icon and no menu bar: the tool shows no window.
NSApplication.shared.setActivationPolicy(.accessory)
if ProcessInfo.processInfo.environment["ORCHARD_PREVIEW"] == "1" {
    OrchardTheme.orchard.activate()
    let folder = URL(fileURLWithPath: arguments.first ?? "build/snapshots")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let store = try FleetFixtures.store(for: .twoDevices)
    guard let bitmap = render(MachinesView(store: store), size: CGSize(width: 384, height: 418), isDark: true),
          let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
    try png.write(to: folder.appendingPathComponent("machines.png"))
}
exit(renderAll(shots, keepTimeline: renderEach || renderWindow, into: URL(fileURLWithPath: arguments.first ?? "build/snapshots")))
