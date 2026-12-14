// The look of the status item, the key mapping, and the text rules of the attention surfaces.
import AppKit
import Foundation
import Testing

@testable import OrchUI

@Suite("Status item appearance")
struct StatusItemAppearanceTests {
    @Test("no item gives the plain symbol and no count")
    func none() {
        let look = StatusItemAppearance(AttentionTally())
        #expect(look.title == nil)
        #expect(!look.showsFailedDot)
        #expect(look.symbolName == "square.stack")
        #expect(look.accessibilityLabel == "Agent fleet, all clear")
    }

    @Test("Needs you gives a count and the filled hand")
    func count() {
        let look = StatusItemAppearance(AttentionTally(needsYou: 3))
        #expect(look.title == "3")
        #expect(look.symbolName == "hand.raised.fill")
        #expect(look.accessibilityLabel == "Agent fleet, 3 agents need you")
        #expect(StatusItemAppearance(AttentionTally(needsYou: 1)).accessibilityLabel == "Agent fleet, 1 agent needs you")
    }

    @Test("a failure gives the red dot, with or without a count")
    func failedDot() {
        let alone = StatusItemAppearance(AttentionTally(failed: 2))
        #expect(alone.showsFailedDot)
        #expect(alone.title == nil)
        #expect(alone.accessibilityLabel == "Agent fleet, 2 failed")
        let both = StatusItemAppearance(AttentionTally(needsYou: 2, failed: 1))
        #expect(both.showsFailedDot)
        #expect(both.title == "2")
        #expect(both.accessibilityLabel == "Agent fleet, 2 agents need you, 1 failed")
    }

    @Test("a suspect item alone changes nothing on the item, and the label says it")
    func suspectOnly() {
        let look = StatusItemAppearance(AttentionTally(suspect: 1))
        #expect(look.title == nil)
        #expect(!look.showsFailedDot)
        #expect(look.accessibilityLabel == "Agent fleet, 1 suspect")
    }

    @Test("a large count is cut so the item stays narrow")
    func largeCount() {
        #expect(StatusItemAppearance(AttentionTally(needsYou: 99)).title == "99")
        #expect(StatusItemAppearance(AttentionTally(needsYou: 100)).title == "99+")
    }

