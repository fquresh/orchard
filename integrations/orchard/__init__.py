"""Read only the opt-in report. No monitor socket, network, subprocess or model calls."""
import json
import os
from pathlib import Path
import stat
import time

REPORT = Path.home() / ".orchard" / "fleet.json"
_DEFAULT_REPORT = REPORT
CHANGE_KINDS = {"state_transition", "session_arrived", "session_ended", "check_passed",
                "check_failed", "context_pressure"}
STATES = {"needs_input", "failed", "suspect", "working", "ready", "unknown", "idle", "ended"}
PROVIDERS = {"claude-code", "hermes", "omp", "pi", "antigravity", "grok", "gemini-cli",
             "codex", "opencode", "aider", "cursor-agent", "amp", "droid", "goose"}
ATTENTION = {"needs_input", "failed", "suspect"}
TOOLS = {
    "orchard_status": "Summarize Orchard sessions by device and anonymous project, including dormant sessions.",
    "orchard_attention": "List current requests, failures and suspected problems on connected Macs.",
    "orchard_project": "Inspect a numbered project on one device from a specific Orchard snapshot.",
    "orchard_changes": "List up to 100 recent changes. Use since_minutes to limit the time window.",
}


def _report_path():
    if REPORT != _DEFAULT_REPORT:
        return REPORT
    orchard_home = os.environ.get("ORCHARD_HOME")
    return Path(orchard_home) / "fleet.json" if orchard_home else REPORT


def _read():
    limit = 4 * 1024 * 1024
    path = _report_path()
    directory = os.stat(path.parent)
    if not stat.S_ISDIR(directory.st_mode) or directory.st_uid != os.getuid() or directory.st_mode & 0o022:
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError
        if info.st_size > limit:
            raise ValueError
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError
    result = json.loads(data)
    if result["schema"] != "orchard.fleet.v1" or not -5000 <= time.time() * 1000 - _number(result["captured_ms"]) <= 45000:
        raise ValueError
    return result


def _number(value):
    if type(value) is not int or not 0 <= value < 2**63:
        raise ValueError
    return value


def _state(value):
    return value if value in STATES else "unknown"


def _agent(row):
    item = {"state": _state(row["state"]), "dormant": row.get("dormant") is True,
            "provider": row["provider"] if row["provider"] in PROVIDERS else "other"}
    for field in ("project", "context_tokens", "context_limit", "last_event_ms", "since_ms"):
        if field in row:
            item[field] = _number(row[field])
    if row.get("confidence") in ("high", "medium", "low"):
        item["confidence"] = row["confidence"]
    if row.get("context_pressure") in ("high", "critical"):
        item["context_pressure"] = row["context_pressure"]
    return item


def _change(row):
    item = {"after": _state(row["after"]), "at_ms": _number(row["at_ms"])}
    if "before" in row:
        item["before"] = _state(row["before"])
    if row.get("kind") in CHANGE_KINDS:
        item["kind"] = row["kind"]
    if "provider" in row:
        item["provider"] = row["provider"] if row["provider"] in PROVIDERS else "other"
    for key in ("device", "project"):
        if key in row:
            item[key] = _number(row[key])
    if row.get("pressure") in ("high", "critical"):
        item["pressure"] = row["pressure"]
    return item


def _valid_args(tool, args):
    if not isinstance(args, dict) or not isinstance(tool, str) or tool not in TOOLS:
        return False
    if tool == "orchard_project":
        return (set(args) == {"device", "project", "captured_ms"}
                and all(type(v) is int and v > 0 for v in args.values()))
    if tool == "orchard_changes" and args:
        minutes = args.get("since_minutes")
        return set(args) == {"since_minutes"} and type(minutes) is int and 1 <= minutes <= 10080
    return not args


def query(tool, args):
    args = {} if args is None else args
    if not _valid_args(tool, args):
        return {"error": "Unexpected tool or arguments."}
    try:
        report = _read()
        now = report["captured_ms"]
        if tool == "orchard_changes":
            minutes = args.get("since_minutes")
            cutoff = now - minutes * 60_000 if minutes is not None else 0
            changes = [_change(row) for row in report["changes"][-100:]]
            return {"captured_ms": now, "changes": [row for row in changes if row["at_ms"] >= cutoff]}
        project = tool == "orchard_project"
        if project and args["captured_ms"] != now:
            return {"error": "Use device, project and captured_ms from the latest orchard_status."}
        devices = []
        for device in report["devices"]:
            index = _number(device["device"])
            if project and args["device"] != index:
                continue
            item = {"device": index, "live": device["live"] is True}
            devices.append(item)
            if not item["live"]:
                continue
            item["unreadable"] = _number(device["unreadable_entities"])
            snapshot = device["snapshot"]
            collisions = snapshot.get("collisions")
            if not project and isinstance(collisions, dict):
                item["collisions"] = {key: _number(collisions[key]) for key in
                                      ("overlapping_files", "shared_workspace", "same_branch") if key in collisions}
            agents = [_agent(row) for row in snapshot["agents"]]
            if project:
                agents = [row for row in agents if row.get("project") == args["project"]]
            if tool == "orchard_attention":
                agents = [row for row in agents if row["state"] in ATTENTION]
            item["agents"] = agents
        if not any(d["live"] for d in devices):
            return {"error": "No live machine available.", "devices": devices}
        return {"captured_ms": now, "devices": devices}
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError):
        return {"error": "No usable report. Open Orchard and enable Share anonymous fleet status in Settings."}


def _handler(name):
    def handle(args, **kwargs):
        return json.dumps(query(name, args), separators=(",", ":"))
    return handle


def register(ctx):
    for name, description in TOOLS.items():
        keys = ["device", "project", "captured_ms"] if name == "orchard_project" else []
        properties = {key: {"type": "integer", "minimum": 1} for key in keys}
        if name == "orchard_changes":
            properties["since_minutes"] = {"type": "integer", "minimum": 1, "maximum": 10080}
        schema = {"name": name, "description": description, "parameters": {
            "type": "object", "properties": properties,
            "required": keys, "additionalProperties": False}}
        ctx.register_tool(name=name, toolset="orchard", schema=schema, handler=_handler(name),
                          description=description, default_platforms=("cli",))
