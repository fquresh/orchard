// The presentation rules: the shape and the word of each state, the contrast of the tokens,
// the empty states and the banners, and the socket path of the local daemon.
import AppKit
import Foundation
import OrchCore
import Testing

@testable import OrchUI

@Suite("State style")
struct StateStyleTests {
    @Test("each state has a symbol that exists and a word", arguments: AgentState.knownCases + [.unrecognized("paused")])
    func symbolExists(_ state: AgentState) {
        let style = StateStyle(state)
        #expect(!style.label.isEmpty)
        #expect(NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil) != nil, "\(style.symbol)")
    }

    @Test("color is never the only signal: 2 states with one color differ in shape and in word")
    func shapeAndWord() {
        // `unknown` and a state of a newer daemon are one state for the user.
        let states = AgentState.knownCases
        for left in states {
            for right in states where left != right {
                let a = StateStyle(left), b = StateStyle(right)
                #expect(a.symbol != b.symbol, "\(left.wireValue) / \(right.wireValue)")
                #expect(a.label != b.label, "\(left.wireValue) / \(right.wireValue)")
            }
        }
        #expect(StateStyle(.unrecognized("paused")) == StateStyle(.unknown))
    }

    @Test("only ranks 1 to 3 are salient, and the app never says Done or Blocked")
    func salient() {
        let salient = AgentState.knownCases.filter { StateStyle($0).isSalient }
        #expect(salient == [.needsInput, .failed, .suspect])
        let words = AgentState.knownCases.map { StateStyle($0).label }
            + AgentSubstate.knownCases.compactMap { StateStyle.substateLabel($0, confidence: .high, activity: nil) }
        #expect(!words.contains("Done"))
        #expect(!words.contains { $0.localizedCaseInsensitiveContains("blocked") })
    }

    @Test("the substate label of a suspect has a question mark below high confidence")
    func suspectLabels() {
        #expect(StateStyle.substateLabel(.loop, confidence: .high, activity: nil) == "Loop")
        #expect(StateStyle.substateLabel(.loop, confidence: .medium, activity: nil) == "Loop?")
        #expect(StateStyle.substateLabel(.stall, confidence: .low, activity: nil) == "Stalled?")
        #expect(StateStyle.substateLabel(.falseDone, confidence: .high, activity: nil) == "Done?")
        #expect(StateStyle.substateLabel(nil, confidence: .high, activity: nil) == nil)
        #expect(StateStyle.substateLabel(.recent, confidence: .high, activity: nil) == nil)
        #expect(StateStyle.substateLabel(.unrecognized("napping"), confidence: .high, activity: nil) == "Unknown")
    }

    @Test("the substate `tool` names the tool from the activity line")
    func toolLabel() {
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: "Bash: swift test") == "Bash")
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: "mcp_fetch(url)") == "mcp_fetch")
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: nil) == "Tool")
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: "  Bash") == "Tool")
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: "9lives") == "Tool")
        let long = String(repeating: "A", count: StateStyle.maxToolNameLength + 1)
        #expect(StateStyle.substateLabel(.tool, confidence: .high, activity: long) == "Tool")
    }

    @Test("the spoken state names a suspect as possible and an unknown state as unknown")
    func spoken() {
        #expect(
            StateStyle.spoken(state: .needsInput, substate: .permission, confidence: .high, activity: nil, ageMs: 240_000)
                == "Needs you, permission, 4 minutes")
        #expect(
            StateStyle.spoken(state: .suspect, substate: .loop, confidence: .medium, activity: nil, ageMs: nil)
                == "Possible loop")
        #expect(
            StateStyle.spoken(state: .ready, substate: .turnEnded, confidence: .high, activity: nil, ageMs: nil)
                == "Ready, not seen")
        #expect(
            StateStyle.spoken(state: .unrecognized("paused"), substate: nil, confidence: .high, activity: nil, ageMs: nil)
                == "State unknown")
        #expect(ConfidenceStyle.label(.unrecognized("certain")) == "Unknown")
        #expect(Confidence.knownCases.map(ConfidenceStyle.label) == ["High", "Medium", "Low"])
    }
}

