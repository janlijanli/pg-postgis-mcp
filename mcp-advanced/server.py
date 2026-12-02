#!/usr/bin/env python3
"""pg-postgis-mcp -- advanced MCP server.

Built on the official MCP Python SDK (``mcp`` 2.x, where ``FastMCP`` is called
``MCPServer``). Served over streamable HTTP, which is the transport a
containerised server can actually expose; stdio is available too for the
``docker compose exec`` pattern (``MCP_TRANSPORT=stdio``).

The tools are deliberately geospatial rather than generic SQL wrappers: bbox
and radius search, nearest neighbour, buffer-and-intersect, reverse geocoding
of a coordinate to its administrative units, aggregation per administrative
unit, and GeoJSON output. Plus ``describe_schema``, so a model can discover the
data model instead of guessing at it.

Everything is parameterised, the database role is read-only, and every request
is logged by LoggingMiddleware (see logging_setup.py).
"""

from __future__ import annotations

import os
import re
from contextlib import asynccontextmanager
from dataclasses import dataclass
from typing import Annotated, Any, Literal

from mcp.server.mcpserver import Context, MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from mcp.server.transport_security import TransportSecuritySettings
from mcp.types import ToolAnnotations
from pydantic import Field
from psycopg_pool import AsyncConnectionPool

import db
from logging_setup import LoggingMiddleware, setup_logging

logger = setup_logging()

MAX_ROWS = int(os.environ.get("MCP_MAX_ROWS", 500))
ALLOW_RAW_SQL = os.environ.get("MCP_ALLOW_RAW_SQL", "1") == "1"

# Layers a client may name. Mapping the name to a relation here means no
# identifier ever comes from the client; an unknown name is a tool error.
LAYERS: dict[str, tuple[str, str]] = {
    # name: (relation, id column)
    "gebaeude": ("api.gebaeude", "egid"),
    "adresse": ("api.adresse", "egaid"),
    "gemeinde": ("api.gemeinde", "bfs_nummer"),
    "bezirk": ("api.bezirk", "bezirksnummer"),
    "kanton": ("api.kanton", "kantonsnummer"),
    "plz": ("api.plz", "zip_id"),
}
ADMIN_LEVELS: dict[str, tuple[str, str, str]] = {
    # level: (relation, key column, label column)
    "gemeinde": ("api.gemeinde", "bfs_nummer", "name"),
    "bezirk": ("api.bezirk", "bezirksnummer", "name"),
    "kanton": ("api.kanton", "kantonsnummer", "name"),
}

LayerName = Literal["gebaeude", "adresse", "gemeinde", "bezirk", "kanton", "plz"]
AdminLevel = Literal["gemeinde", "bezirk", "kanton"]


# --------------------------------------------------------------------- lifespan
@dataclass
class AppContext:
    pool: AsyncConnectionPool


@asynccontextmanager
async def lifespan(_server: MCPServer):
    pool = db.make_pool()
    await pool.open(wait=True, timeout=30)
    row = await db.fetch_one(pool, "SELECT postgis_lib_version() AS v, current_user AS u")
    logger.info(
        "db_connected",
        extra={"fields": {"postgis": row and row["v"], "role": row and row["u"],
                          "host": os.environ.get("PGHOST", "db")}},
    )
    try:
        yield AppContext(pool=pool)
    finally:
        await pool.close()
        logger.info("db_pool_closed")


server = MCPServer(
    name="pg-postgis-mcp-advanced",
    title="Swiss PostGIS playground (advanced)",
    version="0.1.0",
    instructions=(
        "Swiss open geodata in PostGIS, in EPSG:2056 (LV95): the federal register of "
        "buildings and dwellings (GWR), administrative boundaries (swissBOUNDARIES3D) "
        "and postcode perimeters.\n\n"
        "Start with describe_schema to see the data model and list_datasets to see which "
        "cantons are loaded and how current the data is -- only the cantons named there "
        "contain buildings. Coordinates are accepted and returned as WGS84 "
        "longitude/latitude unless a tool says otherwise; distances are always metres, "
        "measured in LV95, so they are true ground distances. All geometry output is "
        "GeoJSON."
    ),
    lifespan=lifespan,
    middleware=[LoggingMiddleware(logger)],
)

READ_ONLY = ToolAnnotations(readOnlyHint=True, destructiveHint=False, idempotentHint=True,
                            openWorldHint=False)


def pool_of(ctx: Context) -> AsyncConnectionPool:
    return ctx.request_context.lifespan_context.pool


def clamp(n: int | None, default: int) -> int:
    if n is None:
        return default
    return max(1, min(int(n), MAX_ROWS))


def layer(name: str) -> tuple[str, str]:
    try:
        return LAYERS[name]
    except KeyError:
        raise ToolError(f"Unknown layer {name!r}. Available: {', '.join(sorted(LAYERS))}.")


