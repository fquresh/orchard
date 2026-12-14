# Ask about your agents

Open Orchard → Settings → Local agents and turn on **Share anonymous fleet status**. Leave Orchard running. Try this in a terminal first.

```sh
cd ~/Applications/Orchard
./orchctl fleet
./orchctl attention
./orchctl projects
./orchctl changes --since 1h
```

`orchctl projects` groups live sessions by device and anonymous project number. `orchctl changes --since 1h` shows changes in the hour ending at capture time. Use a positive integer followed by `s`, `m`, `h` or `d`, or omit `--since` for all reported changes.

Set `ORCHARD_HOME` to the same directory for Orchard and its readers to override `~/.orchard`. All four commands accept `--home <path>` to override that directory for one invocation.

Choose one of the integrations below on the Mac running Orchard. Both read the same report, including connected Macs.

## Hermes

From the root of the checkout, run these commands once. They use your current Hermes profile and stop if a plugin named orchard already exists.

```sh
(
  set -e
  target="${HERMES_HOME:-$HOME/.hermes}/plugins/orchard"
  mkdir -p "$(dirname "$target")"
  mkdir "$target"
  cp integrations/orchard/__init__.py integrations/orchard/plugin.yaml "$target/"
  hermes plugins enable orchard
)
```

Start a fresh Hermes CLI session. Ask “Which sessions need my attention? List disconnected Macs separately.” The plugin requests the CLI as its default platform. Check your tool settings before using a messaging gateway. Run `hermes plugins disable orchard` to disable it.

## MCP

Add a local stdio server in your client. Set the command to `uv` and supply two arguments, `run` and the absolute path to `integrations/server.py`. From the checkout, `pwd` prints the directory you need. The first run downloads the Python dependencies.

## What the tools return

- `orchard_status` lists live sessions, including dormant ones. Disconnected Macs have a status flag and no current totals.
- `orchard_attention` filters live sessions to requests, failures and suspected problems.
- `orchard_project` takes the device number, project number and capture time from a status call. If the report changed, ask for status again. Numbers can be reassigned.
- `orchard_changes` lists up to 100 observed changes. Its optional `since_minutes` argument accepts integers from 1 through 10080 and measures back from capture time. A session can appear more than once. The dashboard resolves names locally.

## Privacy and freshness

Sharing starts off. When enabled, Orchard replaces `~/.orchard/fleet.json` with an owner-only file on startup, about every 15 seconds and sooner when the event count changes. Turning sharing off or quitting cleanly removes `fleet.json`. The tools reject reports older than 45 seconds or more than 5 seconds in the future. A report can briefly reflect the state before a disconnect.

The file includes provider names, states, event times, token counts and anonymous project numbers. The CLI fleet report can include old snapshots in `last_known`. Keep these separate from live counts. Anyone running as your Mac user can read the file. Your agent may forward tool results to its model provider. Turning sharing off can’t recall previous responses.

The integrations never open the monitor socket, send permission decisions or start commands. They do not restrict other tools your agent already has. For a one-time handoff, leave sharing off and use **File → Copy Fleet Summary**.
