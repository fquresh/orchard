# /// script
# requires-python = ">=3.11"
# dependencies = ["mcp==1.30.0"]
# ///
"""Optional stdio server. Run with uv run integrations/server.py."""
from mcp.server.fastmcp import FastMCP
from orchard import TOOLS, query

server = FastMCP("Orchard")


@server.tool(description=TOOLS["orchard_status"])
def orchard_status() -> dict:
    return query("orchard_status", {})


@server.tool(description=TOOLS["orchard_attention"])
def orchard_attention() -> dict:
    return query("orchard_attention", {})


@server.tool(description=TOOLS["orchard_changes"])
def orchard_changes() -> dict:
    return query("orchard_changes", {})


@server.tool(description=TOOLS["orchard_project"])
def orchard_project(device: int, project: int, captured_ms: int) -> dict:
    return query("orchard_project", {"device": device, "project": project, "captured_ms": captured_ms})


if __name__ == "__main__":
    server.run(transport="stdio")
