import Foundation
import OrchCore
import Testing
@testable import OrchUI

@MainActor
struct OnboardingAndThemeTests {
    @Test func evergreenHighContrast() throws {
        let colors = OrchardTheme.highContrastColors
        #expect(Set(colors.keys) == Set(Tokens.Palette.all.map(\.name)))
        for surface in Tokens.Palette.surfaces {
            let background = try #require(colors[surface.name])
            for key in ["text.primary", "text.secondary"] {
                let foreground = try #require(colors[key])
                #expect(ColorToken.contrast(foreground, background) >= 7.0)
            }
        }
    }

    @Test func safeHostTokens() {
        #expect(TailscaleCLI.safeHostToken("my-laptop") == "my-laptop")
        #expect(TailscaleCLI.safeHostToken("mac-studio.local.") == "mac-studio.local")
        #expect(TailscaleCLI.safeHostToken("  Mac_2\n") == "Mac_2")
        let longest = String(repeating: "a", count: 63)
        #expect(TailscaleCLI.safeHostToken(longest) == longest)
        for input in ["", " ", ".", "a; rm -rf /", "$(whoami)", "-flag", "a b", "mác", "a\nb", longest + "a"] {
            #expect(TailscaleCLI.safeHostToken(input) == nil)
        }
    }

    @Test func copyableCommands() {
        let commands = TailscaleSetup.commands(forSelfName: " mac-studio.local. ")
        #expect(commands.host == "mac-studio.local")
        #expect(commands.commandBlock == "~/.orchard/bin/orchctl allow mac-studio.local\n~/.orchard/bin/orchctl tailnet on")
        for raw in [nil, "a; rm -rf /", "$(whoami)"] {
            let fallback = TailscaleSetup.commands(forSelfName: raw)
            #expect(fallback.host == "<this-mac-name>")
            #expect(fallback.commandBlock == "~/.orchard/bin/orchctl allow <this-mac-name>\n~/.orchard/bin/orchctl tailnet on")
        }
    }

    @Test func onboardingLaunchPreference() throws {
        let suite = "OrchardTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!OnboardingPreferences.shouldShowOnLaunch(defaults: defaults, environment: ["ORCHARD_SKIP_ONBOARDING": "1"]))
        #expect(OnboardingPreferences.shouldShowOnLaunch(defaults: defaults, environment: [:]))
        OnboardingPreferences.markCompleted(in: defaults)
        #expect(defaults.bool(forKey: OnboardingPreferences.completedKey))
        #expect(!OnboardingPreferences.shouldShowOnLaunch(defaults: defaults, environment: [:]))
    }

    @Test func machineDetailsAreLiveAndDeviceSpecific() throws {
        var fleet = Fleet()
        let machine = MachineRecord(host: "laptop.local", adapters: [
            AdapterStatus(name: "zeta", health: .degraded),
            AdapterStatus(name: "healthy", health: .ok),
            AdapterStatus(name: "alpha", health: .down),
        ])
        var first = Fleet.agent("First", worktree: "w")
        first.cwd = "/repo/subdirectory"
        first.progress = .init(context: .init(tokens: 82, limit: 100))
        var second = Fleet.agent("Second")
        second.cwd = "/repo"
        second.progress = .init(context: .init(tokens: 98, limit: 100))
        var third = Fleet.agent("Third")
        third.cwd = "/other"
        var empty = Fleet.agent("Empty")
        empty.cwd = ""
        try fleet.laptop.publish([
            .put(id: "m-laptop", machine), .put(id: "w", WorktreeRecord(repoRoot: "/repo", branch: "main")),
            .put(id: "a", first), .put(id: "b", second), .put(id: "c", third), .put(id: "d", empty),
        ])
        try fleet.worker.publish([.put(id: "remote", first)])
        try fleet.laptopConnect()
        try fleet.workerConnect()
        let device = try #require(fleet.store.daemon(.local))
        let live = MachineSummary(device: device, agents: fleet.store.agents)
        #expect(live.projects == 2)
        #expect(live.highContext == 2)
        #expect(live.degradedAdapters == ["alpha", "zeta"])

        fleet.store.apply(DaemonBatch(status: fleet.laptop.status(.stale, silentMs: 10_000)), from: .local)
        let offline = MachineSummary(device: device, agents: fleet.store.agents)
        #expect(offline.projects == 0)
        #expect(offline.highContext == 0)
        #expect(offline.degradedAdapters.isEmpty)
    }
}