# ----------------------------------------------------------------------- tools
@server.tool(
    name="describe_schema",
    title="Describe the data model",
    description=(
        "The data model: schemas, tables, columns with their types and comments, "
        "foreign keys and geometry columns. Use this before writing a query so that "
        "column names and code-list tables do not have to be guessed. Pass a schema or "
        "table name to narrow it down."
    ),
    annotations=READ_ONLY,
)
async def describe_schema(
    ctx: Context,
    schema: Annotated[str | None, Field(
        default=None,
        description="Restrict to one schema: code, au, pa, gwr, meta or api. Omit for all.")] = None,
    table: Annotated[str | None, Field(
        default=None,
        description="Restrict to one table or view name, e.g. gebaeude.")] = None,
    include_columns: Annotated[bool, Field(
        default=True, description="Include the column list. Set false for an overview.")] = True,
) -> dict[str, Any]:
    pool = pool_of(ctx)
    tables = await db.fetch(
        pool,
        """
        SELECT c.table_schema AS schema, c.table_name AS name, c.table_type AS kind,
               obj_description(format('%%I.%%I', c.table_schema, c.table_name)::regclass, 'pg_class')
                   AS comment,
               (SELECT count(*) FROM information_schema.columns k
                 WHERE k.table_schema = c.table_schema AND k.table_name = c.table_name) AS columns
          FROM information_schema.tables c
         WHERE c.table_schema = ANY (ARRAY['code','au','pa','gwr','meta','api'])
           AND (%(schema)s::text IS NULL OR c.table_schema = %(schema)s::text)
           AND (%(table)s::text  IS NULL OR c.table_name  = %(table)s::text)
         ORDER BY CASE c.table_schema WHEN 'api' THEN 0 WHEN 'gwr' THEN 1 WHEN 'au' THEN 2
                                      WHEN 'pa' THEN 3 WHEN 'code' THEN 4 ELSE 5 END,
                  c.table_name
        """,
        {"schema": schema, "table": table},
    )
    if not tables:
        raise ToolError("No table matches that schema/table filter. Call describe_schema with no "
                        "arguments to see what exists.")

    result: dict[str, Any] = {"tables": tables, "table_count": len(tables)}

    if include_columns:
        result["columns"] = await db.fetch(
            pool,
            """
            SELECT c.table_schema AS schema, c.table_name AS "table", c.ordinal_position AS pos,
                   c.column_name AS column,
                   CASE WHEN c.udt_name = 'geometry'
                        THEN format('geometry(%%s,%%s)', g.type, g.srid)
                        ELSE c.data_type END AS type,
                   c.is_nullable = 'YES' AS nullable,
                   col_description(format('%%I.%%I', c.table_schema, c.table_name)::regclass,
                                   c.ordinal_position) AS comment
              FROM information_schema.columns c
              LEFT JOIN public.geometry_columns g
                     ON g.f_table_schema = c.table_schema
                    AND g.f_table_name   = c.table_name
                    AND g.f_geometry_column = c.column_name
             WHERE c.table_schema = ANY (ARRAY['code','au','pa','gwr','meta','api'])
               AND (%(schema)s::text IS NULL OR c.table_schema = %(schema)s::text)
               AND (%(table)s::text  IS NULL OR c.table_name  = %(table)s::text)
             ORDER BY c.table_schema, c.table_name, c.ordinal_position
            """,
            {"schema": schema, "table": table},
        )

    result["foreign_keys"] = await db.fetch(
        pool,
        """
        SELECT con.conrelid::regclass::text  AS "from",
               con.confrelid::regclass::text AS "to",
               pg_get_constraintdef(con.oid) AS definition
          FROM pg_constraint con
          JOIN pg_class rel ON rel.oid = con.conrelid
          JOIN pg_namespace ns ON ns.oid = rel.relnamespace
         WHERE con.contype = 'f'
           AND ns.nspname = ANY (ARRAY['au','pa','gwr','code'])
           AND (%(schema)s::text IS NULL OR ns.nspname = %(schema)s::text)
           AND (%(table)s::text  IS NULL OR rel.relname = %(table)s::text)
         ORDER BY 1, 2
        """,
        {"schema": schema, "table": table},
    )
    result["hint"] = ("Query the api.* views: they already resolve code values to German labels "
                      "and carry the municipality and canton on each row.")
    return result


@server.tool(
    name="list_datasets",
    title="Loaded datasets, licences and currency",
    description=("Which datasets are loaded, from which publisher, under which licence, which "
                 "edition, when they were fetched, and how many rows landed. Check this before "
                 "answering a question about coverage -- buildings exist only for the cantons "
                 "listed here."),
    annotations=READ_ONLY,
)
async def list_datasets(ctx: Context) -> dict[str, Any]:
    pool = pool_of(ctx)
    datasets = await db.fetch(pool, "SELECT * FROM api.datensatz ORDER BY name")
    counts = await db.fetch_one(
        pool,
        """
        SELECT (SELECT count(*) FROM gwr.gebaeude) AS gebaeude,
               (SELECT count(*) FROM gwr.eingang)  AS adressen,
               (SELECT count(*) FROM gwr.wohnung)  AS wohnungen,
               (SELECT count(*) FROM au.gemeinde)  AS gemeinden,
               (SELECT count(*) FROM pa.plz_perimeter) AS plz_perimeter,
               (SELECT json_agg(DISTINCT kanton_kuerzel) FROM gwr.gebaeude
                 WHERE kanton_kuerzel IS NOT NULL) AS kantone_mit_gebaeuden
        """,
    )
    return {"datasets": datasets, "row_count": len(datasets), "counts": counts}


