"""Read only the opt-in report. No monitor socket, network, subprocess or model calls."""
import json
import os
from pathlib import Path
import stat
import time

REPORT = Path.home() / ".orchard" / "fleet.json"
STATES = {"needs_input", "failed", "suspect", "working", "ready", "unknown", "idle", "ended"}
PROVIDERS = {"claude-code", "hermes", "omp", "pi", "antigravity", "grok", "gemini-cli",
             "codex", "opencode", "aider", "cursor-agent", "amp", "droid", "goose"}
ATTENTION = {"needs_input", "failed", "suspect"}
TOOLS = {
    "orchard_status": "Summarize Orchard sessions by device and anonymous project, including dormant sessions.",
    "orchard_attention": "List current requests, failures and suspected problems on connected Macs.",
    "orchard_project": "Inspect a numbered project on one device from a specific Orchard snapshot.",
    "orchard_changes": "List up to 100 observed state transitions since launch or review. May include repeated sessions.",
}


def _read():
    limit = 4 * 1024 * 1024
    fd = os.open(REPORT, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError
    result = json.loads(data)
    if result["schema"] != "orchard.fleet.v1" or not 0 <= time.time()*1000 - _number(result["captured_ms"]) <= 45000:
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
    return item


def query(tool, args):
    try:
        if tool not in TOOLS or (tool != "orchard_project" and args):
            return {"error": "Unexpected tool or arguments."}
        report = _read()
        now = report["captured_ms"]
        if tool == "orchard_changes":
            return {"captured_ms": now, "changes": [
                {"before": _state(c["before"]), "after": _state(c["after"]), "at_ms": _number(c["at_ms"])}
                for c in report["changes"][-100:]]}
        project = tool == "orchard_project"
        if project and (set(args) != {"captured_ms", "device", "project"} or
                        any(type(v) is not int or v <= 0 for v in args.values()) or args["captured_ms"] != now):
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
            agents = [_agent(row) for row in device["snapshot"]["agents"]]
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
        schema = {"name": name, "description": description, "parameters": {
            "type": "object", "properties": {key: {"type": "integer", "minimum": 1} for key in keys},
            "required": keys, "additionalProperties": False}}
        ctx.register_tool(name=name, toolset="orchard", schema=schema, handler=_handler(name),
                          description=description, default_platforms=("cli",))
