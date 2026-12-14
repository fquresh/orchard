<p align="center">
  <img src="docs/icon.png" width="92" alt="Orchard icon">
</p>

<h1 align="center">Orchard</h1>

<p align="center">
  <strong>See what your coding agents are doing, across every Mac you work on.</strong>
</p>

<p align="center">
  A lightweight, native macOS dashboard for Claude Code, Codex, Hermes, and other coding agents.<br>
  No cloud account. No API keys. No Electron. Strictly local-first.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#where-orchard-shines">Features</a> ·
  <a href="#benchmarks-apple-m1">Benchmarks</a> ·
  <a href="#universal-read-only-interface">CLI / MCP / Hermes</a> ·
  <a href="#security--privacy">Security</a>
</p>

---

![Orchard showing a sample fleet across two Macs](docs/dashboard.png)

Running multiple coding agents across terminals—or across a MacBook and a desktop Mac—quickly turns into tab-switching roulette. You leave your desk for 30 minutes and come back wondering: *Who is blocked on a permission prompt? Did a build fail? Are two agents editing the same file? Is a session quietly burning through 92% of its context window?*

**Orchard lives in your menu bar and answers all of that in one glance.** Leave your agents running wherever you started them; Orchard watches local session stores, process CPU/liveness, and Git worktrees, surfacing anything that needs you straight to the top.

---

## Where Orchard Shines

### 1. "What changed while I was away?" Catch-Up Briefing (`⇧⌘M`)
Step away from your desk and come back to a structured briefing instead of reconstructing 10 terminal tabs. Orchard tracks away time automatically when your Mac sleeps or locks, persists a bounded, privacy-safe transition history locally (`~/.orchard/history.json`), and groups live activity into:

- **Needs You** — permission prompts, questions, failed builds, and high-confidence stalls
- **Finished** — clearly distinguishing observed **`Checks passed`** from **`Turn finished — verify checks`** (Orchard never infers passing tests just because an agent went idle)
- **Still Working** — active sessions with current step and duration
- **Watch** — sessions hitting **80% / 90% context pressure** or **active workspace conflicts**
- **Offline Machines** — kept strictly separate from live totals, showing last-known update age

Filter by **Since away**, **15m**, **1h**, **4h**, or **All**, click any item to jump straight to its inspector, or hit **Mark Reviewed**.

### 2. Evidence-Based Agent Conflict Detection
Running parallel agents on the same repo? Orchard detects collisions deterministically from observed session data—never guessing from noisy filesystem watchers and never auto-killing your agents:

- **Potential file conflict** — two or more working sessions in the same workspace report editing the same file path (cards, inspector callout listing peers & exact files, and machine overview)
- **Shared workspace** — multiple working sessions operating in the same Git worktree or directory
- **Same branch across worktrees** — informational notice when distinct worktrees target the same branch

### 3. Effortless Multi-Mac Fleet Visibility over Tailscale
Monitor agents running on a Mac Studio or Mac mini right from your MacBook.

<p align="center">
  <img src="docs/machines.png" width="400" alt="Orchard Machines overview showing two Macs grouped by coding tool">
</p>

- **Zero port forwarding, zero IP typing:** Orchard discovers your other Macs automatically via Tailscale every minute.
- **Incoming connections stay off by default:** Open **Help → Connect a Second Mac…** for the in-app **Guided Tailscale Setup** with copyable, shell-safe commands pre-filled with this Mac's hostname.
- **Per-machine health at a glance:** Working count, attention count, active projects, context pressure, workspace conflicts, and degraded adapter health.

### 4. Universal Read-Only Interface (CLI, MCP & Hermes Plugin)
Orchard is built to stay useful no matter which coding agent becomes your favorite. Opt in once via **Settings → Local agents → Share anonymous fleet status** to expose a strictly read-only, anonymous local report (`~/.orchard/fleet.json`) to scripts and other AI agents:

```text
                    Orchard (Dashboard)
                            │
           Anonymous 0600 local report (opt-in)
                            │
        ┌───────────────────┼───────────────────┐
        │                   │                   │
    orchctl CLI        FastMCP Server     Hermes Plugin
  fleet / attention     stdio server     orchard_status
  changes / projects   (Claude / Codex)  orchard_attention
```

Ask Hermes (or any MCP-capable agent): *"Which sessions across my Macs need my attention right now?"*—without ever giving it access to your control socket, shell, or transcripts.

```sh
~/Applications/Orchard/orchctl fleet
~/Applications/Orchard/orchctl attention
~/Applications/Orchard/orchctl changes --since 1h
~/Applications/Orchard/orchctl projects
```

See [integrations/README.md](integrations/README.md) for one-minute **Hermes** and **MCP** setup.

### 5. High-Signal Attention Engine & Context Intelligence
- **CPU-backed stall detection:** Correlates silent sessions with flat process CPU time for high-confidence stall warnings.
- **Smart context-pressure rings:** Tracks per-turn context usage (never mistaking lifetime token totals for context window size) with warning tiers at **80% (high)** and **90% (critical)** across Claude, Gemini, Codex/GPT-5/o3/o4, Grok, DeepSeek, and Qwen.
- **Three native themes:** **Orchard** (Evergreen, default, including WCAG ≥ 7:1 High Contrast support), **Light**, and **Dark**, synced across the main window and menu bar popover.