@server.tool(
    name="search_address",
    title="Search for an address",
    description=("Fuzzy address search over the building register. Matches on street name, house "
                 "number, postcode and locality, tolerating typos and missing accents "
                 "(trigram similarity). Returns the matching building entrances with their "
                 "EGID, coordinates and the building's basic attributes."),
    annotations=READ_ONLY,
)
async def search_address(
    ctx: Context,
    query: Annotated[str, Field(
        description='Free text, e.g. "Rheinsprung 2 Basel", "Steinenvorstadt" or "4051".',
        min_length=2, max_length=160)],
    canton: Annotated[str | None, Field(
        default=None, description="Optional two-letter canton abbreviation, e.g. BS.",
        max_length=2)] = None,
    limit: Annotated[int | None, Field(default=20, ge=1, le=MAX_ROWS)] = 20,
    geojson: Annotated[bool, Field(
        default=False, description="Also return a GeoJSON FeatureCollection of the hits.")] = False,
) -> dict[str, Any]:
    pool = pool_of(ctx)
    rows = await db.fetch(
        pool,
        """
        WITH q AS (SELECT lower(public.immutable_unaccent(%(query)s::text)) AS needle)
        SELECT a.egaid, a.egid, a.adresse, a.strasse, a.hausnummer, a.plz4, a.plz_ortschaft,
               a.gemeinde, a.kanton_kuerzel, a.gebaeude_status, a.gebaeude_kategorie,
               a.baujahr, a.anz_wohnungen,
               round(a.lon::numeric, 6)::float8 AS lon, round(a.lat::numeric, 6)::float8 AS lat,
               round(similarity(lower(public.immutable_unaccent(a.adresse)), q.needle)::numeric, 3)::float8
                   AS score,
               CASE WHEN %(geojson)s::boolean THEN ST_AsGeoJSON(ST_Transform(a.geom, 4326), 6)::json END
                   AS geometry
          FROM api.adresse a, q
         WHERE (%(canton)s::text IS NULL OR a.kanton_kuerzel = upper(%(canton)s::text))
           AND (lower(public.immutable_unaccent(a.adresse)) LIKE '%%' || q.needle || '%%'
                OR lower(public.immutable_unaccent(a.adresse)) %% q.needle)
         ORDER BY lower(public.immutable_unaccent(a.adresse)) LIKE '%%' || q.needle || '%%' DESC,
                  score DESC, a.strasse, a.hausnummer
         LIMIT %(limit)s::int
        """,
        {"query": query, "canton": canton, "limit": clamp(limit, 20), "geojson": geojson},
    )
    out: dict[str, Any] = {"rows": [_strip_geom(r) for r in rows], "row_count": len(rows),
                           "query": query}
    if geojson:
        out["geojson"] = _feature_collection(rows, id_field="egaid")
    if not rows:
        out["hint"] = ("No match. Only the cantons listed by list_datasets hold buildings; "
                       "try a shorter query or just the street name.")
    return out


@server.tool(
    name="buildings_near",
    title="Buildings near a point (nearest neighbour)",
    description=("Buildings within a radius of a point, nearest first. True k-nearest-neighbour "
                 "search using the PostGIS distance operator against the spatial index, so it "
                 "stays fast with a large radius. Distances are metres on the ground (computed "
                 "in LV95). Optional filters on building category, construction year and "
                 "heating energy source."),
    annotations=READ_ONLY,
)
async def buildings_near(
    ctx: Context,
    lon: Annotated[float, Field(description="WGS84 longitude, e.g. 7.5886", ge=5.0, le=11.0)],
    lat: Annotated[float, Field(description="WGS84 latitude, e.g. 47.5596", ge=45.5, le=48.0)],
    radius_m: Annotated[float, Field(default=250, gt=0, le=20000,
                                     description="Search radius in metres.")] = 250,
    limit: Annotated[int | None, Field(default=25, ge=1, le=MAX_ROWS)] = 25,
    kategorie: Annotated[str | None, Field(
        default=None,
        description="Substring of the building category label, e.g. 'Wohnnutzung'.")] = None,
    baujahr_von: Annotated[int | None, Field(default=None, ge=500, le=2100)] = None,
    baujahr_bis: Annotated[int | None, Field(default=None, ge=500, le=2100)] = None,
    energietraeger: Annotated[str | None, Field(
        default=None,
        description="Substring of the heating energy source, e.g. 'Heizoel', 'Gas', 'Fernwaerme'. "
                    "Matches the primary heating installation.")] = None,
    geojson: Annotated[bool, Field(default=False)] = False,
) -> dict[str, Any]:
    pool = pool_of(ctx)
    rows = await db.fetch(
        pool,
        """
        WITH p AS (
            SELECT ST_Transform(ST_SetSRID(ST_MakePoint(%(lon)s::double precision, %(lat)s::double precision), 4326), 2056) AS geom
        )
        SELECT g.egid, g.gemeinde, g.kanton_kuerzel, g.status, g.kategorie, g.klasse,
               g.baujahr, g.bauperiode, g.anz_geschosse, g.anz_wohnungen,
               g.grundflaeche_m2, g.volumen_m3,
               round(ST_Distance(g.geom, p.geom)::numeric, 1)::float8 AS distanz_m,
               round(degrees(ST_Azimuth(p.geom, g.geom))::numeric, 0)::float8 AS richtung_grad,
               (SELECT string_agg(DISTINCT h.energietraeger, ', ')
                  FROM api.gebaeude_waerme h
                 WHERE h.egid = g.egid AND h.zweck = 'heizung') AS heizung,
               round(g.lon::numeric, 6)::float8 AS lon, round(g.lat::numeric, 6)::float8 AS lat,
               CASE WHEN %(geojson)s::boolean THEN ST_AsGeoJSON(ST_Transform(g.geom, 4326), 6)::json END
                   AS geometry
          FROM api.gebaeude g, p
         WHERE g.geom IS NOT NULL
           AND ST_DWithin(g.geom, p.geom, %(radius)s::double precision)
           AND (%(kategorie)s::text IS NULL OR g.kategorie ILIKE '%%' || %(kategorie)s::text || '%%')
           AND (%(von)s::int IS NULL OR g.baujahr >= %(von)s::int)
           AND (%(bis)s::int IS NULL OR g.baujahr <= %(bis)s::int)
           AND (%(et)s::text IS NULL OR EXISTS (
                   SELECT 1 FROM api.gebaeude_waerme h
                    WHERE h.egid = g.egid AND h.zweck = 'heizung'
                      AND h.energietraeger ILIKE '%%' || %(et)s::text || '%%'))
         ORDER BY g.geom <-> p.geom
         LIMIT %(limit)s::int
        """,
        {"lon": lon, "lat": lat, "radius": radius_m, "limit": clamp(limit, 25),
         "kategorie": kategorie, "von": baujahr_von, "bis": baujahr_bis,
         "et": energietraeger, "geojson": geojson},
    )
    out: dict[str, Any] = {
        "rows": [_strip_geom(r) for r in rows],
        "row_count": len(rows),
        "centre": {"lon": lon, "lat": lat},
        "radius_m": radius_m,
    }
    if geojson:
        out["geojson"] = _feature_collection(rows, id_field="egid")
    return out