@Suite("Tokens")
struct TokenTests {
    private static let darkSurfaces = Tokens.Palette.surfaces.map(\.dark)
    private static let lightSurfaces = Tokens.Palette.surfaces.map(\.light)

    @Test("the contrast formula gives the WCAG values")
    func formula() {
        #expect(abs(ColorToken.contrast(0x000000, 0xFFFFFF) - 21) < 0.001)
        #expect(ColorToken.contrast(0x777777, 0x777777) == 1)
        #expect(ColorToken.contrast(0x1D1D1F, 0xFFFFFF) == ColorToken.contrast(0xFFFFFF, 0x1D1D1F))
        #expect(ColorToken.blend(0xFFFFFF, over: 0x000000, opacity: 0) == 0x000000)
        #expect(ColorToken.blend(0xFFFFFF, over: 0x000000, opacity: 1) == 0xFFFFFF)
        #expect(ColorToken.blend(0xFF0000, over: 0x0000FF, opacity: 0.5) == 0x800080)
    }

    @Test("the text of data passes 4.5:1 on each surface, in dark and in light", arguments: [
        Tokens.Palette.textPrimary, Tokens.Palette.textSecondary,
    ])
    func textContrast(_ token: ColorToken) {
        for surface in Self.darkSurfaces { #expect(ColorToken.contrast(token.dark, surface) >= 4.5, "\(token.name) dark") }
        for surface in Self.lightSurfaces { #expect(ColorToken.contrast(token.light, surface) >= 4.5, "\(token.name) light") }
        // "Increase Contrast" never lowers the contrast.
        #expect(ColorToken.contrast(token.darkHighContrast, Tokens.Palette.bgWindow.dark) >= ColorToken.contrast(token.dark, Tokens.Palette.bgWindow.dark))
    }

    @Test("each status glyph passes 3:1 on each surface (WCAG 1.4.11)", arguments: Tokens.Palette.statuses)
    func glyphContrast(_ token: ColorToken) {
        for surface in Self.darkSurfaces { #expect(ColorToken.contrast(token.dark, surface) >= 3, "\(token.name) dark") }
        for surface in Self.lightSurfaces { #expect(ColorToken.contrast(token.light, surface) >= 3, "\(token.name) light") }
    }

    @Test("on the tint of a salient card, the glyph passes 3:1 and the secondary text passes 4.5:1", arguments: [
        Tokens.Palette.statusNeeds, Tokens.Palette.statusFailed, Tokens.Palette.statusSuspect,
    ])
    func tintContrast(_ token: ColorToken) {
        let raised = Tokens.Palette.bgRaised
        let secondary = Tokens.Palette.textSecondary
        // (appearance, tint opacity, glyph color, card color, text color). "Increase Contrast" doubles the tint
        // and uses the high contrast value of each token.
        let modes: [(String, Double, UInt32, UInt32, UInt32)] = [
            ("dark", Tokens.Tint.dark, token.dark, raised.dark, secondary.dark),
            ("light", Tokens.Tint.light, token.light, raised.light, secondary.light),
            ("dark, high contrast", Tokens.Tint.dark * Tokens.Tint.highContrastFactor, token.darkHighContrast,
             raised.darkHighContrast, secondary.darkHighContrast),
            ("light, high contrast", Tokens.Tint.light * Tokens.Tint.highContrastFactor, token.lightHighContrast,
             raised.lightHighContrast, secondary.lightHighContrast),
        ]
        for (name, opacity, glyph, card, text) in modes {
            let tint = ColorToken.blend(glyph, over: card, opacity: opacity)
            #expect(ColorToken.contrast(glyph, tint) >= 3, "\(token.name) glyph, \(name)")
            #expect(ColorToken.contrast(text, tint) >= 4.5, "\(token.name) text, \(name)")
        }
    }

    @Test("each fill of a plan bar or a context meter passes 3:1 on its track (WCAG 1.4.11)", arguments: [
        Tokens.Palette.textSecondary, Tokens.Palette.fillWarning,
    ])
    func trackContrast(_ fill: ColorToken) {
        // PlanTrack: the track is `border.strong`, and `text.tertiary` with "Increase Contrast".
        let track = Tokens.Palette.borderStrong, strong = Tokens.Palette.textTertiary
        #expect(ColorToken.contrast(fill.dark, track.dark) >= 3, "\(fill.name) dark")
        #expect(ColorToken.contrast(fill.light, track.light) >= 3, "\(fill.name) light")
        #expect(ColorToken.contrast(fill.darkHighContrast, strong.darkHighContrast) >= 3, "\(fill.name) dark, high contrast")
        #expect(ColorToken.contrast(fill.lightHighContrast, strong.lightHighContrast) >= 3, "\(fill.name) light, high contrast")
    }

    @Test("the token names are unique, and the spacing grows")
    func names() {
        let names = Tokens.Palette.all.map(\.name)
        #expect(Set(names).count == names.count)
        let spaces = [Tokens.Space.s1, Tokens.Space.s2, Tokens.Space.s3, Tokens.Space.s4, Tokens.Space.s5, Tokens.Space.s6, Tokens.Space.s7]
        #expect(spaces == spaces.sorted())
        #expect(Set(spaces).count == spaces.count)
        let types = [Tokens.TypeSize.micro, Tokens.TypeSize.sub, Tokens.TypeSize.callout, Tokens.TypeSize.body, Tokens.TypeSize.title]
        #expect(types == types.sorted())
        // The card holds 5 lines of the type scale.
        #expect(Tokens.Size.card.height >= 5 * Tokens.TypeSize.body + 2 * Tokens.Space.s4)
        #expect(Tokens.Size.clickTarget >= 24)
    }
}

@MainActor
@Suite("Notices")
struct NoticeTests {
    @Test("no daemon: the empty state names the socket and the command, and no banner says it again")
    func noDaemon() throws {
        let store = try FleetFixtures.store(for: .noDaemon)
        let empty = try #require(FleetNotices.emptyState(for: store))
        // the command with a copy button, and "Retry Now".
        #expect(empty.title == "No daemon on this Mac")
        #expect(empty.symbol == "bolt.horizontal.circle")
        #expect(empty.message.contains(DaemonEndpoint.defaultSocketDisplayPath))
        #expect(empty.step == .commandAndRetry(lead: "Start the daemon in a terminal:", command: "orchard --foreground"))
        #expect(FleetNotices.banners(for: store).isEmpty)
    }

    @Test("a store with no link says that no daemon answers")
    func noLink() {
        let store = FleetStore(clock: FleetClock(nowMs: FleetFixtures.nowMs))
        #expect(FleetNotices.emptyState(for: store)?.title == "No daemon on this Mac")
    }

    @Test("a live daemon with no agent says how to start one")
    func emptyFleet() throws {
        let store = try FleetFixtures.store(for: .emptyFleet)
        let empty = try #require(FleetNotices.emptyState(for: store))
        #expect(empty.title == "No agents yet")
        #expect(empty.message == FleetNotices.startMessage)
        #expect(empty.step == nil)
        #expect(FleetNotices.banners(for: store).isEmpty)
    }

    @Test("a stale link gives one banner with the time of the data and a retry")
    func staleLink() throws {
        let store = try FleetFixtures.store(for: .staleLink)
        #expect(FleetNotices.emptyState(for: store) == nil)
        let banners = FleetNotices.banners(for: store)
        #expect(banners.count == 1)
        let banner = try #require(banners.first)
        #expect(banner.isLinkFault)
        #expect(banner.step == .retry)
        #expect(banner.text.contains("does not answer."))
        #expect(banner.text.contains("The data is from "))
    }

    @Test("limited detection gives a banner with the hook command, and the data is not old")
    func limitedDetection() throws {
        let store = try FleetFixtures.store(for: .limitedDetection)
        let banners = FleetNotices.banners(for: store)
        #expect(banners.count == 1)
        let banner = try #require(banners.first)
        #expect(!banner.isLinkFault)
        #expect(banner.text.contains("hooks are not installed"))
        #expect(banner.step == .command(lead: "To see the hook block, run", command: "orchctl hooks print"))
        #expect(store.agents.allSatisfy { !$0.isStale })
    }

    @Test("a healthy fleet has no banner and no empty state", arguments: [FleetScene.threeAgents, .twentyAgents, .attention])
    func healthy(_ scene: FleetScene) throws {
        let store = try FleetFixtures.store(for: scene)
        #expect(FleetNotices.banners(for: store).isEmpty)
        #expect(FleetNotices.emptyState(for: store) == nil)
    }

    @Test("a filter that hides each agent names the text and offers to clear the filter")
    func filterHidesAll() throws {
        let store = try FleetFixtures.store(for: .threeAgents)
        store.filterText = "no agent has this text"
        let empty = try #require(FleetNotices.emptyState(for: store))
        #expect(empty.title == "No agent matches “no agent has this text”")
        #expect(empty.message == "3 agents are hidden.")
        #expect(empty.step == .clearFilter)
        // In a narrow scope the user can also search each agent.
        store.scope = .repo("web-app")
        #expect(store.filter.text == "no agent has this text")
        #expect(FleetNotices.emptyState(for: store)?.step == .clearOrSearchAll)
        store.clearNarrowing()
        #expect(FleetNotices.emptyState(for: store) == nil)
    }

    @Test("the scope Needs Attention with nothing in it says so, and offers each agent")
    func nothingNeedsYou() throws {
        var fleet = Fleet()
        try fleet.laptop.publish([.put(id: "a1", Fleet.agent("one", .working))])
        try fleet.laptopConnect()
        let store = fleet.store
        store.scope = .needsAttention
        let empty = try #require(FleetNotices.emptyState(for: store))
        #expect(empty.title == "Nothing needs you")
        #expect(empty.step == .showAll)
        store.scope = .device(DaemonID("phone"))
        #expect(FleetNotices.emptyState(for: store)?.title == "No agents in this group")
        store.scope = .all
        #expect(FleetNotices.emptyState(for: store) == nil)
    }
}

@Suite("Daemon endpoint")
struct DaemonEndpointTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var value: String?
        var home = "/Users/tester"
        var expected: String
        var testDescription: String { "\(value ?? "unset") in \(home)" }
    }

    static let cases: [Case] = [
        Case(value: nil, expected: "/Users/tester/.orchard/orchard.sock"),
        Case(value: "", expected: "/Users/tester/.orchard/orchard.sock"),
        Case(value: nil, home: "/Users/tester/", expected: "/Users/tester/.orchard/orchard.sock"),
        Case(value: "/tmp/orch-test/fixture.sock", expected: "/tmp/orch-test/fixture.sock"),
        Case(value: "~/sockets/a.sock", expected: "/Users/tester/sockets/a.sock"),
        Case(value: "~", expected: "/Users/tester"),
        Case(value: "relative.sock", expected: "relative.sock"),
    ]

    @Test("ORCHARD_SOCKET replaces the default socket path", arguments: cases)
    func path(_ test: Case) {
        var environment = ["HOME": "/ignored"]
        if let value = test.value { environment[DaemonEndpoint.socketEnvironmentKey] = value }
        #expect(DaemonEndpoint.localSocketPath(environment: environment, home: test.home) == test.expected)
    }

    @Test("the names of the endpoint")
    func names() {
        #expect(DaemonEndpoint.socketEnvironmentKey == "ORCHARD_SOCKET")
        #expect(DaemonEndpoint.defaultSocketDisplayPath == "~/.orchard/orchard.sock")
    }
}
