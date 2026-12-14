# Sharing a fleet snapshot

Use **File → Copy Fleet Summary** to copy all the machines in the dashboard. The copy includes sessions hidden by filters and collapsed sections. Choose whether to include project and branch names.

For a single machine, run `orchctl summary`. Here's a shortened example with one idle session.

```json
{
  "schema": "orchard.summary.v1",
  "captured_ms": 1797000000000,
  "records": 1,
  "unreadable_records": 0,
  "counts": { "idle": 1 },
  "dormant": 1,
  "agents": [
    {
      "project": 1,
      "provider": "claude-code",
      "state": "idle",
      "confidence": "high",
      "dormant": true,
      "context_tokens": 48000,
      "context_limit": 200000
    }
  ]
}
```

- `records` counts sessions the monitor could read. The state counts add up to that number. Dormant sessions are already included.
- `project` groups records by repository root or working directory. The numbers can change between snapshots and are local to a machine.
- `--names` adds the last folder name and Git branch where available. Check these before sharing. They may identify private work.
- `activity` is a short verb such as `editing`. The summary leaves out raw commands, prompts, transcripts and session IDs.
- `plan_done` and `plan_total` count reported steps. They say nothing about whether tests passed.
- `captured_ms`, `last_event_ms` and `since_ms` are Unix times in milliseconds. A missing field means the information wasn't available.

The clipboard format, `orchard.fleet.v1`, wraps these summaries in a `devices` array. Each live machine has a `snapshot`. Disconnected machines may have a `last_known` entry instead. Keep those out of current totals.

If another tool runs the command, give it only the JSON output. A nonzero exit means the snapshot failed. Reporting zero agents in that case would hide a broken connection.

## Context and conflicts

In `orchard.summary.v1`, an agent’s `context_pressure` is `"high"` at 80% of its context limit and `"critical"` at 90% or more. Orchard omits it below 80% or when usage cannot be determined.

When Orchard finds conflicts among working sessions, the machine summary includes a `collisions` object. Each number counts groups. The object contains no paths, branch names or session identifiers.

| Field | What counts as one group |
| --- | --- |
| `overlapping_files` | A shared workspace where at least two sessions report editing the same file |
| `shared_workspace` | A shared worktree or working directory with no observed file overlap |
| `same_branch` | The same repository and branch active in distinct worktrees |

## Read the anonymous fleet report

Turn on **Settings → Local agents → Share anonymous fleet status** and leave the app open. These commands read the local report. Device and project numbers apply only to that capture.

- `orchctl projects` groups sessions by project on each live device. Each group includes session and dormant totals, state counts, providers and the highest reported `max_context_pressure`, when available.
- `orchctl changes --since 1h` returns events from the hour ending at `captured_ms`. Use a positive integer followed by `s`, `m`, `h` or `d`. Omit `--since` for all available events.

The report’s top-level `changes` array, also returned by `orchctl fleet`, holds up to 100 recent events. Each includes `at_ms`, `provider`, the resulting state `after` and an event `kind`. Kinds are `state_transition`, `session_arrived`, `session_ended`, `check_passed`, `check_failed` and `context_pressure`. Events can include `before`, numeric `device` and `project` references, and `pressure` (`"high"` or `"critical"`). One session can produce multiple events. Only a check event reports a check result.