@server.tool(
    name="features_in_bbox",
    title="Features in a bounding box",
    description=("Everything from one layer inside a WGS84 bounding box. Layers: gebaeude "
                 "(buildings), adresse (addresses), gemeinde, bezirk, kanton, plz. Returns "
                 "GeoJSON, clipped to the box for polygon layers so the response stays small."),
    annotations=READ_ONLY,
)
async def features_in_bbox(
    ctx: Context,
    layer_name: Annotated[LayerName, Field(description="Which layer to read.")],
    min_lon: Annotated[float, Field(ge=5.0, le=11.0)],
    min_lat: Annotated[float, Field(ge=45.5, le=48.0)],
    max_lon: Annotated[float, Field(ge=5.0, le=11.0)],
    max_lat: Annotated[float, Field(ge=45.5, le=48.0)],
    limit: Annotated[int | None, Field(default=200, ge=1, le=MAX_ROWS)] = 200,
    clip: Annotated[bool, Field(
        default=True,
        description="Clip polygon geometries to the box instead of returning whole cantons.")] = True,
) -> dict[str, Any]:
    if min_lon >= max_lon or min_lat >= max_lat:
        raise ToolError("Empty bounding box: min_lon/min_lat must be smaller than max_lon/max_lat.")
    relation, id_col = layer(layer_name)
    pool = pool_of(ctx)

    # relation and id_col come from LAYERS, never from the client, so the only
    # interpolation here is of values we control.
    query = f"""
        WITH box AS (
            SELECT ST_Transform(ST_MakeEnvelope(%(min_lon)s::double precision, %(min_lat)s::double precision,
                                                %(max_lon)s::double precision, %(max_lat)s::double precision, 4326), 2056) AS geom
        )
        SELECT t.{id_col}::text AS id,
               to_jsonb(t) - 'geom' AS properties,
               ST_AsGeoJSON(ST_Transform(
                   CASE WHEN %(clip)s::boolean THEN ST_Intersection(t.geom, box.geom) ELSE t.geom END,
                   4326), 6)::json AS geometry
          FROM {relation} t, box
         WHERE t.geom IS NOT NULL
           AND t.geom && box.geom
           AND ST_Intersects(t.geom, box.geom)
         ORDER BY t.{id_col}
         LIMIT %(limit)s::int
    """
    rows = await db.fetch(
        pool,
        query,
        {"min_lon": min_lon, "min_lat": min_lat, "max_lon": max_lon, "max_lat": max_lat,
         "limit": clamp(limit, 200), "clip": clip},
    )
    total = await db.fetch_one(
        pool,
        f"""
        WITH box AS (
            SELECT ST_Transform(ST_MakeEnvelope(%(min_lon)s::double precision, %(min_lat)s::double precision,
                                                %(max_lon)s::double precision, %(max_lat)s::double precision, 4326), 2056) AS geom
        )
        SELECT count(*) AS n FROM {relation} t, box
         WHERE t.geom IS NOT NULL AND t.geom && box.geom AND ST_Intersects(t.geom, box.geom)
        """,
        {"min_lon": min_lon, "min_lat": min_lat, "max_lon": max_lon, "max_lat": max_lat},
    )
    return {
        "layer": layer_name,
        "row_count": len(rows),
        "total_in_bbox": total["n"] if total else None,
        "truncated": bool(total and total["n"] > len(rows)),
        "geojson": {
            "type": "FeatureCollection",
            "features": [
                {"type": "Feature", "id": r["id"], "properties": r["properties"],
                 "geometry": r["geometry"]}
                for r in rows
            ],
        },
    }


