#!/usr/bin/env python3
"""Generate the two manifest.json files.

The tools block is read from the running servers rather than hand-maintained,
so the bundle's advertised tool list cannot drift from what the server really
exposes. Run build.sh with the stack up to refresh it.
"""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).parent
VERSION = "0.1.0"
REPO = "https://github.com/janlijanli/pg-postgis-mcp"

COMMON = {
    "manifest_version": "0.2",
    "version": VERSION,
    "author": {"name": "Jan Liechti", "url": "https://github.com/janlijanli"},
    "repository": {"type": "git", "url": REPO},
    "homepage": REPO,
    "documentation": f"{REPO}#readme",
    "license": "MIT",
    "icon": "icon.png",
    "keywords": ["postgis", "postgresql", "geospatial", "gis", "switzerland",
                 "gwr", "swisstopo", "openstreetdata"],
    "compatibility": {"platforms": ["darwin", "linux", "win32"]},
}

USER_CONFIG = {
    "docker_path": {
        "type": "string",
        "title": "Path to the docker binary",
        "description": ("Leave empty to look in the usual places "
                        "(/usr/local/bin, /opt/homebrew/bin, Rancher, Docker Desktop). "
                        "Set it if your install is elsewhere — find it with: which docker"),
        "required": False,
        "default": "",
    },
    "container_name": {
        "type": "string",
        "title": "Container name",
        "description": "Only change this if you renamed the container in docker-compose.yml.",
        "required": False,
        "default": "",
    },
}

BUNDLES = {
    "swiss-geo": {
        "display_name": "Swiss geodata — PostGIS (advanced)",
        "description": ("Spatial tools over the Swiss building register and administrative "
                        "boundaries in PostGIS: address search, nearest neighbour, bounding "
                        "box, buffers, reverse geocoding and aggregation."),
        "long_description": (
            "Talks to the `pgmcp-advanced` container of the pg-postgis-mcp playground, which "
            "serves real Swiss open geodata from PostGIS: the federal register of buildings "
            "and dwellings (GWR, BFS), swissBOUNDARIES3D and the official postcode "
            "perimeters (swisstopo).\n\n"
            "Coordinates go in and come out as WGS84 longitude/latitude; distances are metres "
            "measured in LV95, so they are true ground distances; geometry output is GeoJSON.\n\n"
            "**The stack has to be running**: `docker compose up -d` in your pg-postgis-mcp "
            "checkout. Every call is logged and can be watched as a chat at "
            "http://localhost:8810."
        ),
        "mode": "advanced",
        "container": "pgmcp-advanced",
        "port": 8808,
        "win_args": ["exec", "-i", "-e", "MCP_TRANSPORT=stdio",
                     "pgmcp-advanced", "python", "-u", "server.py"],
    },
    "swiss-geo-simple": {
        "display_name": "Swiss geodata — PostGIS (simple shell server)",
        "description": ("The deliberately primitive half of the pg-postgis-mcp playground: a "
                        "200-line shell script serving four tools over the same database."),
        "long_description": (
            "Talks to the `pgmcp-simple` container of the pg-postgis-mcp playground. That "
            "server is a POSIX shell script with no framework and no SDK — it reads JSON-RPC "
            "on stdin, runs one psql per call and prints the result — and exists as a "
            "contrast to the Python one.\n\n"
            "**The stack has to be running**: `docker compose up -d` in your pg-postgis-mcp "
            "checkout."
        ),
        "mode": "simple",
        "container": "pgmcp-simple",
        "port": 8809,
        "win_args": ["exec", "-i", "pgmcp-simple", "/srv/mcp_simple.sh"],
    },
}


def live_tools(port: int) -> list[dict[str, str]]:
    """Ask the running server for its tools; [] if it is not up."""
    import urllib.error
    import urllib.request

    url = f"http://localhost:{port}/mcp"
    hdr = {"Content-Type": "application/json",
           "Accept": "application/json, text/event-stream",
           "MCP-Protocol-Version": "2025-06-18"}

    def call(method, params, _id):
        body = {"jsonrpc": "2.0", "id": _id, "method": method, "params": params}
        req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=hdr)
        with urllib.request.urlopen(req, timeout=20) as r:
            raw = r.read().decode()
        for line in raw.splitlines():
            if line.startswith("data:"):
                return json.loads(line[5:].strip())
        return json.loads(raw)

    try:
        call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                            "clientInfo": {"name": "mcpb-build", "version": "0"}}, 1)
        res = call("tools/list", {}, 2)
    except (urllib.error.URLError, OSError, ValueError) as exc:
        print(f"  ! server on :{port} unreachable ({exc}); keeping any existing tools block",
              file=sys.stderr)
        return []

    out = []
    for t in res["result"]["tools"]:
        desc = (t.get("description") or "").split(". ")[0].rstrip(".")
        out.append({"name": t["name"], "description": desc + "." if desc else ""})
    return out


def main() -> int:
    for name, spec in BUNDLES.items():
        target = HERE / f"manifest.{name}.json"
        tools = live_tools(spec["port"])
        if not tools and target.exists():
            tools = json.loads(target.read_text()).get("tools", [])

        manifest = {
            **COMMON,
            "name": name,
            "display_name": spec["display_name"],
            "description": spec["description"],
            "long_description": spec["long_description"],
            "server": {
                "type": "binary",
                "entry_point": "server/run.sh",
                "mcp_config": {
                    "command": "${__dirname}/server/run.sh",
                    "args": [],
                    "env": {
                        "PGMCP_MODE": spec["mode"],
                        "PGMCP_CONTAINER": spec["container"],
                        "PGMCP_DOCKER": "${user_config.docker_path}",
                        "PGMCP_CONTAINER_OVERRIDE": "${user_config.container_name}",
                    },
                    # Windows calls docker.exe directly instead of going
                    # through the launcher. Two reasons: Node has refused to
                    # spawn .bat/.cmd without shell:true since the 2024
                    # argument-injection fix, so a batch launcher is a
                    # liability; and a Windows GUI app does inherit the system
                    # PATH (unlike a macOS .app), so a bare "docker" resolves
                    # where on macOS it would not. The cost is that Windows
                    # loses the launcher's pre-flight checks -- a stopped
                    # container shows docker's own error rather than ours.
                    "platform_overrides": {
                        "win32": {"command": "docker", "args": spec["win_args"]},
                    },
                },
            },
            "user_config": USER_CONFIG,
        }
        if tools:
            manifest["tools"] = tools
            manifest["tools_generated"] = False

        # Key order follows the schema so the file reads top-down.
        target.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
        print(f"  wrote {target.name} ({len(tools)} tools)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