    @Test("each symbol exists on this system")
    func symbolsExist() {
        for name in ["square.stack", "hand.raised.fill", "xmark.octagon.fill", "questionmark.diamond.fill", "terminal", "checkmark.circle"] {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    @MainActor
    @Test("the image has a size and a description")
    func image() {
        let image = StatusItemImage.make(StatusItemAppearance(AttentionTally(needsYou: 1, failed: 1)))
        #expect(image.size == StatusItemImage.size)
        #expect(!image.isTemplate)
        #expect(image.accessibilityDescription?.contains("failed") == true)
    }

    @MainActor
    @Test("the image draws the provided app icon in full color with optional failure dot")
    func appIconImage() throws {
        // Synthesize a solid evergreen icon matching the Orchard app icon palette.
        let syntheticIcon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor(calibratedRed: 0.03, green: 0.20, blue: 0.18, alpha: 1.0).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
            return true
        }
        let idle = StatusItemImage.make(StatusItemAppearance(AttentionTally()), appIcon: syntheticIcon)
        let failed = StatusItemImage.make(StatusItemAppearance(AttentionTally(failed: 1)), appIcon: syntheticIcon)
        #expect(idle.size == StatusItemImage.size)
        #expect(!idle.isTemplate)
        #expect(!failed.isTemplate)

        func render(_ image: NSImage) throws -> NSBitmapImageRep {
            let w = Int(StatusItemImage.size.width * 2)
            let h = Int(StatusItemImage.size.height * 2)
            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        let idleRep = try render(idle)
        let center = try #require(idleRep.colorAt(x: idleRep.pixelsWide / 2, y: idleRep.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        #expect(center.alphaComponent > 0.9)
        #expect(center.greenComponent > center.redComponent)

        let failedRep = try render(failed)
        // Top-right corner carries the red failure dot.
        let dotPixel = try #require(failedRep.colorAt(x: failedRep.pixelsWide - 6, y: 6)?.usingColorSpace(.deviceRGB))
        #expect(dotPixel.alphaComponent > 0.9)
        #expect(dotPixel.redComponent > 0.7)
        #expect(dotPixel.redComponent > dotPixel.greenComponent + 0.3)
    }
}

@Suite("Popover keys")
struct PopoverKeyTests {
    @Test("the hardware key codes map to keys")
    func codes() {
        #expect(PopoverKey(keyCode: 126, characters: nil) == .up)
        #expect(PopoverKey(keyCode: 125, characters: nil) == .down)
        #expect(PopoverKey(keyCode: 36, characters: "\r") == .open)
        #expect(PopoverKey(keyCode: 76, characters: "\u{3}") == .open)
        #expect(PopoverKey(keyCode: 53, characters: "\u{1B}") == .close)
        #expect(PopoverKey(keyCode: 0, characters: "a") == .approve)
        #expect(PopoverKey(keyCode: 2, characters: "D") == .deny)
        #expect(PopoverKey(keyCode: 11, characters: "b") == nil)
        #expect(PopoverKey(keyCode: 49, characters: " ") == nil)
    }

    @MainActor
    @Test("a key event on the hosting view reaches the model, and a modified key does not")
    func hostingView() async throws {
        let source = FakeAttentionSource(items: [entry("1", age: 20), entry("2", age: 10)])
        let model = AttentionQueueModel(source: source)
        model.start()
        let view = PopoverHostingView(rootView: AttentionPopoverView(model: model, now: referenceDate))
        view.model = model

        func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        view.keyDown(with: try key(125, "\u{F701}"))
        #expect(model.selectedID == "2")
        view.keyDown(with: try key(126, "\u{F700}"))
        #expect(model.selectedID == "1")
        view.keyDown(with: try key(125, "\u{F701}", flags: .command))
        #expect(model.selectedID == "1", "Command with an arrow is not ours")
        view.keyDown(with: try key(0, "a"))
        await settle()
        #expect(source.commands.map(\.command) == [.approve])
    }
}

@Suite("Attention text")
struct AttentionTextTests {
    @Test("the age uses the units of the app")
    func ages() {
        let item = entry("1", age: 240)
        #expect(AttentionText.age(item, now: referenceDate) == "4m")
        #expect(AttentionText.spokenAge(item, now: referenceDate) == "4 minutes")
        #expect(AttentionText.age(entry("2", age: 45), now: referenceDate) == "45s")
        #expect(AttentionText.age(entry("3", age: 7_200), now: referenceDate) == "2h")
        #expect(AttentionText.age(entry("4", age: -30), now: referenceDate) == "0s", "a clock that is ahead gives 0s")
    }

    @Test("the request is one clean line")
    func detailIsOneLine() {
        let item = entry("1", detail: "Bash: git push\n--force\u{202E}  origin")
        #expect(AttentionText.detailLine(item) == "Bash: git push")
        let long = entry("2", detail: String(repeating: "x", count: 500))
        #expect(AttentionText.detailLine(long).count <= AttentionText.detailLimit + 3)
    }

    @Test("harness chips use short labels")
    func chips() {
        let names = ["Claude Code": "CC", "Codex": "CDX", "Gemini CLI": "GEM", "Grok": "GRK", "Hermes": "HER", "omp": "OMP", "pi": "PI", "agy": "AGY"]
        for (name, label) in names { #expect(AttentionText.harnessChip(name) == label, "\(name)") }
        #expect(AttentionText.harnessChip("") == nil)
        #expect(AttentionText.harnessChip("Mystery Tool") == nil)
    }

    @Test("each reason has a word and a symbol, and the notification texts name the agent")
    func reasons() {
        for reason in AttentionEntry.Reason.allCases {
            #expect(!AttentionText.reasonWord(reason).isEmpty)
            #expect(NSImage(systemSymbolName: AttentionText.symbol(reason), accessibilityDescription: nil) != nil)
            let item = entry("1", reason: reason)
            #expect(AttentionText.notificationTitle(item) == "auth-fixes")
            #expect(AttentionText.notificationSubtitle(item).hasSuffix("Claude Code"))
        }
        #expect(AttentionText.notificationSubtitle(entry("1", harness: "")) == "Needs your permission")
    }

    @Test("VoiceOver reads agent, harness, reason, request and age")
    func spoken() {
        #expect(
            AttentionText.spokenRow(entry("1"), now: referenceDate)
                == "auth-fixes, Claude Code, Permission, Bash: swift test, 4 minutes")
    }

    @Test("only a permission item is a decision, and only failures and suspects stay out of Needs you")
    func reasonFlags() {
        #expect(AttentionEntry.Reason.allCases.filter(\.isDecision) == [.permission])
        #expect(AttentionEntry.Reason.allCases.filter { !$0.needsYou } == [.failure, .suspect])
    }
}
