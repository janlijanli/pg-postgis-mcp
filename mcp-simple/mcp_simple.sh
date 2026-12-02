#!/bin/sh
# ===========================================================================
# mcp_simple.sh -- a deliberately primitive MCP server.
#
# This is the lowest-effort pattern: a shell script that speaks JSON-RPC 2.0
# on stdin/stdout, takes its credentials from the environment, opens a psql
# connection per call and prints whatever JSON the database produced. No
# framework, no SDK, no dependency beyond psql and jq.
#
# It is here as a contrast to mcp-advanced/server.py, and because this is how
# a lot of real in-house MCP servers actually look.
#
# Transport: stdio. stdout carries the protocol, so every log line goes to
# stderr (which docker compose logs shows) and to $MCP_LOG_FILE.
#
# What it does well:  it is 200 lines and anyone can read it.
# What it does badly: no connection pooling (one psql process per call), no
#   streaming, no progress, no cancellation, no input schema validation beyond
#   the hand-written checks below, and error reporting is coarse.
#
# SQL safety: every value from the client goes through psql's own :'var'
# interpolation, which quotes and escapes it as a string literal, and numeric
# arguments are additionally regex-checked before use. Identifiers are never
# taken from the client.
# ===========================================================================
set -u

SERVER_NAME="pg-postgis-mcp-simple"
SERVER_VERSION="0.1.0"
PREFERRED_PROTOCOL="2026-07-28"
SUPPORTED_PROTOCOLS="2026-07-28 2025-11-25 2025-06-18 2025-03-26"

MCP_LOG_FILE="${MCP_LOG_FILE:-/var/log/mcp/simple.jsonl}"
MAX_ROWS="${MCP_MAX_ROWS:-200}"
# Record the answer we send, not just its shape. Set MCP_LOG_BODIES=0 to keep
# the log small; MCP_LOG_BODY_MAX_CHARS bounds a single payload.
LOG_BODIES="${MCP_LOG_BODIES:-1}"
BODY_MAX="${MCP_LOG_BODY_MAX_CHARS:-16384}"

export PGHOST="${PGHOST:-db}"
export PGPORT="${PGPORT:-5432}"
export PGDATABASE="${PGDATABASE:-geodata}"
export PGUSER="${PGUSER:?PGUSER must be set}"
export PGPASSWORD="${PGPASSWORD:?PGPASSWORD must be set}"
export PGCONNECT_TIMEOUT=10
export PGAPPNAME="$SERVER_NAME"

mkdir -p "$(dirname "$MCP_LOG_FILE")" 2>/dev/null || true

# ------------------------------------------------------------------- logging
# One JSON object per line, to stderr and to the log file. Same shape as the
# advanced server's log so both can be read with the same jq filters.
log_event() {
    # log_event <event> [<json object with the extra fields>]
    _ev="$1"
    _extra="${2:-}"
    [ -n "$_extra" ] || _extra='{}'
    _line="$(jq -cn --arg ts "$(timestamp)" \
                    --arg server "$SERVER_NAME" \
                    --arg event "$_ev" \
                    --argjson extra "$_extra" \
                    '{ts:$ts, server:$server, event:$event} + $extra')"
    printf '%s\n' "$_line" >&2
    printf '%s\n' "$_line" >> "$MCP_LOG_FILE" 2>/dev/null || true
}

# A per-call identifier, so a start and its end can be paired in the log even
# when calls interleave, and so two identical calls are distinguishable.
#
# Incremented inline rather than in a helper function on purpose: a function
# called as "$(next_id)" runs in a subshell, so the increment would be lost and
# every call would get the same id. (It did, until it didn't.)
CALL_SEQ=0

# Millisecond timestamps, so events within the same second stay ordered and the
# log viewer can tell two calls apart. coreutils is installed in the image for
# the %N that busybox date lacks; the fallback keeps the format valid either way.
timestamp() {
    _ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null)"
    case "$_ts" in
        *N*|'') date -u +%Y-%m-%dT%H:%M:%S.000Z ;;
        *)      printf '%s' "$_ts" ;;
    esac
}

