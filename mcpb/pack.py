#!/usr/bin/env python3
"""Validate each manifest and pack it into a .mcpb bundle.

A .mcpb is a zip with manifest.json at its root. The validation here mirrors
the schema Claude Desktop actually enforces (zod *strict* objects, so an
unknown key is a hard failure, not a warning) — catching a typo here beats
finding out from a silent install failure after a drag-and-drop.
"""
from __future__ import annotations

import json
import pathlib
import stat
import sys
import zipfile

HERE = pathlib.Path(__file__).parent
DIST = HERE.parent / "dist"

MANIFEST_VERSIONS = {"0.1", "0.2", "0.3", "0.4"}
SERVER_TYPES = {"python", "node", "binary"}
PLATFORMS = {"darwin", "win32", "linux"}
USER_CONFIG_TYPES = {"string", "number", "boolean", "directory", "file"}

TOP_KEYS = {
    "$schema", "dxt_version", "manifest_version", "name", "display_name", "version",
    "description", "long_description", "author", "repository", "homepage",
    "documentation", "support", "icon", "screenshots", "server", "tools",
    "tools_generated", "prompts", "prompts_generated", "keywords", "license",
    "compatibility", "user_config",
}
REQUIRED = {"name", "version", "description", "author", "server"}


def fail(errors: list[str], msg: str) -> None:
    errors.append(msg)


def validate(m: dict) -> list[str]:
    e: list[str] = []
    unknown = set(m) - TOP_KEYS
    if unknown:
        fail(e, f"unknown top-level key(s): {sorted(unknown)} (the schema is strict)")
    for k in sorted(REQUIRED - set(m)):
        fail(e, f"missing required key: {k}")
    if not (m.get("manifest_version") or m.get("dxt_version")):
        fail(e, "one of manifest_version / dxt_version is required")
    if m.get("manifest_version") and m["manifest_version"] not in MANIFEST_VERSIONS:
        fail(e, f"manifest_version {m['manifest_version']!r} not in {sorted(MANIFEST_VERSIONS)}")

    author = m.get("author")
    if not isinstance(author, dict) or "name" not in author:
        fail(e, "author must be an object with a name")
    elif set(author) - {"name", "email", "url"}:
        fail(e, f"unknown author key(s): {sorted(set(author) - {'name','email','url'})}")

    srv = m.get("server")
    if not isinstance(srv, dict):
        fail(e, "server must be an object")
    else:
        if set(srv) - {"type", "entry_point", "mcp_config"}:
            fail(e, f"unknown server key(s): {sorted(set(srv) - {'type','entry_point','mcp_config'})}")
        if srv.get("type") not in SERVER_TYPES:
            fail(e, f"server.type must be one of {sorted(SERVER_TYPES)}")
        if not isinstance(srv.get("entry_point"), str):
            fail(e, "server.entry_point is required and must be a string")
        cfg = srv.get("mcp_config")
        if not isinstance(cfg, dict):
            fail(e, "server.mcp_config must be an object")
        else:
            allowed = {"command", "args", "env", "platform_overrides"}
            if set(cfg) - allowed:
                fail(e, f"unknown mcp_config key(s): {sorted(set(cfg) - allowed)}")
            if not isinstance(cfg.get("command"), str):
                fail(e, "mcp_config.command is required and must be a string")
            if "env" in cfg and not all(isinstance(v, str) for v in cfg["env"].values()):
                fail(e, "mcp_config.env values must all be strings")

    for t in m.get("tools", []):
        if set(t) - {"name", "description"}:
            fail(e, f"unknown tool key(s) on {t.get('name')!r}")

    comp = m.get("compatibility", {})
    if set(comp) - {"claude_desktop", "platforms", "runtimes"}:
        fail(e, "unknown compatibility key(s)")
    for p in comp.get("platforms", []):
        if p not in PLATFORMS:
            fail(e, f"compatibility.platforms has {p!r}, expected one of {sorted(PLATFORMS)}")

    for key, spec in (m.get("user_config") or {}).items():
        allowed = {"type", "title", "description", "required", "default",
                   "multiple", "sensitive", "min", "max"}
        if set(spec) - allowed:
            fail(e, f"user_config.{key}: unknown key(s) {sorted(set(spec) - allowed)}")
        for req in ("type", "title", "description"):
            if req not in spec:
                fail(e, f"user_config.{key}: missing required {req}")
        if spec.get("type") not in USER_CONFIG_TYPES:
            fail(e, f"user_config.{key}: type must be one of {sorted(USER_CONFIG_TYPES)}")
    return e


def pack(manifest_path: pathlib.Path) -> pathlib.Path:
    manifest = json.loads(manifest_path.read_text())
    errors = validate(manifest)
    if errors:
        print(f"  ✗ {manifest_path.name}", file=sys.stderr)
        for err in errors:
            print(f"      {err}", file=sys.stderr)
        raise SystemExit(1)

    # Everything the manifest points at must actually be in the bundle.
    extras: list[tuple[pathlib.Path, str, bool]] = []
    entry = manifest["server"]["entry_point"]
    entry_src = HERE / entry
    if not entry_src.is_file():
        raise SystemExit(f"entry_point {entry} does not exist at {entry_src}")
    extras.append((entry_src, entry, True))
    if manifest.get("icon"):
        icon_src = HERE / manifest["icon"]
        if not icon_src.is_file():
            raise SystemExit(f"icon {manifest['icon']} not found")
        extras.append((icon_src, manifest["icon"], False))

    DIST.mkdir(exist_ok=True)
    out = DIST / f"{manifest['name']}.mcpb"
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        mi = zipfile.ZipInfo("manifest.json", date_time=(2026, 1, 1, 0, 0, 0))
        mi.compress_type = zipfile.ZIP_DEFLATED
        mi.external_attr = (stat.S_IFREG | 0o644) << 16
        z.writestr(mi, json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
        for src, arc, executable in extras:
            info = zipfile.ZipInfo(arc, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            # The launcher has to come out of the zip executable, or Claude
            # Desktop cannot spawn it.
            mode = 0o755 if executable else 0o644
            info.external_attr = (stat.S_IFREG | mode) << 16
            z.writestr(info, src.read_bytes())

    size = out.stat().st_size
    print(f"  ✓ {out.relative_to(HERE.parent)}  ({size:,} bytes, "
          f"{len(manifest.get('tools', []))} tools)")
    return out


def main() -> int:
    manifests = sorted(HERE.glob("manifest.*.json"))
    if not manifests:
        raise SystemExit("no manifest.*.json found")
    for m in manifests:
        pack(m)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
