# pg-postgis-mcp

A self-contained Docker Compose playground: **PostGIS loaded with real Swiss
open geodata, and two MCP servers over it** — one deliberately primitive shell
script, one built on the official MCP Python SDK with genuine spatial tooling.
Both are reachable on `localhost`, both log every request and response.

```
             ┌───────────────────────────────────────────────┐
             │     MCP client  (Claude Code, Inspector, …)    │
             └──────────┬─────────────────────────┬──────────┘
            streamable  │                         │  streamable
            HTTP :8808  │                         │  HTTP :8809
      ┌─────────────────▼────────┐   ┌────────────▼───────────────┐
      │ mcp-advanced             │   │ mcp-simple                 │
      │ python + mcp SDK 2.3     │   │ mcp_simple.sh + jq + psql  │
      │ 11 tools, psycopg3 pool  │   │ 4 tools, one psql per call │
      └────────┬─────────┬───────┘   └──────┬──────────┬──────────┘
               │         │ JSON-line log    │ log      │
               │         └──────────┐ ┌─────┘          │
     geo_reader│                 ┌──▼─▼──────────────┐ │geo_reader
     read-only │                 │  mcplogs volume   │ │read-only
               │                 └─────────┬─────────┘ │
               │                 ┌─────────▼─────────┐ │
               │                 │ logviewer   :8810 │ │
               │                 │ both logs, as a   │ │
               │                 │ chat  (read-only) │ │
               │                 └───────────────────┘ │
               └─────────────┐             ┌───────────┘
                           ┌─▼─────────────▼─┐      ┌───────────────────┐
                           │ db              │◀─────│ loader            │
                           │ PostGIS 3.6     │      │ GDAL/ogr2ogr      │
                           │ PostgreSQL 17   │      │ + psql COPY       │
                           │          :54329 │      │ (runs once, exits)│
                           └────────▲────────┘      └─────────┬─────────┘
                                    │                         │ cached in
                           ┌────────┴────────┐                │ a volume
                           │ pgadmin   :8811 │     BFS GWR · swisstopo
                           │ both roles      │     boundaries · PLZ
                           │ preconfigured   │
                           └─────────────────┘
```

## Quick start

```bash
git clone https://github.com/janlijanli/pg-postgis-mcp.git && cd pg-postgis-mcp
```

```bash
docker compose up
```

That is the whole setup — no `.env` to create, no other step. That one command provisions the schema, downloads ~90 MB of open data, loads it,
and starts both MCP servers. **The first run took 78 seconds** on an M-series
Mac with a fast connection, of which ~58 s was download and load; budget several
minutes on a slow link or a Raspberry Pi. Afterwards the data lives in a volume
and the downloads are cached, so a restart is seconds:

```bash
docker compose up -d
```

Everything has a default in `docker-compose.yml`, including the role passwords,
which makes a bare clone runnable. **Those defaults are committed, so they are
public passwords** — the trade that buys `clone && up`. It is defensible because
all three published ports bind `127.0.0.1` only, and the data is public open
government data. `.env` is purely for overrides:

```bash
cp .env.example .env
```

[`.env.example`](.env.example) documents every knob. Set real passwords there
(and drop the `pgdata` volume, since they are only read when the roles are
created) if you change `BIND_ADDRESS` or run this where other people can reach
it.

Verify:

```bash
docker compose ps
```

```bash
docker compose exec db psql -U geo_reader -d geodata -c "SELECT count(*) FROM gwr.gebaeude"
```

With the default `MADD_CANTONS=bs` you should see **32 265** buildings,
**126 226** dwellings, 2 136 municipalities and 4 073 postcode perimeters.

## Attach an MCP client

Both servers speak **streamable HTTP**, which is the current MCP transport
standard (SSE is deprecated, and plain stdio does not cross a container
boundary without the client spawning a process inside it).

```bash
claude mcp add --transport http swiss-geo http://localhost:8808/mcp
```

```bash
claude mcp add --transport http swiss-geo-simple http://localhost:8809/mcp
```

Or copy [`.mcp.json.example`](.mcp.json.example) into your project's
`.mcp.json`:

```json
{
  "mcpServers": {
    "swiss-geo":        { "type": "http", "url": "http://localhost:8808/mcp" },
    "swiss-geo-simple": { "type": "http", "url": "http://localhost:8809/mcp" }
  }
}
```

### Claude Desktop: drag and drop (easiest)

