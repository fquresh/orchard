// Pictures of the palette and of the diff view, in dark and light. A run with no folder only checks that
// each picture has content. With `ORCH_PALETTE_SNAPSHOTS=<folder>` it writes the PNG files.
import AppKit
import SwiftUI
import Testing

@testable import OrchUI

@MainActor
final class NullHandler: PaletteHandler {
    func perform(_ command: PaletteCommand) {}
}

@MainActor @Suite("Snapshots of the palette and the diff view", .serialized)
struct PaletteSnapshotTests {
    static let paletteSize = CGSize(width: 900, height: 620)
    static let diffSize = CGSize(width: 1_000, height: 520)
    static let inspectorSize = CGSize(width: 380, height: 520)
    let handler = NullHandler()

    private func palette(query: String = "", context: String? = nil, stage: (PaletteModel) -> Void = { _ in }) -> some View {
        let model = PaletteModel(agents: PaletteFixtures.small, contextAgentID: context, handler: handler)
        model.query = query
        stage(model)
        return ZStack(alignment: .top) {
            BackdropView()
            Color.black.opacity(0.25)
            PaletteView(model: model, forceOpaque: true, onClose: {}).padding(.top, PaletteMetrics.topInset)
        }
    }

    private func check(_ colors: Int, _ name: String) {
        #expect(colors >= 20, "\(name) is blank: \(colors) colors")
    }

    @Test("the palette pictures have content", arguments: [true, false])
    func palettePictures(isDark: Bool) throws {
        let folder = snapshotFolder()
        let size = Self.paletteSize
        check(try PaletteSnapshotSupport.render(palette(), size: size, isDark: isDark, name: "palette-empty", folder: folder), "empty")
        check(
            try PaletteSnapshotSupport.render(palette(query: "bill"), size: size, isDark: isDark, name: "palette-query", folder: folder),
            "query")
        check(
            try PaletteSnapshotSupport.render(
                palette(query: "ap", context: "a1"), size: size, isDark: isDark, name: "palette-actions", folder: folder),
            "actions")
        check(
            try PaletteSnapshotSupport.render(
                palette(stage: { model in
                    model.query = "filter by state"
                    model.activate()
                }), size: size, isDark: isDark, name: "palette-options", folder: folder), "options")
        check(
            try PaletteSnapshotSupport.render(
                palette(query: "zzzqx"), size: size, isDark: isDark, name: "palette-no-results", folder: folder), "no results")
    }

    @Test("the diff pictures have content", arguments: [true, false])
    func diffPictures(isDark: Bool) throws {
        let folder = snapshotFolder()
        let diff = DiffView(model: DiffModel(text: DiffFixtures.threeFiles))
        check(try PaletteSnapshotSupport.render(diff, size: Self.diffSize, isDark: isDark, name: "diff-3-files", folder: folder), "diff")
        let narrow = DiffView(model: DiffModel(text: DiffFixtures.threeFiles))
        check(
            try PaletteSnapshotSupport.render(narrow, size: Self.inspectorSize, isDark: isDark, name: "diff-inspector", folder: folder),
            "narrow diff")
        let collapsed = DiffModel(text: DiffFixtures.threeFiles, isTruncated: true)
        collapsed.toggle(file: 1)
        check(
            try PaletteSnapshotSupport.render(
                DiffView(model: collapsed), size: Self.diffSize, isDark: isDark, name: "diff-collapsed-truncated", folder: folder),
            "collapsed")
    }
}
