// Draws a view into a bitmap, in the dark or the light appearance, without a screen and without a permission.
// The method is the one of OrchSnapshot: an off-screen borderless window and `cacheDisplay`.
import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
enum TerminalSnapshotSupport {
    /// The position of the window that is never on screen. Reason: far outside each screen.
    static let offScreen = CGPoint(x: -30_000, y: -30_000)
    /// The scale of each picture in pixels for each point.
    static let scale: CGFloat = 2
    /// A picture with fewer distinct colors is blank.
    static let minDistinctColors = 20

    /// A window with a hosted view. Close it after the capture.
    @MainActor struct Stage {
        let window: NSWindow
        let hosting: NSView
        let size: CGSize

        func settle(turns: Int = 4, seconds: Double = 0.15) {
            for _ in 0..<turns {
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            }
            hosting.layoutSubtreeIfNeeded()
        }

        func capture() -> NSBitmapImageRep? {
            guard
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * TerminalSnapshotSupport.scale),
                    pixelsHigh: Int(size.height * TerminalSnapshotSupport.scale), bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            bitmap.size = size
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            repaintTerminals(in: bitmap)
            return bitmap
        }

        /// SwiftTerm leaves the default cell background transparent and lets the layer color show through.
        /// `cacheDisplay` does not draw that layer color, so the bitmap has no color there. This fills the
        /// background color of each terminal view under what the bitmap already holds.
        private func repaintTerminals(in bitmap: NSBitmapImageRep) {
            guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
            for host in terminalHosts(in: hosting) {
                let rect = hosting.convert(host.bounds, from: host)
                let y = hosting.isFlipped ? size.height - rect.maxY : rect.minY
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.compositingOperation = .destinationOver
                host.terminalView.nativeBackgroundColor.setFill()
                CGRect(x: rect.minX, y: y, width: rect.width, height: rect.height).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        private func terminalHosts(in view: NSView) -> [TerminalHostView] {
            if let host = view as? TerminalHostView { return [host] }
            return view.subviews.flatMap { terminalHosts(in: $0) }
        }

        func close() {
            window.contentView = nil
            window.close()
        }
    }

    static func stage(_ view: some View, size: CGSize, dark: Bool) -> Stage {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height)
                .background(Tokens.Palette.bgWindow.color))
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.appearance = appearance
        let window = NSWindow(
            contentRect: CGRect(origin: offScreen, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        window.setContentSize(size)
        return Stage(window: window, hosting: hosting, size: size)
    }

    /// The count of distinct colors on a grid of sample points. A blank picture has 1.
    static func distinctColors(_ bitmap: NSBitmapImageRep) -> Int {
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

    /// The folder for the pictures: `ORCH_SNAPSHOT_DIR` when set, else a temporary folder.
    static var folder: URL {
        if let path = ProcessInfo.processInfo.environment["ORCH_SNAPSHOT_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("orch-term-snapshots", isDirectory: true)
    }

    /// Writes the bitmap as a PNG. Checks that the picture is not blank.
    @discardableResult
    static func write(_ bitmap: NSBitmapImageRep?, name: String) -> Bool {
        guard let bitmap else {
            Issue.record("\(name): no bitmap")
            return false
        }
        let colors = distinctColors(bitmap)
        #expect(colors >= minDistinctColors, "\(name): blank picture, \(colors) distinct colors")
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            Issue.record("\(name): no PNG data")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent("\(name).png"))
        } catch {
            Issue.record("\(name): cannot write: \(error)")
            return false
        }
        return true
    }
}