@server.tool(
    name="buffer_intersect",
    title="Buffer a point and intersect a layer",
    description=("Buffers a point by a distance in metres and reports which features of a layer "
                 "the buffer touches, with the overlap area and share for polygon layers. The "
                 "classic 'what is within X metres of here' analysis, done in LV95 so metres "
                 "are metres."),
    annotations=READ_ONLY,
)
async def buffer_intersect(
    ctx: Context,
    lon: Annotated[float, Field(ge=5.0, le=11.0)],
    lat: Annotated[float, Field(ge=45.5, le=48.0)],
    buffer_m: Annotated[float, Field(gt=0, le=20000, description="Buffer radius in metres.")],
    layer_name: Annotated[LayerName, Field(default="gemeinde")] = "gemeinde",
    limit: Annotated[int | None, Field(default=50, ge=1, le=MAX_ROWS)] = 50,
    geojson: Annotated[bool, Field(
        default=False, description="Return the buffer itself as GeoJSON as well.")] = False,
) -> dict[str, Any]:
    relation, id_col = layer(layer_name)
    pool = pool_of(ctx)
    rows = await db.fetch(
        pool,
        f"""
        WITH buf AS (
            SELECT ST_Buffer(
                     ST_Transform(ST_SetSRID(ST_MakePoint(%(lon)s::double precision, %(lat)s::double precision), 4326), 2056),
                     %(buffer)s::double precision) AS geom
        )
        SELECT t.{id_col}::text AS id,
               to_jsonb(t) - 'geom' AS properties,
               round(ST_Distance(t.geom, ST_Centroid(buf.geom))::numeric, 1)::float8 AS distanz_m,
               CASE WHEN ST_Dimension(t.geom) = 2
                    THEN round((ST_Area(ST_Intersection(t.geom, buf.geom)) / 10000.0)::numeric, 3)::float8
               END AS ueberschneidung_ha,
               CASE WHEN ST_Dimension(t.geom) = 2 AND ST_Area(buf.geom) > 0
                    THEN round((100 * ST_Area(ST_Intersection(t.geom, buf.geom))
                                    / ST_Area(buf.geom))::numeric, 2)::float8
               END AS anteil_puffer_prozent
          FROM {relation} t, buf
         WHERE t.geom IS NOT NULL AND t.geom && buf.geom AND ST_Intersects(t.geom, buf.geom)
         ORDER BY ueberschneidung_ha DESC NULLS LAST, distanz_m
         LIMIT %(limit)s::int
        """,
        {"lon": lon, "lat": lat, "buffer": buffer_m, "limit": clamp(limit, 50)},
    )
    out: dict[str, Any] = {
        "layer": layer_name, "rows": rows, "row_count": len(rows),
        "centre": {"lon": lon, "lat": lat}, "buffer_m": buffer_m,
    }
    if geojson:
        buf = await db.fetch_one(
            pool,
            """
            SELECT ST_AsGeoJSON(ST_Transform(ST_Buffer(
                     ST_Transform(ST_SetSRID(ST_MakePoint(%(lon)s::double precision, %(lat)s::double precision), 4326), 2056),
                     %(buffer)s::double precision), 4326), 6)::json AS geometry
            """,
            {"lon": lon, "lat": lat, "buffer": buffer_m},
        )
        out["buffer_geojson"] = buf["geometry"] if buf else None
    return out


@server.tool(
    name="locate_point",
    title="Which administrative units contain a point",
    description=("Reverse geocoding by containment: given a coordinate, returns the municipality, "
                 "district, canton and postcode perimeter it falls in, plus the nearest address. "
                 "Useful for turning a coordinate from somewhere else into Swiss administrative "
                 "context."),
    annotations=READ_ONLY,
)
async def locate_point(
    ctx: Context,
    lon: Annotated[float, Field(ge=5.0, le=11.0)],
    lat: Annotated[float, Field(ge=45.5, le=48.0)],
) -> dict[str, Any]:
    pool = pool_of(ctx)
    row = await db.fetch_one(
        pool,
        """
        WITH p AS (
            SELECT ST_Transform(ST_SetSRID(ST_MakePoint(%(lon)s::double precision, %(lat)s::double precision), 4326), 2056) AS geom
        )
        SELECT
          (SELECT to_jsonb(x) - 'geom' FROM (
             SELECT m.bfs_nummer, m.name, m.bezirk_name, m.kanton_kuerzel, m.kanton_name,
                    m.einwohnerzahl, m.gem_flaeche_ha, m.geom
               FROM api.gemeinde m, p
              WHERE m.objektart = 'Gemeindegebiet' AND ST_Contains(m.geom, p.geom) LIMIT 1) x)
            AS gemeinde,
          (SELECT to_jsonb(x) - 'geom' FROM (
             SELECT k.kantonsnummer, k.kuerzel, k.name, k.einwohnerzahl, k.geom
               FROM api.kanton k, p WHERE ST_Contains(k.geom, p.geom) LIMIT 1) x) AS kanton,
          (SELECT to_jsonb(x) - 'geom' FROM (
             SELECT z.plz4, z.plz6, z.ortschaft, z.geom
               FROM api.plz z, p WHERE ST_Contains(z.geom, p.geom) LIMIT 1) x) AS plz,
          (SELECT to_jsonb(x) FROM (
             SELECT a.egaid, a.egid, a.adresse,
                    round(ST_Distance(a.geom, p.geom)::numeric, 1)::float8 AS distanz_m
               FROM api.adresse a, p
              WHERE a.geom IS NOT NULL
              ORDER BY a.geom <-> p.geom LIMIT 1) x) AS naechste_adresse,
          (SELECT json_build_object('e', round(ST_X(p.geom)::numeric, 2)::float8,
                                    'n', round(ST_Y(p.geom)::numeric, 2)::float8) FROM p) AS lv95
        """,
        {"lon": lon, "lat": lat},
    )
    result = dict(row or {})
    result["input"] = {"lon": lon, "lat": lat}
    if not result.get("gemeinde"):
        result["hint"] = "That coordinate is outside Switzerland, or outside the loaded boundaries."
    return result


