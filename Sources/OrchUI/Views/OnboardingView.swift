import Foundation
import OrchCore
import SwiftUI

public nonisolated enum OnboardingPreferences {
    public static let completedKey = "orchard.didCompleteOnboarding"

    public static func shouldShowOnLaunch(
        defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["ORCHARD_SKIP_ONBOARDING"] != "1" && !defaults.bool(forKey: completedKey)
    }

    public static func markCompleted(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }
}

struct OnboardingView: View {
    let store: FleetStore
    @State private var connectNext = false

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s5) {
            VStack(alignment: .leading, spacing: Tokens.Space.s2) {
                Text("Welcome to Orchard").font(Typeface.title)
                Text("See what your coding agents are doing, across every Mac you work on.")
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Tokens.Space.s4) {
                    VStack(alignment: .leading, spacing: Tokens.Space.s3) {
                        Label("Local & Private", systemImage: "lock").font(Typeface.headline)
                        Text("Orchard monitors agents locally. No cloud account or API keys are needed. Sharing with external agents starts off.")
                        Text("The monitor’s socket stays private on this Mac.")
                        Text("~/.orchard/orchard.sock").font(Typeface.monoSmall).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Tokens.Space.s4)
                    .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))

                    localStatus
                }
            }
            HStack(spacing: Tokens.Space.s3) {
                Button("Connect a Second Mac…") {
                    connectNext = true
                    finish()
                }
                Spacer()
                Button("Get Started") { finish() }.keyboardShortcut(.defaultAction)
            }
        }
        .font(Typeface.body)
        .foregroundStyle(Tokens.Palette.textPrimary.color)
        .padding(Tokens.Space.s6)
        .frame(width: Tokens.Size.onboarding.width, height: Tokens.Size.onboarding.height)
        .background(Tokens.Palette.bgWindow.color)
        .onDisappear {
            if connectNext { store.isTailscaleSetupPresented = true }
        }
    }

    private var localStatus: some View {
        let local = store.daemon(.local)
        let online = local?.link.isLive == true
        let connecting = local == nil || local?.link == .connecting
        let adapters = (local?.machine?.adapters ?? []).filter {
            ($0.health == .ok || $0.health == .degraded)
                && !["git", "reducer", "tailnet", "process"].contains($0.name)
        }.map(\.name).sorted()

        return VStack(alignment: .leading, spacing: Tokens.Space.s3) {
            HStack(spacing: Tokens.Space.s3) {
                Label("This Mac", systemImage: "laptopcomputer").font(Typeface.headline)
                Spacer()
                Text(online ? "Online" : connecting ? "Connecting" : "Not running")
                    .foregroundStyle(online ? Tokens.Palette.statusReady.color : Tokens.Palette.statusNeeds.color)
            }
            if online {
                Text(adapters.isEmpty ? "No coding adapters detected yet." : "Coding adapters: " + adapters.joined(separator: ", "))
            } else if connecting {
                Text("Waiting for the local monitor to respond.")
            } else {
                Text("Start the local monitor in Terminal, then return here.")
                Text("~/.orchard/bin/orchard").font(Typeface.mono).textSelection(.enabled)
            }
        }
        .padding(Tokens.Space.s4)
        .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    private func finish() {
        OnboardingPreferences.markCompleted()
        store.isOnboardingPresented = false
    }
}
