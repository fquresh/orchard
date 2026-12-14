cask "orchard" do
  version "0.2.0"
  sha256 :no_check # replace with shasum -a 256 dist/Orchard-0.2.0.dmg on release

  url "https://github.com/fquresh/orchard/releases/download/v#{version}/Orchard-#{version}.dmg"
  name "Orchard"
  desc "Native macOS dashboard for coding agents across your Macs"
  homepage "https://github.com/fquresh/orchard"

  depends_on macos: ">= :tahoe"

  app "Orchard.app"
  binary "CLI/orchard"
  binary "CLI/orchctl"
  binary "CLI/orch-hook"

  caveats <<~EOS
    Run orchard --foreground to monitor this Mac until you press Control-C.
    For an optional login service, run this from the matching Orchard checkout:
      ./scripts/install-daemon.sh --from "$(brew --prefix)/bin"
    To pair Macs, sign in to Tailscale on both and choose Help → Connect a Second Mac… in Orchard.
  EOS

  zap trash: [
    "~/.orchard/fleet.json",
    "~/.orchard/history.json",
    "~/.orchard/log",
    "~/Library/Preferences/dev.orchard.app.plist",
  ]
end