@server.tool(
    name="aggregate_by_admin_unit",
    title="Aggregate buildings and dwellings per administrative unit",
    description=("Building and dwelling statistics grouped by municipality, district or canton: "
                 "counts, dwellings, mean construction year, floor area, and density per square "
                 "kilometre. Optional filters restrict which buildings are counted. This is the "
                 "tool to use for 'how many ... per ...' questions."),
    annotations=READ_ONLY,
)
async def aggregate_by_admin_unit(
    ctx: Context,
    level: Annotated[AdminLevel, Field(default="gemeinde",
                                       description="Grouping level.")] = "gemeinde",
    canton: Annotated[str | None, Field(default=None, max_length=2,
                                        description="Restrict to one canton, e.g. BS.")] = None,
    kategorie: Annotated[str | None, Field(
        default=None, description="Substring of the building category label.")] = None,
    baujahr_von: Annotated[int | None, Field(default=None, ge=500, le=2100)] = None,
    baujahr_bis: Annotated[int | None, Field(default=None, ge=500, le=2100)] = None,
    nur_bestehend: Annotated[bool, Field(
        default=True,
        description="Count only buildings whose status is 'bestehend' (existing).")] = True,
    order_by: Annotated[Literal["gebaeude", "wohnungen", "name", "dichte"], Field(
        default="gebaeude")] = "gebaeude",
    limit: Annotated[int | None, Field(default=50, ge=1, le=MAX_ROWS)] = 50,
) -> dict[str, Any]:
    relation, key_col, label_col = ADMIN_LEVELS[level]
    join_col = {"gemeinde": "gemeinde_bfs_nummer", "bezirk": "bezirksnummer",
                "kanton": "kantonsnummer"}[level]
    area_col = {"gemeinde": "gem_flaeche_ha", "bezirk": "bezirksflaeche_ha",
                "kanton": "kantonsflaeche_ha"}[level]
    order_sql = {"gebaeude": "gebaeude DESC", "wohnungen": "wohnungen DESC",
                 "name": "name ASC", "dichte": "gebaeude_pro_km2 DESC NULLS LAST"}[order_by]

    # For bezirk/kanton the building has to be routed through its municipality,
    # because the GWR only carries the municipality number.
    if level == "gemeinde":
        building_key = "g.gemeinde_bfs_nummer"
        extra_join = ""
    else:
        building_key = f"gm.{join_col}"
        extra_join = "JOIN au.gemeinde gm ON gm.bfs_nummer = g.gemeinde_bfs_nummer"

    pool = pool_of(ctx)
    rows = await db.fetch(
        pool,
        f"""
        WITH b AS (
            SELECT {building_key} AS unit_key, g.egid, g.baujahr, g.grundflaeche_m2,
                   g.anz_wohnungen
              FROM api.gebaeude g
              {extra_join}
             WHERE g.gemeinde_bfs_nummer IS NOT NULL
               AND (NOT %(nur_bestehend)s::boolean OR g.status = 'Gebäude bestehend')
               AND (%(kategorie)s::text IS NULL OR g.kategorie ILIKE '%%' || %(kategorie)s::text || '%%')
               AND (%(von)s::int IS NULL OR g.baujahr >= %(von)s::int)
               AND (%(bis)s::int IS NULL OR g.baujahr <= %(bis)s::int)
        ),
        w AS (
            SELECT b.unit_key, count(*) AS wohnungen
              FROM gwr.wohnung wo JOIN b ON b.egid = wo.egid
             GROUP BY 1
        )
        SELECT u.{key_col} AS unit_id, u.{label_col} AS name,
               {"u.kanton_kuerzel," if level != "kanton" else "u.kuerzel AS kanton_kuerzel,"}
               u.einwohnerzahl,
               round(u.{area_col} / 100.0, 2)::float8 AS flaeche_km2,
               count(b.egid) AS gebaeude,
               coalesce(max(w.wohnungen), 0) AS wohnungen,
               round(avg(b.baujahr))::int AS baujahr_mittel,
               round(avg(b.grundflaeche_m2))::int AS grundflaeche_mittel_m2,
               CASE WHEN u.{area_col} > 0
                    THEN round((count(b.egid) / (u.{area_col} / 100.0))::numeric, 1)::float8 END
                   AS gebaeude_pro_km2
          FROM {relation} u
          LEFT JOIN b ON b.unit_key = u.{key_col}
          LEFT JOIN w ON w.unit_key = u.{key_col}
         WHERE (%(canton)s::text IS NULL OR
                {"u.kuerzel" if level == "kanton" else "u.kanton_kuerzel"} = upper(%(canton)s::text))
         GROUP BY u.{key_col}, u.{label_col},
                  {"u.kanton_kuerzel" if level != "kanton" else "u.kuerzel"},
                  u.einwohnerzahl, u.{area_col}
        HAVING count(b.egid) > 0
         ORDER BY {order_sql}
         LIMIT %(limit)s::int
        """,
        {"canton": canton, "kategorie": kategorie, "von": baujahr_von, "bis": baujahr_bis,
         "nur_bestehend": nur_bestehend, "limit": clamp(limit, 50)},
    )
    return {
        "level": level, "rows": rows, "row_count": len(rows),
        "filters": {"canton": canton, "kategorie": kategorie, "baujahr_von": baujahr_von,
                    "baujahr_bis": baujahr_bis, "nur_bestehend": nur_bestehend},
        "note": ("Units with no matching building are omitted. Dwelling counts come from "
                 "gwr.wohnung, which can differ from the anz_wohnungen attribute on the building."),
    }