---

## Supported Agents

| Agent | Integration Depth | Notes |
|---|---|---|
| **Claude Code** | Full | Live transcripts, tool steps, plans, checks, context %, timeline, optional permission hooks |
| **Hermes** | Full | Up to 128 sessions from `state.db` + batched `kanban.db` task boards, approval/input waits, lease PIDs |
| **omp** | Verified | Session logs, plans, checks, timeline |
| **Codex, Pi, Grok, Gemini CLI, Antigravity** | Experimental | Session log readers + process liveness; provider format updates can change detection |
| **Aider, OpenCode, Cursor Agent, Amp, Droid, Goose** | Process-level | Automatic live process & CPU activity detection |

---

## Benchmarks (Apple M1)

Native Swift 6 + AppKit/SwiftUI—built to sit in your menu bar all day without noticing it. Measured with `./scripts/benchmark.sh --counts "10 50 100" --trials 5` on a **MacBookAir10,1** (Apple M1, 16 GiB RAM, macOS 26.3.1, Swift 6.3.3, release build, 1280×800 window with inspector open):

| Sessions | Idle CPU p50 / p90 | Arrow Navigation p50 / p90 | Filter Key p50 / p90 | Card Redraws / Filter Key |
| ---: | ---: | ---: | ---: | ---: |
| **10** | 1.6 / 1.7 ms | 13.8 / 14.6 ms | 24.7 / 30.2 ms | **0.0** |
| **50** | 1.7 / 1.9 ms | 12.9 / 13.7 ms | 23.5 / 27.0 ms | **0.0** |
| **100** | 1.9 / 1.9 ms | 12.7 / 17.8 ms | 27.2 / 33.4 ms | **0.0** |

Arrow navigation evaluates **2 card views** (previous + next selection) regardless of whether you have 10 or 100 sessions. See [docs/benchmarks.md](docs/benchmarks.md) for methodology, memory harness (`measure.sh`), and how to reproduce on your hardware.

---

## What Orchard Is *Not*

Orchard intentionally stays focused so it never becomes another heavy workspace competing with your editor or terminal:

- **Not an Electron app** — native Swift 6, AppKit collection grid, SwiftNIO transport.
- **Not a cloud service** — zero accounts, zero telemetry, zero external servers.
- **Not an autonomous approver** — you stay in control of every permission decision.
- **Not an AI chat client or IDE** — keep using your favorite terminal, multiplexer, or coding app; Orchard is the instrument panel above them.

---

## Install

Requires **macOS 26+** and **Swift 6.2+** (Command Line Tools). Quit any running copy of Orchard and run:

```sh
git clone https://github.com/fquresh/orchard.git
cd orchard
./scripts/setup.sh
```

`setup.sh` builds the release binaries, installs `Orchard.app` and CLI tools into `~/Applications/Orchard`, starts the `orchard` LaunchAgent, and opens the dashboard with the first-launch **Welcome & Setup Guide**. Your running coding agents do not need to restart.

- **Try without installing the login service:** [docs/setup.md](docs/setup.md#try-it-without-installing)
- **Build a `.dmg` (with optional Developer ID signing & notarization):** `./scripts/package-dmg.sh` ([packaging guide](docs/setup.md#package-a-disk-image))
- **Homebrew Cask template:** [packaging/homebrew/orchard.rb](packaging/homebrew/orchard.rb)

### Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⇧⌘M` | Open **Machines & Catch-Up Briefing** |
| `⌥⌘A` | Jump to next session needing attention |
| `⌘K` | Command palette |
| `⌘F` | Filter agents |
| `⌘1` / `⌘2` | Switch between **Cards** and **Table** |
| `⌘R` | Refresh all local and remote machines |
| `⌃⌘S` / `⌃⌘I` | Toggle sidebar / inspector |

---

## Security & Privacy

- **Private control socket:** `orchard` communicates with the dashboard over `~/.orchard/orchard.sock` (`0600`). Because the socket can respond to supported permission requests, **never expose it to external agents**.
- **Strict Tailnet authorization:** Remote TCP connections (`23947`) are disabled by default. When enabled, `orchard` verifies every peer via `tailscale whois`—rejecting tagged nodes, other users, and any node not explicitly allowlisted via `orchctl allow`.
- **Anonymous external sharing:** Optional agent reporting (`~/.orchard/fleet.json`, off by default) writes owner-only `0600` atomic snapshots inside a `0700` directory with zero prompts, transcripts, commands, paths, session IDs, or project/branch names—and removes the file on clean quit.
- **Read-only local inspection:** Session readers open SQLite stores (`mode=ro`, `SQLITE_OPEN_READONLY`) and JSONL logs read-only and run Git with `--no-optional-locks`.

See [docs/setup.md](docs/setup.md) and [docs/summary.md](docs/summary.md) for full details.

---

## Development

```sh
./scripts/test.sh                                  # Full Swift Testing suite (1,176 tests, 0 warnings)
python3 -m unittest discover -s integrations -v    # Hermes & MCP integration tests
./scripts/gate.sh                                  # Release build, warnings, selftests, tests, bundle, snapshots, smoke
```