# busybox date has no %N, so fall back to whole seconds rather than emitting
# a literal "%3N" into the log.
# A JSON object carrying the response payload, truncated when it is large --
# merged into a log event by merge_fields below.
body_fields() {   # body_fields <json>
    [ "$LOG_BODIES" = "1" ] || { printf '{}'; return 0; }
    _b="$1"
    [ -n "$_b" ] || { printf '{}'; return 0; }
    if [ "${#_b}" -le "$BODY_MAX" ]; then
        jq -cn --argjson b "$_b" '{body:$b}' 2>/dev/null || printf '{}'
    else
        jq -cn --arg p "$(printf '%s' "$_b" | cut -c1-"$BODY_MAX")" \
               --argjson n "${#_b}" \
               '{body_preview:$p, body_truncated:true, body_chars:$n}' 2>/dev/null || printf '{}'
    fi
}

# Shallow-merge JSON objects, so an event can be assembled from pieces.
merge_fields() { printf '%s\n' "$@" | jq -cs 'add'; }

now_ms() {
    _t="$(date +%s%3N 2>/dev/null)"
    case "$_t" in
        ''|*[!0-9]*) echo $(( $(date +%s) * 1000 )) ;;
        *)           echo "$_t" ;;
    esac
}

# ------------------------------------------------------------- JSON-RPC output
send() { printf '%s\n' "$1"; }

respond_result() {   # respond_result <id-json> <result-json>
    send "$(jq -cn --argjson id "$1" --argjson result "$2" \
        '{jsonrpc:"2.0", id:$id, result:$result}')"
}

respond_error() {    # respond_error <id-json> <code> <message>
    send "$(jq -cn --argjson id "$1" --argjson code "$2" --arg msg "$3" \
        '{jsonrpc:"2.0", id:$id, error:{code:$code, message:$msg}}')"
}

# A tool result: MCP content array with the JSON as text, plus structuredContent.
respond_tool() {     # respond_tool <id-json> <payload-json>
    send "$(jq -cn --argjson id "$1" --argjson payload "$2" \
        '{jsonrpc:"2.0", id:$id, result:{
            content:[{type:"text", text:($payload | tojson)}],
            structuredContent:$payload,
            isError:false}}')"
}

respond_tool_error() {  # respond_tool_error <id-json> <message>
    send "$(jq -cn --argjson id "$1" --arg msg "$2" \
        '{jsonrpc:"2.0", id:$id, result:{
            content:[{type:"text", text:$msg}], isError:true}}')"
}

# ------------------------------------------------------------------ database
# Runs one query and prints a JSON array of row objects. The query is a fixed
# string in this file; client input only ever arrives as psql variables, and
# :'name' makes psql quote and escape it as a string literal.
#
# The SQL goes in on stdin rather than through -c: psql performs variable
# interpolation for -f and for stdin, but NOT for -c, where :'name' reaches
# the server verbatim and is a syntax error.
run_sql() {   # run_sql <sql> [-v name=value ...]
    _sql="$1"; shift
    printf '%s\n' "SELECT coalesce(json_agg(t), '[]'::json) FROM ( $_sql ) t" \
      | psql --quiet --no-psqlrc --no-align --tuples-only \
             -v ON_ERROR_STOP=1 "$@" -f - 2>/tmp/mcp_sql_err
}

# ------------------------------------------------------------------ the tools
TOOLS_JSON='[
  {
    "name": "db_info",
    "title": "Database and dataset information",
    "description": "PostGIS version, row counts per table, and the provenance and licence of every loaded dataset. Call this first to see what data is available and how current it is.",
    "inputSchema": {"type":"object","properties":{},"additionalProperties":false}
  },
  {
    "name": "building_by_egid",
    "title": "Look up a building by EGID",
    "description": "Returns one building from the Swiss building register by its federal building identifier (EGID), with its addresses and dwelling count.",
    "inputSchema": {
      "type":"object",
      "properties":{"egid":{"type":"integer","description":"Federal building identifier (EGID), e.g. 440001"}},
      "required":["egid"],
      "additionalProperties":false
    }
  },
  {
    "name": "find_address",
    "title": "Search addresses",
    "description": "Case-insensitive substring search over street name, house number, postcode and locality. Returns matching building entrances with coordinates.",
    "inputSchema": {
      "type":"object",
      "properties":{
        "query":{"type":"string","description":"Free text, e.g. \"Rheinsprung 2\" or \"4051 Basel\""},
        "limit":{"type":"integer","description":"Maximum rows (default 20)","minimum":1,"maximum":200}
      },
      "required":["query"],
      "additionalProperties":false
    }
  },
  {
    "name": "buildings_per_municipality",
    "title": "Count buildings per municipality",
    "description": "Number of buildings and dwellings per municipality, optionally restricted to one canton. Shows how the GWR data joins to the swissBOUNDARIES3D administrative units.",
    "inputSchema": {
      "type":"object",
      "properties":{
        "canton":{"type":"string","description":"Two-letter canton abbreviation, e.g. BS. Omit for all loaded cantons.","maxLength":2},
        "limit":{"type":"integer","description":"Maximum rows (default 50)","minimum":1,"maximum":200}
      },
      "additionalProperties":false
    }
  }
]'

