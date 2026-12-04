"""Structured request/response logging for the advanced MCP server.

Two sinks, the same JSON lines in both:

  * stdout, so ``docker compose logs mcp-advanced`` shows everything;
  * a rotating file under ``MCP_LOG_DIR``, which is a mounted volume, so the
    log survives ``docker compose down``.

Every inbound request and notification goes through ``LoggingMiddleware``,
which the SDK calls before validation and dispatch. That is the only place
where *every* call is visible -- including the ones that fail schema validation
and never reach a tool function -- so it is where the log is written, rather
than in each tool.
"""

from __future__ import annotations

import json
import logging
import logging.handlers
import os
import sys
import time
import uuid
from pathlib import Path
from typing import Any

MAX_LOGGED_VALUE = 2000  # characters; keeps one huge argument out of the log

# Whether to record the response payload itself, not just its shape. On by
# default so the log viewer can show both halves of a conversation; set
# MCP_LOG_BODIES=0 if the log file size matters more than seeing the answers.
LOG_BODIES = os.environ.get("MCP_LOG_BODIES", "1") == "1"
BODY_MAX_CHARS = int(os.environ.get("MCP_LOG_BODY_MAX_CHARS", 16384))


class JsonLineFormatter(logging.Formatter):
    """Renders a record as one JSON object per line."""

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(record.created))
            + f".{int(record.msecs):03d}Z",
            "level": record.levelname.lower(),
            "server": "pg-postgis-mcp-advanced",
            "event": record.getMessage(),
        }
        extra = getattr(record, "fields", None)
        if extra:
            payload.update(extra)
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload, ensure_ascii=False, default=str)


def setup_logging() -> logging.Logger:
    level = os.environ.get("MCP_LOG_LEVEL", "INFO").upper()
    log_dir = Path(os.environ.get("MCP_LOG_DIR", "/var/log/mcp"))

    logger = logging.getLogger("mcp.audit")
    logger.setLevel(level)
    logger.propagate = False
    if logger.handlers:  # setup_logging() is idempotent
        return logger

    formatter = JsonLineFormatter()

    # stdout belongs to the protocol when the transport is stdio.
    console = sys.stderr if os.environ.get("MCP_TRANSPORT") == "stdio" else sys.stdout
    stream = logging.StreamHandler(console)
    stream.setFormatter(formatter)
    logger.addHandler(stream)

    try:
        log_dir.mkdir(parents=True, exist_ok=True)
        file_handler = logging.handlers.RotatingFileHandler(
            log_dir / "advanced.jsonl",
            maxBytes=int(os.environ.get("MCP_LOG_MAX_BYTES", 16 * 1024 * 1024)),
            backupCount=int(os.environ.get("MCP_LOG_BACKUPS", 3)),
            encoding="utf-8",
        )
        file_handler.setFormatter(formatter)
        logger.addHandler(file_handler)
    except OSError as exc:  # a read-only mount should not take the server down
        logger.warning("log_file_unavailable", extra={"fields": {"error": str(exc)}})

    return logger


