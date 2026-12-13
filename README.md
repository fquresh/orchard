<img src="docs/icon.png" width="88" alt="">

# Orchard

I built Orchard because I kept switching between terminals to see which coding agent was waiting on me.

It's a Mac app that shows the current step, Git branch and context usage for each session it can find. If an agent asks a question or a check fails, that session moves to the top. You can leave the rest running where you started them.

![Orchard showing a sample fleet across two Macs](docs/dashboard.png)

## Try it

You'll need macOS 26 and Swift 6.2 or newer. I've tested it on Apple Silicon with the Xcode Command Line Tools.

```sh
git clone https://github.com/fquresh/orchard.git
cd orchard
./scripts/bundle.sh
swift build -c release --product orchard
open build/Orchard.app
.build/release/orchard --foreground
```

Leave that terminal open while you try the app. Press Control-C to stop the background process. The window keeps the last snapshot and marks it stale.

If you want to keep using Orchard, stop the foreground process, quit the app and run these commands from the checkout.

```sh
./scripts/install-local.sh
./scripts/install-daemon.sh --from "$HOME/Applications/Orchard"
open ~/Applications/Orchard/Orchard.app
```

The first script installs the app and command-line tools. The second starts the monitor and registers it with macOS so it runs at login. The app is signed locally. There’s no notarized download.

## Working on two Macs?

Orchard works on one Mac without Tailscale. If you use Tailscale, Orchard automatically looks for your other devices every minute. **Your Mac keeps incoming connections off by default.**

To see a second Mac’s sessions here, [give this Mac access on the other Mac](docs/setup.md#connect-a-second-mac-with-tailscale). Then press **⌘R** in Orchard. You don’t need to enter an IP address or set up port forwarding.

## Reading the dashboard

- **⌘1** shows cards. **⌘2** fits more sessions on screen.
- **⌘F** filters the list. **⌥⌘A** jumps to the next session that needs attention.
- **Ready** means the agent is available. Check the diff or test output before assuming the work passed.
- **Unknown** means Orchard couldn't establish the session's state. Click the count to see those sessions, including ones under Dormant.
- The ring shows how much of the context window is in use. If the limit is missing, you get a token count instead.

Claude Code has the most complete integration. Orchard also reads Hermes and omp sessions. The Codex, Pi, Grok, Gemini CLI and Antigravity readers are experimental. Provider updates can break detection. A session that shows up in the list may have no live terminal or timeline.

## From a terminal

```sh
cd ~/Applications/Orchard
./orchctl status
./orchctl summary --names
```

The second command prints a JSON snapshot of one Mac, including dormant sessions. Omit `--names` to hide project and branch names. For all connected Macs, choose **File → Copy Fleet Summary**. [An example and the fields it includes](docs/summary.md).

## What runs on your Mac

The `orchard` process reads local session files, process information and Git status. The app connects through `~/.orchard/orchard.sock`. Anyone with access to the socket can do more than read status, including responding to supported permission requests. Share the summary with another agent and keep the socket private.

[Setup notes](docs/setup.md) cover optional Claude Code hooks, remote Macs, troubleshooting and removal.

## Development

Run `./scripts/test.sh` for the test suite. It sets up Swift Testing on Command Line Tools installations and fails if no tests ran. Use `./scripts/gate.sh` to also build the app, render sample windows and check that a temporary monitor starts and stops.
