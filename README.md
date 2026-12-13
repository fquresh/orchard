<img src="docs/icon.png" width="88" alt="">

# Orchard

I built Orchard because I kept switching between terminals to see which coding agent was waiting on me.

It's a Mac app that shows the current step, Git branch and context usage for each session it can find. If an agent asks a question or a check fails, that session moves to the top. You can leave the rest running where you started them.

![Orchard showing a sample fleet across two Macs](docs/dashboard.png)

## Install

On macOS 26 with Swift 6.2 or newer, quit any running copy of Orchard and run

```sh
git clone https://github.com/fquresh/orchard.git
cd orchard
./scripts/setup.sh
```

The script builds the app, installs it in `~/Applications/Orchard`, starts the monitor at login and opens the dashboard. The first build takes a few minutes. The app is signed locally. There’s no notarized download.

Already have the source? Run `./scripts/setup.sh` from the updated checkout. Your coding agents can keep running. [Try Orchard without installing the login service](docs/setup.md#try-it-without-installing).

## Machines and changes

Click the computer icon above the cards. Pick a Mac to see its sessions. **Changes** shows up to 100 state transitions observed while Orchard was open. Click a change to inspect the session, or choose **Mark Reviewed** to clear the list. A session becoming ready says nothing about whether its tests passed.

<img src="docs/machines.png" width="384" alt="Two Macs with their working, waiting and failed sessions grouped by coding tool">

A shared worktree notice means two or more working sessions reference the same worktree on one Mac. They might be editing different files. A disconnected Mac shows its last update and contributes no live counts in this panel.

Choose **Orchard**, **Light** or **Dark** in Settings. Orchard is the default.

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

## Ask another agent

[Hermes and MCP setup](integrations/README.md) explains how to ask which sessions need you. Sharing is off by default. The tools read a local report without names, prompts, commands or network addresses.

## What runs on your Mac

The `orchard` process reads local session files, process information and Git status. The app connects through `~/.orchard/orchard.sock`. Anyone with access to the socket can do more than read status, including responding to supported permission requests. Share the summary with another agent and keep the socket private.

[Setup notes](docs/setup.md) cover optional Claude Code hooks, remote Macs, troubleshooting and removal.

## Development

Run `./scripts/test.sh` for the test suite. It sets up Swift Testing on Command Line Tools installations and fails if no tests ran. Use `./scripts/gate.sh` to also build the app, render sample windows and check that a temporary monitor starts and stops.