# ---------------------------------------------------------- argument handling
# Only two shapes of client input exist here: a bounded integer and a short
# string. Both are checked before they go anywhere near psql.
int_or_default() {   # int_or_default <value> <default> <min> <max>
    case "$1" in
        ''|null) echo "$2"; return 0 ;;
        *[!0-9]*) echo "$2"; return 0 ;;
    esac
    if [ "$1" -lt "$3" ] || [ "$1" -gt "$4" ]; then echo "$2"; else echo "$1"; fi
}

call_tool() {   # call_tool <name> <arguments-json> ; prints payload JSON or fails
    _name="$1"; _args="$2"
    case "$_name" in
    db_info)
        run_sql "
            SELECT (SELECT postgis_lib_version()) AS postgis,
                   (SELECT version()) AS postgresql,
                   (SELECT current_user) AS verbunden_als,
                   (SELECT json_agg(d ORDER BY d.name)
                      FROM (SELECT name, titel, herausgeber, lizenz, lizenz_url,
                                   quelle_url, stand, bezogen_am, objekte
                              FROM api.datensatz) d) AS datensaetze,
                   (SELECT json_build_object(
                       'au.gemeinde', (SELECT count(*) FROM au.gemeinde),
                       'au.kanton',   (SELECT count(*) FROM au.kanton),
                       'pa.plz_perimeter', (SELECT count(*) FROM pa.plz_perimeter),
                       'gwr.gebaeude', (SELECT count(*) FROM gwr.gebaeude),
                       'gwr.eingang',  (SELECT count(*) FROM gwr.eingang),
                       'gwr.wohnung',  (SELECT count(*) FROM gwr.wohnung),
                       'gwr.strasse',  (SELECT count(*) FROM gwr.strasse))) AS zeilen"
        ;;
    building_by_egid)
        _egid="$(printf '%s' "$_args" | jq -r '.egid // empty')"
        case "$_egid" in ''|*[!0-9]*) echo '__BADARG__egid must be a positive integer'; return 0 ;; esac
        run_sql "
            SELECT g.egid, g.gemeinde, g.kanton_kuerzel, g.kanton,
                   g.status, g.kategorie, g.klasse, g.bauperiode,
                   g.baujahr, g.abbruchjahr, g.anz_geschosse, g.anz_wohnungen,
                   g.grundflaeche_m2, g.volumen_m3,
                   g.e_lv95, g.n_lv95, g.lon, g.lat,
                   (SELECT json_agg(json_build_object('adresse', a.adresse,
                                                      'egaid', a.egaid,
                                                      'offiziell', a.offizielle_adresse)
                                    ORDER BY a.edid)
                      FROM api.adresse a WHERE a.egid = g.egid) AS adressen,
                   (SELECT count(*) FROM gwr.wohnung w WHERE w.egid = g.egid) AS wohnungen,
                   (SELECT json_agg(json_build_object('zweck', h.zweck, 'rang', h.rang,
                                                      'waermeerzeuger', h.waermeerzeuger,
                                                      'energietraeger', h.energietraeger)
                                    ORDER BY h.zweck, h.rang)
                      FROM api.gebaeude_waerme h WHERE h.egid = g.egid) AS waerme
              FROM api.gebaeude g
             WHERE g.egid = :'egid'::bigint" -v egid="$_egid"
        ;;
    find_address)
        _q="$(printf '%s' "$_args" | jq -r '.query // empty')"
        [ -n "$_q" ] || { echo '__BADARG__query must not be empty'; return 0; }
        [ "${#_q}" -le 120 ] || { echo '__BADARG__query must be at most 120 characters'; return 0; }
        _lim="$(int_or_default "$(printf '%s' "$_args" | jq -r '.limit // "null"')" 20 1 "$MAX_ROWS")"
        run_sql "
            SELECT egaid, egid, adresse, strasse, hausnummer, plz4, plz_ortschaft,
                   gemeinde, kanton_kuerzel, gebaeude_status, baujahr, anz_wohnungen,
                   round(lon::numeric, 6) AS lon, round(lat::numeric, 6) AS lat
              FROM api.adresse
             WHERE adresse ILIKE '%' || :'q' || '%'
             ORDER BY strasse, nullif(regexp_replace(coalesce(hausnummer,''), '[^0-9].*$', ''), '')::int NULLS LAST, hausnummer
             LIMIT :'lim'::int" -v q="$_q" -v lim="$_lim"
        ;;
    buildings_per_municipality)
        _canton="$(printf '%s' "$_args" | jq -r '.canton // empty' | tr 'a-z' 'A-Z')"
        case "$_canton" in
            '') : ;;
            [A-Z][A-Z]) : ;;
            *) echo '__BADARG__canton must be a two-letter abbreviation such as BS'; return 0 ;;
        esac
        _lim="$(int_or_default "$(printf '%s' "$_args" | jq -r '.limit // "null"')" 50 1 "$MAX_ROWS")"
        run_sql "
            SELECT m.bfs_nummer, m.name AS gemeinde, m.kanton_kuerzel, m.einwohnerzahl,
                   count(g.egid) AS gebaeude,
                   coalesce(sum(g.anz_wohnungen), 0) AS wohnungen_laut_gebaeude,
                   round(m.gem_flaeche_ha / 100.0, 2) AS flaeche_km2
              FROM api.gemeinde m
              JOIN gwr.gebaeude g ON g.gemeinde_bfs_nummer = m.bfs_nummer
             WHERE (:'canton' = '' OR m.kanton_kuerzel = :'canton')
             GROUP BY m.bfs_nummer, m.name, m.kanton_kuerzel, m.einwohnerzahl, m.gem_flaeche_ha
             ORDER BY count(g.egid) DESC
             LIMIT :'lim'::int" -v canton="$_canton" -v lim="$_lim"
        ;;
    *)
        echo "__NOTOOL__$_name"
        ;;
    esac
}