Two ready-made bundles in [`dist/`](dist). Open **Settings → Extensions** in
Claude Desktop and drop the file on it:

| bundle | server |
|---|---|
| [`dist/swiss-geo.mcpb`](dist/swiss-geo.mcpb) | the advanced one, 11 spatial tools |
| [`dist/swiss-geo-simple.mcpb`](dist/swiss-geo-simple.mcpb) | the shell one, 4 tools |

An `.mcpb` (MCP Bundle, formerly `.dxt`) is a zip holding a `manifest.json` and
a launcher. These ones are thin: the server stays in its container and the
launcher is a shell script that finds `docker`, checks the container is up and
hands stdio over to it. So **the stack still has to be running** —
`docker compose up -d` — and if it is not, the extension says so in as many
words instead of failing silently.

Each bundle has two optional settings, for when the defaults are wrong:
**Path to the docker binary** (the launcher already looks in Docker Desktop,
Homebrew, Rancher and `/usr/bin`) and **Container name**.

Rebuild them after changing a server:

```bash
./mcpb/build.sh
```

With the stack up, that refreshes each manifest's tool list from the live
server, validates it against the schema Claude Desktop enforces, and writes
`dist/*.mcpb`.

### Claude Desktop: by hand

If you would rather not install an extension, the chat app also reads
`~/Library/Application Support/Claude/claude_desktop_config.json` — a different
file from Claude Code's, which `claude mcp add` does not touch. Merge
[`.mcp.json.desktop.example`](.mcp.json.desktop.example) into it, keeping
whatever is already there:

```json
{
  "mcpServers": {
    "swiss-geo": {
      "command": "/usr/local/bin/docker",
      "args": ["exec", "-i", "-e", "MCP_TRANSPORT=stdio", "pgmcp-advanced", "python", "-u", "server.py"]
    },
    "swiss-geo-simple": {
      "command": "/usr/local/bin/docker",
      "args": ["exec", "-i", "pgmcp-simple", "/srv/mcp_simple.sh"]
    }
  }
}
```

Four things that are easy to get wrong here:

- **stdio, not the HTTP URL.** The desktop build validates URL-based MCP servers
  against `https:`, so `http://localhost:8808/mcp` is rejected. Both servers
  already speak stdio inside their containers, so `docker exec -i` sidesteps the
  question without a bridge such as `mcp-remote`.
- **Absolute path to `docker`.** A GUI app does not inherit your shell's `PATH`.
  `/usr/local/bin/docker` is where Docker Desktop puts it; check with
  `which docker`.
- **The stack has to be running first.** `docker exec` into a stopped container
  fails and the app reports the server as unavailable. `docker compose up -d`
  before you launch the app.
- **Restart the app** — it reads that file only at start-up. The app also keeps
  its own preferences in the same file, so if it ever rewrites it the entries can
  disappear; re-add them if the servers stop showing up.

### stdio instead

If your client does not do streamable HTTP, attach over stdio by having it spawn
a process in the running container — see
[`.mcp.json.stdio.example`](.mcp.json.stdio.example):

```bash
docker compose exec -T mcp-simple /srv/mcp_simple.sh
```

```bash
docker compose exec -T -e MCP_TRANSPORT=stdio mcp-advanced python -u server.py
```

The stack has to be up (`docker compose up -d`) before the client starts, and
the client needs `cwd` set to this repository so `docker compose` resolves.

### Try it without a client

```bash
curl -s localhost:8808/mcp -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'
```

## The two servers

### `mcp-advanced` — Python, official SDK, 11 tools

Built on `mcp` 2.3.0 (`MCPServer`, which is what `FastMCP` was renamed to in
2.x), psycopg 3 with an async connection pool, served over streamable HTTP.

| tool | what it does |
|---|---|
| `describe_schema` | schemas, tables, columns with comments, foreign keys, geometry types — so a model can discover the model instead of guessing |
| `list_datasets` | provenance, licence, edition and currency of each dataset |
| `code_lists` | the GWR domains, trilingual; find the exact label to filter on |
| `search_address` | fuzzy address search (trigram + unaccent), tolerates typos |
| `buildings_near` | true k-nearest-neighbour within a radius, with category / year / energy-source filters |
| `features_in_bbox` | any layer inside a WGS84 bbox, as GeoJSON, clipped |
| `buffer_intersect` | buffer a point by N metres, report overlapping features with overlap area and share |
| `locate_point` | reverse geocode a coordinate → municipality, canton, postcode perimeter, nearest address |
| `aggregate_by_admin_unit` | counts, dwellings, mean construction year, density per km², grouped by municipality / district / canton |
| `heating_mix` | energy-source breakdown with shares, scoped by canton, municipality or radius |
| `spatial_sql` | escape hatch: one read-only `SELECT` with the full PostGIS library |