def _truncate(value: Any) -> Any:
    """Keep the log readable: shorten long strings, recurse into containers."""
    if isinstance(value, str):
        return value if len(value) <= MAX_LOGGED_VALUE else value[:MAX_LOGGED_VALUE] + "...<truncated>"
    if isinstance(value, dict):
        return {k: _truncate(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_truncate(v) for v in value[:50]]
    return value


def _payload_shape(payload: dict[str, Any]) -> dict[str, Any]:
    """Row/feature counts out of a tool's own return value."""
    out: dict[str, Any] = {}
    for key in ("row_count", "count", "total", "table_count"):
        if isinstance(payload.get(key), int):
            out["row_count"] = payload[key]
            break
    if isinstance(payload.get("rows"), list):
        out.setdefault("row_count", len(payload["rows"]))
    geojson = payload.get("geojson")
    if isinstance(geojson, dict) and isinstance(geojson.get("features"), list):
        out["features"] = len(geojson["features"])
    return out


def _body(payload: Any) -> dict[str, Any]:
    """The response payload, whole if it is small and truncated if it is not.

    A tool that returns 500 rows of GeoJSON would otherwise put a megabyte in
    the log on every call, so anything over BODY_MAX_CHARS is kept as a
    truncated string with its real size alongside.
    """
    if not LOG_BODIES or payload is None:
        return {}
    try:
        text = json.dumps(payload, default=str, ensure_ascii=False)
    except (TypeError, ValueError):
        return {"body_error": "payload is not JSON-serialisable"}
    if len(text) <= BODY_MAX_CHARS:
        return {"body": payload}
    return {
        "body_preview": text[:BODY_MAX_CHARS],
        "body_truncated": True,
        "body_chars": len(text),
    }


def _response_payload(result: Any) -> Any:
    """What the client actually receives, dug out of the wrapped result.

    For a tool call that is the tool's own JSON (structuredContent, or the text
    part when a tool returned plain text). For initialize, tools/list and the
    rest it is the result object itself -- which is what makes the handshake
    readable in the viewer.
    """
    # initialize and some other methods answer with a pydantic model rather
    # than a plain dict, which is why the handshake used to log as null.
    if not isinstance(result, dict) and hasattr(result, "model_dump"):
        try:
            result = result.model_dump(mode="json", exclude_none=True)
        except Exception:  # noqa: BLE001 - logging must never break a response
            return None

    if isinstance(result, dict):
        if "structuredContent" in result:
            return result["structuredContent"]
        content = result.get("content")
        if isinstance(content, list) and len(content) == 1 and isinstance(content[0], dict):
            text = content[0].get("text")
            if isinstance(text, str):
                try:
                    return json.loads(text)
                except (TypeError, ValueError):
                    return text
        return result
    return None


def _result_shape(result: Any) -> dict[str, Any]:
    """Describe a handler result without copying a 10 000-row answer into the log.

    The middleware runs above the SDK's result wrapping, so a tool handler's
    return value arrives here as the plain dict it returned, not as a
    CallToolResult. Both shapes are handled.
    """
    shape: dict[str, Any] = {"result_type": type(result).__name__}

    if isinstance(result, dict):
        try:
            shape["bytes"] = len(json.dumps(result, default=str))
        except (TypeError, ValueError):
            pass
        if isinstance(result.get("content"), list):
            shape["content_parts"] = len(result["content"])
        if result.get("isError"):
            shape["tool_error"] = True
        if isinstance(result.get("tools"), list):
            shape["tools"] = len(result["tools"])
        # A tool call arrives here as the serialised CallToolResult, so the
        # tool's own payload is one level down under structuredContent.
        payload = result.get("structuredContent")
        shape.update(_payload_shape(payload if isinstance(payload, dict) else result))
        return shape

    structured = getattr(result, "structuredContent", None)
    if isinstance(structured, dict):
        for key in ("row_count", "count", "total"):
            if isinstance(structured.get(key), int):
                shape["row_count"] = structured[key]
                break
        if "rows" in structured and isinstance(structured["rows"], list):
            shape.setdefault("row_count", len(structured["rows"]))
    content = getattr(result, "content", None)
    if isinstance(content, list):
        shape["content_parts"] = len(content)
        shape["bytes"] = sum(len(getattr(part, "text", "") or "") for part in content)
    if getattr(result, "isError", False):
        shape["tool_error"] = True
    tools = getattr(result, "tools", None)
    if isinstance(tools, list):
        shape["tools"] = len(tools)
    return shape


class LoggingMiddleware:
    """`ServerMiddleware`: logs every inbound request and notification.

    Sits above validation and dispatch, so a malformed ``tools/call`` is logged
    too. Failures arrive here as exceptions; they are logged and re-raised
    unchanged, so the client still gets the SDK's own error response.
    """

    def __init__(self, logger: logging.Logger) -> None:
        self._log = logger

    async def __call__(self, ctx: Any, call_next: Any) -> Any:
        started = time.perf_counter()
        is_notification = ctx.request_id is None
        call_id = uuid.uuid4().hex[:12]

        fields: dict[str, Any] = {
            "call_id": call_id,
            "method": ctx.method,
            "request_id": None if is_notification else str(ctx.request_id),
            "kind": "notification" if is_notification else "request",
            "protocol_version": getattr(ctx, "protocol_version", None),
        }
        params = ctx.params if isinstance(ctx.params, dict) else None
        if params:
            if ctx.method == "tools/call":
                fields["tool"] = params.get("name")
                fields["arguments"] = _truncate(params.get("arguments") or {})
            else:
                fields["params"] = _truncate(params)

        self._log.info("request", extra={"fields": fields})

        try:
            result = await call_next(ctx)
        except Exception as exc:
            self._log.error(
                "response",
                extra={
                    "fields": {
                        **fields,
                        "status": "error",
                        "duration_ms": round((time.perf_counter() - started) * 1000, 1),
                        "error_type": type(exc).__name__,
                        "error": str(exc)[:MAX_LOGGED_VALUE],
                    }
                },
            )
            raise

        self._log.info(
            "response",
            extra={
                "fields": {
                    **fields,
                    "status": "ok",
                    "duration_ms": round((time.perf_counter() - started) * 1000, 1),
                    **_result_shape(result),
                    **_body(_response_payload(result)),
                }
            },
        )
        return result
