#!/usr/bin/env python3
"""Log viewer for the two MCP servers: their JSON-line logs as a chat.

Deliberately dependency-free — Python's standard library only, so the image is
`python:3.13-slim` with nothing installed into it and it builds on arm64 without
a wheel in sight. It mounts the shared log volume read-only and never touches
the database.

Endpoints:

    GET /                      the single-page UI
    GET /api/servers           which logs exist, and their size
    GET /api/log?server=&pos=  events appended since byte offset `pos`

Polling with a byte offset rather than SSE: the client asks for what is new, the
server hands back the parsed events and the next offset. Rotation is detected by
the file having shrunk, and the client restarts from the tail.
"""

from __future__ import annotations

import json
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

LOG_DIR = Path(os.environ.get("MCP_LOG_DIR", "/var/log/mcp"))
STATIC_DIR = Path(__file__).parent / "static"
PORT = int(os.environ.get("VIEWER_PORT", 8000))
TAIL_BYTES = int(os.environ.get("VIEWER_TAIL_BYTES", 256 * 1024))
MAX_CHUNK = int(os.environ.get("VIEWER_MAX_CHUNK", 1024 * 1024))

SERVERS = {
    "advanced": {"file": "advanced.jsonl", "label": "advanced (Python SDK)"},
    "simple": {"file": "simple.jsonl", "label": "simple (shell)"},
}


def log_path(server: str) -> Path | None:
    spec = SERVERS.get(server)
    return LOG_DIR / spec["file"] if spec else None


def read_events(server: str, pos: int) -> dict:
    """Parse whatever has been appended since `pos`.

    Returns the events, the new offset, and whether the client should throw away
    what it has (first load, or the file rotated under us).
    """
    path = log_path(server)
    if path is None:
        return {"error": f"unknown server {server!r}"}
    if not path.exists():
        return {"events": [], "pos": 0, "reset": pos != 0, "missing": True, "size": 0}

    size = path.stat().st_size
    reset = False

    if pos < 0 or pos > size:
        # Rotated, or a stale offset from a previous run of the stack.
        pos, reset = 0, True
    if pos == 0:
        reset = True
        if size > TAIL_BYTES:
            pos = size - TAIL_BYTES  # start from the tail, not from 16 MB ago

    with path.open("rb") as fh:
        fh.seek(pos)
        raw = fh.read(MAX_CHUNK)

    consumed = len(raw)
    # Keep a trailing partial line for the next poll: the server may be
    # mid-write.
    nl = raw.rfind(b"\n")
    if nl == -1:
        return {"events": [], "pos": pos, "reset": reset, "size": size}
    body, consumed = raw[: nl + 1], nl + 1

    events = []
    lines = body.decode("utf-8", errors="replace").splitlines()
    if reset and pos > 0 and lines:
        lines = lines[1:]  # the first line is probably half a line
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            events.append({"event": "unparsable", "raw": line[:500]})

    return {"events": events, "pos": pos + consumed, "reset": reset, "size": size}


class Handler(BaseHTTPRequestHandler):
    server_version = "pgmcp-logviewer"

    def log_message(self, fmt: str, *args) -> None:  # quieter than the default
        if os.environ.get("VIEWER_ACCESS_LOG") == "1":
            super().log_message(fmt, *args)

    def _send(self, code: int, body: bytes, ctype: str, cache: str = "no-store") -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        # Served on loopback to one reader; no cross-origin use is intended.
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code: int, payload: dict) -> None:
        self._send(code, json.dumps(payload).encode(), "application/json")

    def _static(self, name: str) -> None:
        # Only files that actually sit in static/, matched by an allow-list
        # pattern: nothing from the query string reaches the filesystem.
        if not re.fullmatch(r"[a-zA-Z0-9._-]+", name):
            return self._send(404, b"not found", "text/plain")
        path = (STATIC_DIR / name).resolve()
        if not path.is_file() or STATIC_DIR.resolve() not in path.parents:
            return self._send(404, b"not found", "text/plain")
        ctype = {
            ".html": "text/html; charset=utf-8",
            ".css": "text/css; charset=utf-8",
            ".js": "application/javascript; charset=utf-8",
            ".svg": "image/svg+xml",
        }.get(path.suffix, "application/octet-stream")
        self._send(200, path.read_bytes(), ctype)

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        url = urlparse(self.path)
        query = parse_qs(url.query)

        if url.path in ("/", "/index.html"):
            return self._static("index.html")

        if url.path == "/api/servers":
            out = []
            for key, spec in SERVERS.items():
                path = LOG_DIR / spec["file"]
                out.append({
                    "key": key,
                    "label": spec["label"],
                    "present": path.exists(),
                    "bytes": path.stat().st_size if path.exists() else 0,
                })
            return self._json(200, {"servers": out, "log_dir": str(LOG_DIR)})

        if url.path == "/api/log":
            server = (query.get("server") or ["advanced"])[0]
            try:
                pos = int((query.get("pos") or ["0"])[0])
            except ValueError:
                pos = 0
            result = read_events(server, pos)
            return self._json(400 if "error" in result else 200, result)

        if url.path.startswith("/static/"):
            return self._static(url.path[len("/static/"):])

        self._send(404, b"not found", "text/plain")


def main() -> None:
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)  # noqa: S104
    print(f"[logviewer] serving on :{PORT}, reading {LOG_DIR}", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