Distances are metres measured in LV95, so they are true ground distances;
coordinates in and out are WGS84; geometry output is GeoJSON.

```
$ locate_point(lon=7.5886, lat=47.5596)
{ "gemeinde": {"name": "Basel", "bfs_nummer": 2701, "bezirk_name": null,
               "kanton_kuerzel": "BS", "einwohnerzahl": 177571},
  "kanton":   {"kuerzel": "BS", "name": "Basel-Stadt"},
  "plz":      {"plz4": 4051, "plz6": "405100", "ortschaft": "Basel"},
  "naechste_adresse": {"adresse": "Eisengasse 1, 4051 Basel", "distanz_m": 19.2},
  "lv95":     {"e": 2611287.84, "n": 1267664.85} }
```

```
$ search_address(query="Rheinsprng 2", limit=1)      # note the typo
{ "rows": [{"egid": 440001, "adresse": "Rheinsprung 2, 4051 Basel",
            "gebaeude_kategorie": "Andere Wohngebäude (Wohngebäude mit Nebennutzung)",
            "baujahr": 1871, "lon": 7.588707, "lat": 47.559283, "score": 0.407}] }
```

### `mcp-simple` — a shell script, 4 tools

`mcp-simple/mcp_simple.sh` is ~200 lines of POSIX `sh`: it reads JSON-RPC from
stdin, uses `jq` to parse and build JSON, opens one `psql` per call, and prints
what the database produced. No framework, no SDK, credentials from the
environment. This is the lowest-effort pattern, and it is here as the contrast
to the server above.

`db_info`, `building_by_egid`, `find_address`, `buildings_per_municipality`.