@server.tool(
    name="heating_mix",
    title="Heating energy mix per area",
    description=("Breakdown of heating energy sources: how many buildings in an area are heated "
                 "with oil, gas, heat pumps, district heating and so on, with shares. Scope it to "
                 "a canton, a municipality, or a radius around a point. Exercises the "
                 "gwr.gebaeude_waermeerzeuger table that the loader pivots out of the flat GWR "
                 "heating columns."),
    annotations=READ_ONLY,
)
async def heating_mix(
    ctx: Context,
    canton: Annotated[str | None, Field(default=None, max_length=2)] = None,
    bfs_nummer: Annotated[int | None, Field(
        default=None, description="Municipality number; takes precedence over canton.")] = None,
    lon: Annotated[float | None, Field(default=None, ge=5.0, le=11.0)] = None,
    lat: Annotated[float | None, Field(default=None, ge=45.5, le=48.0)] = None,
    radius_m: Annotated[float | None, Field(
        default=None, gt=0, le=20000,
        description="Use with lon/lat to scope by radius instead of by administrative unit.")] = None,
    zweck: Annotated[Literal["heizung", "warmwasser"], Field(default="heizung")] = "heizung",
) -> dict[str, Any]:
    if radius_m is not None and (lon is None or lat is None):
        raise ToolError("radius_m needs lon and lat as well.")
    if lon is not None and lat is not None and radius_m is None:
        radius_m = 500.0

    pool = pool_of(ctx)
    rows = await db.fetch(
        pool,
        """
        WITH scope AS (
            SELECT CASE WHEN %(lon)s::double precision IS NOT NULL
                        THEN ST_Transform(ST_SetSRID(ST_MakePoint(%(lon)s::double precision, %(lat)s::double precision), 4326), 2056)
                   END AS centre
        ),
        b AS (
            SELECT g.egid FROM api.gebaeude g, scope s
             WHERE (%(bfs)s::int IS NULL OR g.gemeinde_bfs_nummer = %(bfs)s::int)
               AND (%(bfs)s::int IS NOT NULL OR %(canton)s::text IS NULL
                    OR g.kanton_kuerzel = upper(%(canton)s::text))
               AND (s.centre IS NULL
                    OR (g.geom IS NOT NULL AND ST_DWithin(g.geom, s.centre, %(radius)s::double precision)))
        )
        SELECT coalesce(h.energietraeger, '(keine Angabe)') AS energietraeger,
               count(DISTINCT h.egid) AS gebaeude,
               round(100.0 * count(DISTINCT h.egid)
                     / NULLIF((SELECT count(*) FROM b), 0), 2)::float8 AS anteil_prozent,
               round(avg(gb.baujahr))::int AS baujahr_mittel
          FROM b
          JOIN api.gebaeude_waerme h ON h.egid = b.egid AND h.zweck = %(zweck)s::text::gwr.waerme_zweck
          JOIN api.gebaeude gb ON gb.egid = b.egid
         GROUP BY 1
         ORDER BY gebaeude DESC
        """,
        {"canton": canton, "bfs": bfs_nummer, "lon": lon, "lat": lat,
         "radius": radius_m, "zweck": zweck},
    )
    scope_desc = (f"Gemeinde {bfs_nummer}" if bfs_nummer
                  else f"{radius_m:.0f} m um {lon}/{lat}" if radius_m
                  else f"Kanton {canton.upper()}" if canton else "alle geladenen Daten")
    return {"zweck": zweck, "scope": scope_desc, "rows": rows, "row_count": len(rows),
            "note": "Shares are of the buildings in scope, not of the installations."}


@server.tool(
    name="code_lists",
    title="Code lists (domains)",
    description=("The GWR code lists behind every coded column: building status, category, class, "
                 "construction period, energy sources, dwelling status and so on, trilingual. Use "
                 "this to find the exact label to filter on, or to explain a raw code."),
    annotations=READ_ONLY,
)
async def code_lists(
    ctx: Context,
    domain: Annotated[str | None, Field(
        default=None,
        description="Domain table name, e.g. gebaeude_kategorie. Omit to list the domains.")] = None,
) -> dict[str, Any]:
    pool = pool_of(ctx)
    if domain is None:
        return {
            "domains": await db.fetch(
                pool,
                """
                SELECT ds.domain_table,
                       string_agg(DISTINCT ds.merkmal, ', ') AS merkmale,
                       min(ds.beschreibung) AS beschreibung,
                       count(c.code_id) AS codes
                  FROM code.domain_source ds
                  LEFT JOIN code.gwr_code c ON c.merkmal = ds.merkmal
                 GROUP BY ds.domain_table ORDER BY 1
                """,
            ),
            "hint": "Call again with domain=<domain_table> to see the codes.",
        }

    known = await db.fetch_one(
        pool, "SELECT 1 AS ok FROM code.domain_source WHERE domain_table = %s LIMIT 1", (domain,)
    )
    if not known:
        raise ToolError(f"Unknown domain {domain!r}. Call code_lists with no arguments to list them.")

    rows = await db.fetch(
        pool,
        """
        SELECT c.code_id, c.text_de AS bezeichnung_de, c.text_fr AS bezeichnung_fr,
               c.text_it AS bezeichnung_it, c.merkmal
          FROM code.gwr_code c
         WHERE c.merkmal IN (SELECT merkmal FROM code.domain_source WHERE domain_table = %s)
         ORDER BY c.merkmal, c.code_id
        """,
        (domain,),
    )
    return {"domain": domain, "rows": rows, "row_count": len(rows)}


_SELECT_RE = re.compile(r"^\s*(with|select)\b", re.IGNORECASE)
_FORBIDDEN_RE = re.compile(
    r"\b(insert|update|delete|truncate|drop|alter|create|grant|revoke|copy|vacuum|"
    r"reindex|cluster|comment|security\s+label|do|call|listen|notify|set|reset)\b",
    re.IGNORECASE,
)


