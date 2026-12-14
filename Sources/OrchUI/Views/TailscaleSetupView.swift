import AppKit
import SwiftUI

nonisolated enum TailscaleSetup {
    static func commands(forSelfName raw: String?) -> (host: String, commandBlock: String) {
        let host = TailscaleCLI.safeHostToken(raw) ?? "<this-mac-name>"
        return (host, """
            ~/.orchard/bin/orchctl allow \(host)
            ~/.orchard/bin/orchctl tailnet on
            """)
    }
}

struct TailscaleSetupView: View {
    let store: FleetStore
    @State private var copyID: UUID?

    var body: some View {
        let commands = TailscaleSetup.commands(forSelfName: store.tailnetSelfName)
        VStack(alignment: .leading, spacing: Tokens.Space.s4) {
            Text("Connect a Second Mac").font(Typeface.title)
            Text(store.tailnetSummary ?? "Checking Tailscale status…")
                .font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
                .lineLimit(2)
            ScrollView {
                VStack(alignment: .leading, spacing: Tokens.Space.s3) {
                    Text("1. Install Orchard on both Macs and sign in to Tailscale with the same account on each.")
                    Text("2. Run these commands in Terminal on the second Mac.")
                    if commands.host == "<this-mac-name>" {
                        Text("Replace <this-mac-name> with this Mac’s Tailscale name, without the brackets.")
                            .foregroundStyle(Tokens.Palette.statusNeeds.color)
                    }
                    Text(verbatim: commands.commandBlock)
                        .font(Typeface.monoSmall)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Tokens.Space.s3)
                        .background(Tokens.Palette.bgSunken.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.input))
                    Button(copyID == nil ? "Copy Commands" : "Copied") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        if board.setString(commands.commandBlock, forType: .string) { copyID = UUID() }
                    }
                    .task(id: copyID) {
                        guard copyID != nil else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        copyID = nil
                    }
                    Text("Only allow a Mac you trust. Allowed Macs can respond to supported permission requests.")
                        .font(Typeface.callout).foregroundStyle(Tokens.Palette.statusNeeds.color)
                    Text("3. Return to this Mac and click Refresh Devices.")
                }
            }
            HStack(spacing: Tokens.Space.s3) {
                Button("Refresh Devices") { store.retryNow() }
                Spacer()
                Button("Done") { store.isTailscaleSetupPresented = false }.keyboardShortcut(.defaultAction)
            }
        }
        .font(Typeface.body)
        .foregroundStyle(Tokens.Palette.textPrimary.color)
        .padding(Tokens.Space.s5)
        .frame(width: Tokens.Size.tailscaleSetup.width, height: Tokens.Size.tailscaleSetup.height)
        .background(Tokens.Palette.bgWindow.color)
    }
}