# --------------------------------------------------------------- dispatch loop
log_event server_start "$(jq -cn --arg host "$PGHOST" --arg db "$PGDATABASE" --arg user "$PGUSER" \
                               --arg log "$MCP_LOG_FILE" \
                               '{db:{host:$host, database:$db, user:$user}, log_file:$log}')"

while IFS= read -r line; do
    [ -n "$line" ] || continue

    if ! printf '%s' "$line" | jq -e . >/dev/null 2>&1; then
        log_event parse_error "$(jq -cn --arg raw "$(printf '%s' "$line" | head -c 200)" '{raw:$raw}')"
        respond_error 'null' -32700 "Parse error: not valid JSON"
        continue
    fi

    method="$(printf '%s' "$line" | jq -r '.method // empty')"
    id_json="$(printf '%s' "$line" | jq -c '.id // null')"
    is_notification=0
    [ "$id_json" = "null" ] && is_notification=1
    t0="$(now_ms)"

    case "$method" in
    initialize)
        client_proto="$(printf '%s' "$line" | jq -r '.params.protocolVersion // empty')"
        proto="$PREFERRED_PROTOCOL"
        for p in $SUPPORTED_PROTOCOLS; do
            [ "$p" = "$client_proto" ] && proto="$client_proto" && break
        done
        init_result="$(jq -cn --arg p "$proto" --arg n "$SERVER_NAME" --arg v "$SERVER_VERSION" \
            '{protocolVersion:$p,
              capabilities:{tools:{listChanged:false}},
              serverInfo:{name:$n, title:"PostGIS playground (simple shell server)", version:$v},
              instructions:"Swiss building register (GWR) and administrative boundaries in PostGIS. Call db_info first to see which cantons are loaded and how current the data is. This is the deliberately primitive server of the pair; the advanced server has the spatial tools."}')"
        log_event initialize "$(merge_fields "$(jq -cn --arg c "$client_proto" --arg n "$proto" \
            --arg cn "$(printf '%s' "$line" | jq -r '.params.clientInfo.name // ""')" \
            --argjson id "$id_json" \
            '{client_protocol:$c, negotiated:$n, client:$cn, request_id:$id}')" \
            "$(body_fields "$init_result")")"
        respond_result "$id_json" "$init_result"
        ;;
    notifications/initialized|notifications/cancelled|notifications/*)
        log_event notification "$(jq -cn --arg m "$method" '{method:$m}')"
        ;;
    ping)
        respond_result "$id_json" '{}'
        ;;
    tools/list)
        tools_result="$(jq -cn --argjson tools "$TOOLS_JSON" '{tools:$tools}')"
        log_event tools_list "$(merge_fields \
            "$(jq -cn --argjson n "$(printf '%s' "$TOOLS_JSON" | jq 'length')" --argjson id "$id_json" \
               '{tools:$n, request_id:$id}')" \
            "$(body_fields "$tools_result")")"
        respond_result "$id_json" "$tools_result"
        ;;
    tools/call)
        tool="$(printf '%s' "$line" | jq -r '.params.name // empty')"
        args="$(printf '%s' "$line" | jq -c '.params.arguments // {}')"
        CALL_SEQ=$((CALL_SEQ + 1))
        call_id="$$-${t0}-${CALL_SEQ}"
        log_event tool_call_start "$(jq -cn --arg t "$tool" --argjson a "$args" --argjson id "$id_json" \
            --arg cid "$call_id" \
            '{call_id:$cid, tool:$t, arguments:$a, request_id:$id}')"

        out="$(call_tool "$tool" "$args")"; rc=$?
        dur=$(( $(now_ms) - t0 ))

        case "$out" in
        __NOTOOL__*)
            log_event tool_call_end "$(jq -cn --arg t "$tool" --argjson d "$dur" \
                --arg cid "$call_id" --argjson id "$id_json" \
                '{call_id:$cid, tool:$t, request_id:$id, duration_ms:$d, status:"unknown_tool"}')"
            respond_error "$id_json" -32602 "Unknown tool: $tool"
            ;;
        __BADARG__*)
            msg="${out#__BADARG__}"
            log_event tool_call_end "$(jq -cn --arg t "$tool" --argjson d "$dur" --arg e "$msg" \
                --arg cid "$call_id" --argjson id "$id_json" \
                '{call_id:$cid, tool:$t, request_id:$id, duration_ms:$d, status:"invalid_arguments", error:$e}')"
            respond_tool_error "$id_json" "Invalid arguments: $msg"
            ;;
        *)
            if [ "$rc" -ne 0 ] || [ -z "$out" ] || ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
                err="$(head -c 500 /tmp/mcp_sql_err 2>/dev/null)"
                [ -n "$err" ] || err="psql produced no parsable output (exit $rc)"
                log_event tool_call_end "$(jq -cn --arg t "$tool" --argjson d "$dur" --arg e "$err" \
                    --arg cid "$call_id" --argjson id "$id_json" \
                    '{call_id:$cid, tool:$t, request_id:$id, duration_ms:$d, status:"error", error:$e}')"
                respond_tool_error "$id_json" "Database error: $err"
            else
                rows="$(printf '%s' "$out" | jq 'length')"
                payload="$(jq -cn --argjson rows "$out" --argjson n "$rows" \
                    '{rows:$rows, row_count:$n}')"
                log_event tool_call_end "$(merge_fields \
                    "$(jq -cn --arg t "$tool" --argjson d "$dur" --argjson r "$rows" \
                       --arg cid "$call_id" --argjson id "$id_json" \
                       '{call_id:$cid, tool:$t, request_id:$id, duration_ms:$d, status:"ok", rows:$r}')" \
                    "$(body_fields "$payload")")"
                respond_tool "$id_json" "$payload"
            fi
            ;;
        esac
        ;;
    '')
        # A response to something we never sent; ignore.
        log_event ignored '{"reason":"no method"}'
        ;;
    *)
        log_event unknown_method "$(jq -cn --arg m "$method" '{method:$m}')"
        [ "$is_notification" -eq 1 ] || respond_error "$id_json" -32601 "Method not found: $method"
        ;;
    esac
done

log_event server_stop '{}'
