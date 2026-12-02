"""Database access for the advanced MCP server.

One async connection pool for the whole process, opened in the server's
lifespan. Every query is parameterised -- no value from a client is ever
concatenated into SQL. The role the pool connects as is read-only
(``default_transaction_read_only`` is set on it in the schema), so a mistake
here cannot write.
"""

from __future__ import annotations

import os
from typing import Any, Iterable

import psycopg
from mcp.server.mcpserver.exceptions import ToolError
from psycopg import sql
from psycopg.rows import dict_row
from psycopg_pool import AsyncConnectionPool

SRID_LV95 = 2056
SRID_WGS84 = 4326


def conninfo() -> str:
    host = os.environ.get("PGHOST", "db")
    port = os.environ.get("PGPORT", "5432")
    db = os.environ.get("PGDATABASE", "geodata")
    user = os.environ["PGUSER"]
    password = os.environ["PGPASSWORD"]
    appname = os.environ.get("PGAPPNAME", "pg-postgis-mcp-advanced")
    return (
        f"host={host} port={port} dbname={db} user={user} password={password} "
        f"application_name={appname} connect_timeout=10"
    )


def make_pool() -> AsyncConnectionPool:
    return AsyncConnectionPool(
        conninfo(),
        min_size=int(os.environ.get("MCP_POOL_MIN", 1)),
        max_size=int(os.environ.get("MCP_POOL_MAX", 8)),
        timeout=float(os.environ.get("MCP_POOL_TIMEOUT", 10)),
        max_idle=300,
        kwargs={"row_factory": dict_row},
        open=False,
        name="mcp-advanced",
    )


async def fetch(pool: AsyncConnectionPool, query: str | sql.Composed,
                params: Iterable[Any] | dict[str, Any] | None = None) -> list[dict[str, Any]]:
    """Run one SELECT and return its rows as dicts.

    A database error is re-raised as ToolError so the client gets the actual
    message (statement timeout, bad cast, ...) instead of the SDK's opaque
    "Error executing tool". The full traceback still reaches the log.
    """
    try:
        async with pool.connection() as conn:
            async with conn.cursor() as cur:
                await cur.execute(query, params)
                if cur.description is None:
                    return []
                return await cur.fetchall()
    except psycopg.Error as exc:
        raise ToolError(f"Database error: {_message(exc)}") from exc


def _message(exc: psycopg.Error) -> str:
    diag = getattr(exc, "diag", None)
    parts = [str(exc).strip()]
    if diag is not None and diag.message_hint:
        parts.append(f"hint: {diag.message_hint}")
    return " ".join(p for p in parts if p)[:800]


async def fetch_one(pool: AsyncConnectionPool, query: str | sql.Composed,
                    params: Iterable[Any] | dict[str, Any] | None = None) -> dict[str, Any] | None:
    rows = await fetch(pool, query, params)
    return rows[0] if rows else None
