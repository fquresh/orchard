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
