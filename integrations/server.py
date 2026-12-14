# /// script
# requires-python = ">=3.11"
# dependencies = ["mcp>=1.2.0,<2.0.0"]
# ///
"""Optional stdio server. Run with uv run integrations/server.py."""
from pathlib import Path
import sys

from mcp.server.fastmcp import FastMCP

sys.path.insert(0, str(Path(__file__).resolve().parent))
from orchard import TOOLS, query

server = FastMCP("Orchard")


@server.tool(description=TOOLS["orchard_status"])
def orchard_status() -> dict:
    return query("orchard_status", {})


@server.tool(description=TOOLS["orchard_attention"])
def orchard_attention() -> dict:
    return query("orchard_attention", {})


@server.tool(description=TOOLS["orchard_changes"])
def orchard_changes(since_minutes: int | None = None) -> dict:
    return query("orchard_changes", {"since_minutes": since_minutes} if since_minutes is not None else {})


@server.tool(description=TOOLS["orchard_project"])
def orchard_project(device: int, project: int, captured_ms: int) -> dict:
    return query("orchard_project", {"device": device, "project": project, "captured_ms": captured_ms})


if __name__ == "__main__":
    server.run(transport="stdio")