It is a plain **stdio** server. `mcp-simple/entrypoint.sh` fronts it with
[`mcp-proxy`](https://pypi.org/project/mcp-proxy/) so it also has a URL on
`localhost:8809`; that proxy is plumbing, not part of the pattern.

Two things in it are worth knowing if you copy the pattern:

- **Client input goes in as a psql variable** (`-v q="$_q"` used as `:'q'`),
  which psql quotes and escapes as a string literal; numeric arguments are
  regex-checked first. No identifier ever comes from the client.
- **The SQL is piped in on stdin, not passed with `-c`.** psql performs variable
  interpolation for `-f` and stdin but **not** for `-c`, where `:'q'` reaches
  the server verbatim and is a syntax error. This is an easy way to end up
  reaching for string concatenation instead, which is how shell MCP servers grow
  SQL injection.

## Watch the traffic: <http://localhost:8810>

The quickest way to see what a model is actually asking your MCP server. The
`logviewer` container reads the shared log volume and renders both servers'
traffic as a chat — requests from the client in blue on the right, the server's
answers in grey on the left, errors in red, with duration, row count and
response size as the receipt under each reply.

**→ <http://localhost:8810>** (up with the rest of the stack; nothing to start)

![the log viewer](docs/logviewer.png)

- Both halves are shown in full: the arguments the client sent, and **the JSON
  the server answered with** — including the `initialize` handshake, where you
  can see the protocol version the two agreed on and the instructions the
  server advertises.
- The segmented control at the top switches between the **advanced** and
  **simple** servers.
- **keep-alives** reveals the health-check pings and protocol notifications,
  hidden by default so they do not bury the real calls.
- **follow** pins the view to the newest message.
- It polls every 1.5 s, so a call shows up about as fast as you can switch
  windows.

It is standard-library Python with no dependencies, mounts the log volume
**read-only**, never connects to the database and holds no credentials.

Response payloads are capped at `MCP_LOG_BODY_MAX_CHARS` (16 000 by default) and
anything larger is stored truncated, with its real size noted — a 500-row
GeoJSON answer would otherwise put a megabyte in the log on every call. Set
`MCP_LOG_BODIES=0` to record only the shape of a response (rows, bytes,
duration) and never the content.

## Browse the database: <http://localhost:8811>

pgAdmin, already set up. No login, no master password, and both database roles
are configured as servers with their passwords supplied from a pgpass written at
start-up — so it opens straight onto the schema tree.

**→ <http://localhost:8811>**

![pgAdmin showing the gwr schema](docs/pgadmin.png)

Two connections under the **pg-postgis-mcp** group:

| server | role | use it for |
|---|---|---|
| geodata (read-only, as the MCP servers see it) | `geo_reader` | exactly what a language model can reach — start here |
| geodata (owner, can see stage) | `geo_owner` | the `stage` schema, and re-running a transform by hand |

The read-only connection is the interesting one: it is the same role the MCP
servers use, so if a table is missing there, it is missing for the model too.

pgAdmin is the heaviest part of the stack (~160 MB, and the slowest to start).
To leave it out:

```bash
docker compose up --scale pgadmin=0
```

## Logging

Every request and response from both servers, as JSON lines, to **stdout/stderr**
(so `docker compose logs` works) **and** to the `mcplogs` volume (so it survives
`docker compose down`) — which is also what the viewer above reads.

```bash
docker compose logs -f mcp-advanced
```

```bash
docker compose exec mcp-advanced tail -f /var/log/mcp/advanced.jsonl
```

```bash
docker compose exec mcp-simple tail -f /var/log/mcp/simple.jsonl
```

Slowest calls:

```bash
docker compose exec mcp-advanced sh -c "grep '\"event\": \"response\"' /var/log/mcp/advanced.jsonl" | jq -r 'select(.tool) | [.duration_ms, .tool, .status] | @tsv' | sort -rn | head
```

A request/response pair from the advanced server:

```json
{"ts": "2026-12-02T20:49:51.441Z", "level": "info", "server": "pg-postgis-mcp-advanced", "event": "request", "call_id": "3d41d6c0f2a7", "method": "tools/call", "request_id": "3", "kind": "request", "protocol_version": "2025-06-18", "tool": "features_in_bbox", "arguments": {"layer_name": "gemeinde", "min_lon": 7.56, "min_lat": 47.54, "max_lon": 7.62, "max_lat": 47.58, "limit": 3}}
{"ts": "2026-12-02T20:49:51.466Z", "level": "info", "server": "pg-postgis-mcp-advanced", "event": "response", "call_id": "3d41d6c0f2a7", "method": "tools/call", "request_id": "3", "kind": "request", "protocol_version": "2025-06-18", "tool": "features_in_bbox", "arguments": {"layer_name": "gemeinde", "min_lon": 7.56, "min_lat": 47.54, "max_lon": 7.62, "max_lat": 47.58, "limit": 3}, "status": "ok", "duration_ms": 24.4, "result_type": "dict", "bytes": 21202, "content_parts": 1, "row_count": 3, "features": 3}
```

and from the shell server:

```json
{"ts":"2026-12-02T20:44:42Z","server":"pg-postgis-mcp-simple","event":"tool_call_start","tool":"find_address","arguments":{"query":"Rheinsprung 2","limit":1},"request_id":2}
{"ts":"2026-12-02T20:44:42Z","server":"pg-postgis-mcp-simple","event":"tool_call_end","tool":"find_address","duration_ms":66,"status":"ok","rows":1}
```

`call_id` pairs the two lines of a request. Fields: timestamp, method, tool,
arguments (truncated at 2 000 characters per value), duration, row count,
GeoJSON feature count, response size, status, `tool_error` when a tool returned
an error result, and `error_type`/`error` when the call raised.

The advanced server logs from a `ServerMiddleware`, which the SDK calls *above*
validation and dispatch — so a `tools/call` that fails schema validation and
never reaches a tool function is logged too. The file handler rotates at 16 MB,
three backups.

PostgreSQL also logs any statement slower than `PG_LOG_MIN_DURATION` (2 s):

```bash
docker compose logs db | grep duration
```

## Database

PostgreSQL 17 + PostGIS 3.6, provisioned on first start through the image's
`/docker-entrypoint-initdb.d`. Extensions: `postgis`, `postgis_topology`,
`fuzzystrmatch`, `unaccent`, `pg_trgm`. (`postgis_raster` is deliberately not
installed — no dataset here is a raster.)

Three roles, and **no MCP service connects as a superuser**:

| role | used by | rights |
|---|---|---|
| `postgres` | the image entrypoint, once | superuser; only creates the extensions |
| `geo_owner` | the loader | owns every schema and table. `NOSUPERUSER NOCREATEDB NOCREATEROLE` |
| `geo_reader` | **both MCP servers** | `SELECT` only, `default_transaction_read_only = on`, `statement_timeout = 30s`, no rights on `stage` at all |

Verified:

```
$ psql -U geo_reader -c "DELETE FROM gwr.gebaeude WHERE egid = 440001"
ERROR:  cannot execute DELETE in a read-only transaction
$ psql -U geo_reader -c "SELECT count(*) FROM stage.madd_gebaeude"
ERROR:  permission denied for schema stage
```

Connect directly:

```bash
psql "postgresql://geo_reader@localhost:54329/geodata"
```

Host ports are 54329 / 8808 / 8809 / 8810 / 8811, chosen to stay out of the way
of the usual 5432/5433 and 5173/5174, and all five listen on `127.0.0.1` only. To reach the
MCP servers from another machine — a Pi on the LAN, say — set
`BIND_ADDRESS=0.0.0.0` in `.env`, and at that point set real passwords and add
the hostname to `MCP_ADVANCED_ALLOWED_HOSTS` / `MCP_SIMPLE_ALLOWED_HOSTS`.

## Data

Three open datasets — the Swiss building register (GWR), swisstopo's
administrative boundaries, and the official postcode perimeters. Sources,
licences, sizes and attribution: **[docs/DATA_SOURCES.md](docs/DATA_SOURCES.md)**.
Nothing is redistributed here; the loader downloads from the publishers, caches
in a volume, and records provenance in `meta.datensatz` (which is what
`list_datasets` reads).

The schema is normalised rather than a dump of the source files: code lists
become real lookup tables with foreign keys, the GWR's 16 flat heating columns
become rows, street names are lifted out of the address rows. Topic separation
and explicit domains follow INTERLIS thinking without an INTERLIS toolchain.
Model, ERD and every mapping decision:
**[docs/DATA_MODEL.md](docs/DATA_MODEL.md)**.

Query the `api.*` views — they resolve codes to labels and carry municipality
and canton on every row.

### Changing the extent

The GWR is published per canton, so this is a download filter, not a clip. In
`.env`:

```
MADD_CANTONS=bs ai
SKIP_IF_LOADED=0
```

```bash
docker compose run --rm loader
```

`ai` is the smallest canton (3 MB) for a fast first run; `zh` is 116 MB and much
more interesting. Boundaries and postcodes always cover all of Switzerland —
they are small, and the nesting is what makes the joins worth doing.
`LOAD_PLZ=0` skips the 40 MB postcode download.

## Portability

- **arm64 and amd64.** Built and verified on Apple Silicon.
- **macOS, Linux and Windows.** On Windows use Docker Desktop with the WSL2
  backend; every image here is amd64, so nothing is emulated. See
  [Windows](#windows) for the two things that differ.
- **The official `postgis/postgis` image is amd64-only** — every tag, Alpine
  included (`docker buildx imagetools inspect postgis/postgis:17-3.5-alpine`
  reports `linux/amd64` and nothing else). On Apple Silicon or a Raspberry Pi it
  would run emulated, so the default here is
  `imresamu/postgis:17-3.6-alpine3.23`: the same build pipeline (ImreSamu
  maintains `postgis/docker-postgis`) with arm64 added, also Alpine-based. On
  amd64, set `POSTGIS_IMAGE=postgis/postgis:17-3.6-alpine` if you prefer the
  official repository.
- **Every image is pinned** by tag, including `ghcr.io/osgeo/gdal` — note that
  its `alpine-small-latest` is a development build of the *next* GDAL, so the
  loader pins `alpine-small-3.12.4`.
- **Raspberry Pi**: works, but lower the Postgres settings in `.env`
  (`PG_SHARED_BUFFERS=128MB`, `PG_WORK_MEM=16MB`) and prefer a small canton. The
  load is I/O-bound; expect the first run to take noticeably longer than on a
  laptop.

## Windows

Docker Desktop with the WSL2 backend runs the whole stack — all five images
are amd64, nothing is emulated. Two things differ.

**Clone inside WSL, not on the Windows drive.** A checkout under `/mnt/c/...`
bind-mounts across the filesystem boundary and the data load slows to a crawl.
Put it in your WSL home directory.

**Line endings are pinned, so do not fight them.** Every script here is read by
Linux inside a container, and Git on Windows rewrites text files to CRLF on
checkout by default. A shebang ending in `\r` makes the kernel look for an
interpreter literally named `/bin/sh␍`, and the error is

```text
sh: ./load.sh: not found
```

for a file that is plainly there. [`.gitattributes`](.gitattributes) forces LF
on everything a container touches, so a fresh clone is correct. If you cloned
before that existed, refresh the working tree:

```bash
git rm --cached -r . && git reset --hard
```

**Attaching a client.** Claude Code is identical (`claude mcp add --transport
http …`). For the chat app, the config lives at
`%APPDATA%\Claude\claude_desktop_config.json` and the entries are in
[`.mcp.json.desktop.windows.example`](.mcp.json.desktop.windows.example) — the
only difference is a bare `docker` rather than an absolute path, because
Windows GUI apps inherit the system PATH.

The `.mcpb` bundles install on Windows too. They call `docker.exe` directly
there instead of going through the shell launcher, because Node refuses to
spawn `.bat`/`.cmd` without a shell, and because a bare `docker` resolves on
Windows. The trade-off: Windows does not get the launcher's pre-flight checks,
so a stopped container shows docker's own error rather than a sentence telling
you to run `docker compose up -d`.

The Windows paths are reasoned from the platform's behaviour and the bundle
manifests resolve correctly for `win32`, but this has not been run on a Windows
machine — if something is off, that is where to look first.

## Reloading and resetting

```bash
docker compose run --rm -e SKIP_IF_LOADED=0 loader
```

```bash
docker compose run --rm -e FORCE_DOWNLOAD=1 -e SKIP_IF_LOADED=0 loader
```

Keep the download cache, throw away the database (the schema is only applied to
an empty data directory, so this is what you do after editing `db/sql/*.sql`):

```bash
docker compose down && docker volume rm pg-postgis-mcp_pgdata && docker compose up
```

Everything, cache and logs included:

```bash
docker compose down -v
```

## Layout

```
db/
  initdb/00_init.sh     the only script the entrypoint runs; applies db/sql in order
  sql/00..90            extensions, roles, schemas, domains, au, pa, gwr, meta, api, grants
loader/
  Dockerfile            GDAL alpine + psql + curl
  load.sh               download → cache → ogr2ogr / COPY → transform → ANALYZE
  sql/00..30            staging tables and the transforms that normalise them
mcp-simple/
  mcp_simple.sh         the primitive server: sh + jq + psql
  entrypoint.sh         mcp-proxy wrapper so it also has an HTTP endpoint
mcp-advanced/
  server.py             11 tools on the official SDK
  db.py                 async connection pool, parameterised queries
  logging_setup.py      JSON-line logging + the ServerMiddleware audit hook
logviewer/
  app.py                stdlib HTTP server, tails the logs by byte offset
  static/index.html     the chat UI, one file, no build step
pgadmin/
  servers.json          both roles, imported on first start
  entrypoint.sh         writes the pgpass, then hands over to the image
mcpb/
  build.sh              refresh manifests -> validate -> pack
  make_manifests.py     reads the tool list off the running servers
  pack.py               schema validation + zip, launcher kept executable
  server/run.sh         the launcher the bundle ships
dist/
  *.mcpb                the drag-and-drop bundles
docs/
  DATA_SOURCES.md       what is loaded, from where, under which licence
  DATA_MODEL.md         ERD and every mapping decision
```

## Troubleshooting

**Changed a password and now a service cannot connect** — the role passwords are
only read on the first start, when the roles are created. After editing them in
`.env`, drop the `pgdata` volume (see *Reloading and resetting*), or change the
role in place:

```bash
docker compose exec db psql -U postgres -d geodata -c "ALTER ROLE geo_reader PASSWORD 'new-one'"
```

**Cannot reach the MCP servers from another machine** — the published ports bind
`127.0.0.1` by default. Set `BIND_ADDRESS=0.0.0.0` in `.env`, add that
machine's authority to `MCP_ADVANCED_ALLOWED_HOSTS` / `MCP_SIMPLE_ALLOWED_HOSTS`
(see the next entry), and set real passwords first.

**`421 Misdirected Request` / `Invalid Host header`** — the SDK's DNS-rebinding
protection checks the `Host` header, and the container binds `0.0.0.0`. The
defaults allow `localhost` and `127.0.0.1` on both the container and the
published port. Reaching the server by another name (a Tailscale hostname, a
reverse proxy) needs that authority added:

```
MCP_ADVANCED_ALLOWED_HOSTS=localhost:8808,127.0.0.1:8808,pi.local:8808
MCP_SIMPLE_ALLOWED_HOSTS=localhost:8809,127.0.0.1:8809,pi.local:8809
```

**Schema changes do nothing** — `/docker-entrypoint-initdb.d` only runs on an
empty data directory. Drop the `pgdata` volume (see *Reloading and resetting*).

**The loader exits immediately saying "nothing to do"** — `SKIP_IF_LOADED=1` and
`gwr.gebaeude` already has rows. Run it with `-e SKIP_IF_LOADED=0`.

**The MCP servers will not start** — they wait for the loader to finish
(`service_completed_successfully`). If the loader failed, they never start:
`docker compose logs loader`. The load log is also in the database:

```bash
docker compose exec db psql -U geo_reader -d geodata -c "SELECT id, datensatz, schritt, status, zeilen, meldung FROM meta.ladevorgang ORDER BY id"
```

A successful run looks like this — the step that failed, if any, is the one with
`status = 'fehler'` and the error in `meldung`:

```
 id |         datensatz          |              schritt              | status | zeilen
----+----------------------------+-----------------------------------+--------+--------
  1 |                            | staging tables                    | ok     |
  2 | swissboundaries3d          | download + unpack ...gpkg.zip     | ok     |
  3 | swissboundaries3d          | ogr2ogr swissBOUNDARIES3D -> stage| ok     |
  4 | swissboundaries3d          | transform -> au.*                 | ok     |   2136
  5 | ortschaftenverzeichnis_plz | download + unpack PLZ perimeters  | ok     |
  6 | ortschaftenverzeichnis_plz | ogr2ogr AMTOVZ -> stage           | ok     |
  7 | ortschaftenverzeichnis_plz | transform -> pa.*                 | ok     |   4073
  8 | gwr_madd                   | download + stage canton bs        | ok     |
  9 | gwr_madd                   | transform -> code.* and gwr.*     | ok     |  32265
 10 |                            | analyze + drop staging            | ok     |
```

**A download fails or hangs** — `curl` retries three times, then the loader
exits non-zero. Re-run `docker compose up loader`: files already in the
`geocache` volume are not fetched again (the loader sends a conditional request
and transfers nothing when the published copy is unchanged), so only the one
that failed is retried. A partially written file is the exception — delete it
from the volume, or re-run with `FORCE_DOWNLOAD=1`.

**A tool reports `canceling statement due to statement timeout`** — `geo_reader`
is capped at 30 s. Narrow the query, or raise the cap in `db/sql/10_roles.sql`
(and recreate the database).

**Empty results for a canton** — only the cantons in `MADD_CANTONS` hold
buildings. `list_datasets` (advanced) or `db_info` (simple) reports which, and
the boundaries cover all of Switzerland regardless.

**`aggregate_by_admin_unit(level="bezirk")` returns nothing** — nine cantons
have no districts at all. See
[DATA_MODEL.md](docs/DATA_MODEL.md#optional-relationships-are-modelled-as-optional).

**The log viewer says "no traffic yet"** — nothing has called that server since
the log volume was created. Call a tool, or tick **keep-alives**: the advanced
server's health check pings every 15 s, so there is always something to see
there. The simple server only logs once a client connects to it.

**pgAdmin asks for a password, or the servers are missing** — `servers.json` is
imported only on a first run, and the pgpass is written into the same volume. If
you changed either, the config database has to go:

```bash
docker compose rm -sf pgadmin && docker volume rm pg-postgis-mcp_pgadmindata && docker compose up -d pgadmin
```

**pgAdmin restarts in a loop complaining about the e-mail address** — it rejects
reserved domains such as `.local` and `.test`. Use a normal-looking one in
`PGADMIN_EMAIL`; it is never sent anything.

**Port already in use** — change `DB_HOST_PORT`, `MCP_ADVANCED_PORT`,
`MCP_SIMPLE_PORT`, `LOGVIEWER_PORT` or `PGADMIN_PORT` in `.env`, and update the
allowed hosts to match.

## Licence

Code: MIT, see [LICENSE](LICENSE). The data is **not** covered by it — each
source has its own licence and all three require attribution. See
[docs/DATA_SOURCES.md](docs/DATA_SOURCES.md).