@server.tool(
    name="spatial_sql",
    title="Run a read-only SELECT",
    description=("Escape hatch for a query the other tools do not cover: one read-only SELECT (or "
                 "WITH ... SELECT) against the schemas in this database, with the full PostGIS "
                 "function library available. A LIMIT is appended if the query has none. The "
                 "connection is a read-only role with a statement timeout, so nothing here can "
                 "change data. Call describe_schema first to get the column names right."),
    annotations=READ_ONLY,
)
async def spatial_sql(
    ctx: Context,
    query: Annotated[str, Field(
        description="A single SELECT or WITH ... SELECT statement. No semicolon-separated batches.",
        min_length=6, max_length=8000)],
    limit: Annotated[int | None, Field(default=100, ge=1, le=MAX_ROWS)] = 100,
) -> dict[str, Any]:
    if not ALLOW_RAW_SQL:
        raise ToolError("spatial_sql is disabled on this server (MCP_ALLOW_RAW_SQL=0).")

    stripped = query.strip().rstrip(";").strip()
    if not _SELECT_RE.match(stripped):
        raise ToolError("Only SELECT or WITH ... SELECT is accepted.")
    if ";" in stripped:
        raise ToolError("One statement per call: remove the semicolon.")
    if _FORBIDDEN_RE.search(stripped):
        raise ToolError("That statement contains a keyword this tool refuses. "
                        "Read-only SELECT only.")

    n = clamp(limit, 100)
    wrapped = stripped if re.search(r"\blimit\s+\d+\s*$", stripped, re.IGNORECASE) \
        else f"SELECT * FROM ({stripped}) AS q LIMIT {n}"

    pool = pool_of(ctx)
    try:
        async with pool.connection() as conn:
            await conn.set_read_only(True)
            async with conn.cursor() as cur:
                await cur.execute(wrapped)  # noqa: S608 - guarded above; role is read-only
                rows = await cur.fetchall() if cur.description else []
                columns = [d.name for d in (cur.description or [])]
    except Exception as exc:
        raise ToolError(f"Query failed: {type(exc).__name__}: {exc}") from exc

    return {"columns": columns, "rows": rows, "row_count": len(rows),
            "executed": wrapped if wrapped != stripped else None}


# ------------------------------------------------------------------- resources
@server.resource(
    "geo://datamodel",
    name="data-model",
    title="Data model overview",
    description="Compact text description of the schemas, tables and how they join.",
    mime_type="text/markdown",
)
async def datamodel_resource() -> str:
    return (
        "# pg-postgis-mcp data model\n\n"
        "Schemas are INTERLIS-style topics. All geometries are EPSG:2056 (LV95), metres.\n\n"
        "- `au` administrative units: `landesgebiet` -> `kanton` -> `bezirk` -> `gemeinde`\n"
        "- `pa` postal addressing: `ortschaft` 1--n `plz_perimeter`\n"
        "- `gwr` building register: `gebaeude` 1--n `eingang` / `wohnung` / "
        "`gebaeude_waermeerzeuger`; `strasse` 1--n `eingang`\n"
        "- `code` domains projected from the GWR Merkmalskatalog (`code.gwr_code`)\n"
        "- `meta` provenance and load log\n"
        "- `api` views with codes resolved to labels -- query these\n\n"
        "`gwr.gebaeude.gemeinde_bfs_nummer` joins the register to `au.gemeinde`; it is NULL "
        "where a municipality merger left the GWR number without a boundary.\n"
    )


# ------------------------------------------------------------------- utilities
def _strip_geom(row: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in row.items() if k != "geometry"}


def _feature_collection(rows: list[dict[str, Any]], id_field: str) -> dict[str, Any]:
    return {
        "type": "FeatureCollection",
        "features": [
            {
                "type": "Feature",
                "id": r.get(id_field),
                "properties": {k: v for k, v in r.items() if k != "geometry"},
                "geometry": r.get("geometry"),
            }
            for r in rows
            if r.get("geometry") is not None
        ],
    }


def main() -> None:
    transport = os.environ.get("MCP_TRANSPORT", "streamable-http")
    if transport == "stdio":
        logger.info("server_start", extra={"fields": {"transport": "stdio"}})
        server.run(transport="stdio")
        return

    host = os.environ.get("MCP_HTTP_HOST", "0.0.0.0")  # noqa: S104 - published port only
    port = int(os.environ.get("MCP_HTTP_PORT", 8000))
    path = os.environ.get("MCP_HTTP_PATH", "/mcp")

    # The server binds 0.0.0.0 inside the container, so the SDK's DNS-rebinding
    # protection would reject the Host header a client on the host machine sends
    # (localhost:<published port>). Allow it explicitly rather than turning the
    # check off; override with MCP_ALLOWED_HOSTS for a different hostname.
    allowed_hosts = [h for h in os.environ.get(
        "MCP_ALLOWED_HOSTS",
        f"localhost,127.0.0.1,localhost:{port},127.0.0.1:{port},"
        f"mcp-advanced:{port},mcp-advanced,localhost:8808,127.0.0.1:8808",
    ).split(",") if h]
    allowed_origins = [o for o in os.environ.get("MCP_ALLOWED_ORIGINS", "").split(",") if o]

    logger.info(
        "server_start",
        extra={"fields": {"transport": "streamable-http", "host": host, "port": port,
                          "path": path, "allowed_hosts": allowed_hosts,
                          "raw_sql_enabled": ALLOW_RAW_SQL}},
    )
    server.run(
        transport="streamable-http",
        host=host,
        port=port,
        streamable_http_path=path,
        stateless_http=True,
        json_response=True,
        transport_security=TransportSecuritySettings(
            allowed_hosts=allowed_hosts,
            allowed_origins=allowed_origins or ["*"],
        ),
    )


if __name__ == "__main__":
    main()
