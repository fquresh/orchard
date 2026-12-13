// Draws a SwiftUI view into a bitmap with no screen permission.
// The window is borderless, far outside each screen and never ordered in front.
import AppKit
import SwiftUI

@testable import OrchUI

/// The folder for the pictures, from the environment, or `nil` for a plain test run.
func snapshotFolder() -> URL? {
    guard let path = ProcessInfo.processInfo.environment["ORCH_PALETTE_SNAPSHOTS"], !path.isEmpty else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
}

@MainActor
enum PaletteSnapshotSupport {
    static let scale: CGFloat = 2
    static let offScreen = CGPoint(x: -30_000, y: -30_000)
    /// The windows that tests ended. They stay alive until the process ends.
    static var retired: [NSWindow] = []

    /// A hosting view in an off-screen window. Keep the result alive while you use the view.
    @MainActor final class Stage {
        let window: NSWindow
        let hosting: NSHostingView<AnyView>
        init(window: NSWindow, hosting: NSHostingView<AnyView>) {
            self.window = window
            self.hosting = hosting
        }
        /// Ends the use of the window. It orders the window out and does not close it: after a mouse event,
        /// closing the last window of the test process ends the process with exit code 0 (seen on macOS 26.5.1).
        func close() {
            window.contentView = nil
            window.orderOut(nil)
            PaletteSnapshotSupport.retired.append(window)
        }
    }

    static func makeStage(_ view: some View, size: CGSize, isDark: Bool) -> Stage {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.accessory)
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.appearance = appearance
        let window = NSWindow(
            contentRect: CGRect(origin: offScreen, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        window.setContentSize(size)
        settle(hosting)
        return Stage(window: window, hosting: hosting)
    }

    /// Runs the layout and the run loop a few turns, so SwiftUI resolves each view.
    static func settle(_ hosting: NSView, turns: Int = 4) {
        for _ in 0..<turns {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        hosting.layoutSubtreeIfNeeded()
    }

    static func bitmap(of stage: Stage, size: CGSize) -> NSBitmapImageRep? {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        bitmap.size = size
        stage.hosting.cacheDisplay(in: stage.hosting.bounds, to: bitmap)
        return bitmap
    }

    /// The count of distinct colors on a sample grid. A blank picture has 1 or 2.
    static func distinctColors(_ bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<UInt32>()
        let step = max(1, min(bitmap.pixelsWide, bitmap.pixelsHigh) / 200)
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: step) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: step) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let red = UInt32(color.redComponent * 255), green = UInt32(color.greenComponent * 255)
                let blue = UInt32(color.blueComponent * 255)
                colors.insert(red << 16 | green << 8 | blue)
            }
        }
        return colors.count
    }

    /// Renders a view. Writes a PNG when `folder` is set. Returns the count of distinct colors.
    @discardableResult
    static func render(_ view: some View, size: CGSize, isDark: Bool, name: String, folder: URL?) throws -> Int {
        let stage = makeStage(view, size: size, isDark: isDark)
        defer { stage.close() }
        guard let bitmap = bitmap(of: stage, size: size) else { throw SnapshotError.noBitmap(name) }
        if let folder {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw SnapshotError.noPNG(name) }
            try data.write(to: folder.appendingPathComponent("\(name)-\(isDark ? "dark" : "light").png"), options: .atomic)
        }
        return distinctColors(bitmap)
    }
}

enum SnapshotError: Error {
    case noBitmap(String)
    case noPNG(String)
}

/// A stand-in for the fleet window behind the palette: a window color with a grid of plain cards,
/// so the glass of the palette has something to show through. It uses tokens only.
struct BackdropView: View {
    var body: some View {
        ZStack {
            Tokens.Palette.bgWindow.color
            VStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { _ in
                    HStack(spacing: 12) {
                        ForEach(0..<2, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                                .fill(Tokens.Palette.bgRaised.color)
                                .overlay {
                                    RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                                        .strokeBorder(Tokens.Palette.borderSubtle.color)
                                }
                                .frame(height: 112)
                        }
                    }
                }
            }
            .padding(16)
        }
    }
}
