#!/bin/sh
# ===========================================================================
# pg-postgis-mcp data loader
#
# Downloads the Swiss open geodata, caches it, and loads it into PostGIS.
# Re-runnable: downloads are skipped when the cached copy is current, and
# every transform upserts, so running it twice is a no-op.
#
#   ogr2ogr  for the spatial sources (GeoPackage, Shapefile)
#   psql COPY for the GWR/MADD CSVs, which carry coordinates as plain columns
#
# Knobs (all have defaults, see .env.example):
#   MADD_CANTONS     space/comma-separated canton codes, e.g. "bs" or "bs ai"
#   SB3D_EDITION     swissBOUNDARIES3D edition folder
#   LOAD_PLZ         1 to load the postcode perimeters (40 MB download)
#   FORCE_DOWNLOAD   1 to re-download even when the cache is current
#   SKIP_IF_LOADED   1 to exit early when gwr.gebaeude already has rows
# ===========================================================================
set -eu

CACHE_DIR="${CACHE_DIR:-/cache}"
WORK_DIR="${WORK_DIR:-/tmp/geo-work}"
MADD_CANTONS="${MADD_CANTONS:-bs}"
SB3D_EDITION="${SB3D_EDITION:-swissboundaries3d_2026-01}"
LOAD_PLZ="${LOAD_PLZ:-1}"
FORCE_DOWNLOAD="${FORCE_DOWNLOAD:-0}"
SKIP_IF_LOADED="${SKIP_IF_LOADED:-1}"

: "${PGHOST:?PGHOST must be set}"
: "${PGDATABASE:?PGDATABASE must be set}"
: "${PGUSER:?PGUSER must be set}"
: "${PGPASSWORD:?PGPASSWORD must be set}"
PGPORT="${PGPORT:-5432}"
export PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD

MADD_BASE="https://public.madd.bfs.admin.ch"
SB3D_BASE="https://data.geo.admin.ch/ch.swisstopo.swissboundaries3d"
PLZ_URL="https://data.geo.admin.ch/ch.swisstopo-vd.ortschaftenverzeichnis_plz/ortschaftenverzeichnis_plz/ortschaftenverzeichnis_plz_2056.shp.zip"

PG_OGR="PG:host=${PGHOST} port=${PGPORT} dbname=${PGDATABASE} user=${PGUSER} password=${PGPASSWORD}"

log()  { printf '[loader %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
psqlq() { psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -tAc "$1"; }

# --------------------------------------------------------------- the load log
# Every step is recorded in meta.ladevorgang, so a half-finished or failed load
# is visible in the database afterwards instead of only in the container logs.
# CURRENT_STEP lets die() close whatever step was open as a failure.
CURRENT_STEP=""

step_start() {   # step_start <dataset-or-empty> <step name>
    CURRENT_STEP="$(printf '%s\n' \
        "SELECT meta.schritt_start(nullif(:'ds','')::text, :'nm')" \
      | psql --quiet --no-psqlrc --no-align --tuples-only -v ON_ERROR_STOP=1 \
             -v ds="$1" -v nm="$2" -f - 2>/dev/null)" || CURRENT_STEP=""
}

step_end() {     # step_end <status> [rows] [message]
    [ -n "$CURRENT_STEP" ] || return 0
    printf '%s\n' \
        "SELECT meta.schritt_ende(:'id'::bigint, :'st', nullif(:'rows','')::bigint, nullif(:'msg',''))" \
      | psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 \
             -v id="$CURRENT_STEP" -v st="$1" -v rows="${2:-}" -v msg="${3:-}" \
             -f - >/dev/null 2>&1 || true
    CURRENT_STEP=""
}

die()  {
    step_end fehler "" "$*"
    printf '[loader] ERROR: %s\n' "$*" >&2
    exit 1
}

# --------------------------------------------------------------- wait for the DB
log "waiting for postgres at ${PGHOST}:${PGPORT}"
i=0
until pg_isready -q 2>/dev/null; do
    i=$((i + 1)); [ "$i" -gt 120 ] && die "postgres did not become ready in 120s"
    sleep 1
done
psqlq "select 1" >/dev/null || die "cannot connect as ${PGUSER}"
log "postgres is up; postgis $(psqlq 'select postgis_lib_version()')"

if [ "$SKIP_IF_LOADED" = "1" ]; then
    n="$(psqlq 'select count(*) from gwr.gebaeude')"
    if [ "${n:-0}" -gt 0 ]; then
        log "gwr.gebaeude already holds ${n} rows and SKIP_IF_LOADED=1 - nothing to do."
        log "set SKIP_IF_LOADED=0 (or run: docker compose run --rm -e SKIP_IF_LOADED=0 loader) to reload."
        exit 0
    fi
fi

mkdir -p "$CACHE_DIR"
rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR"

# ------------------------------------------------------------------- download
# curl -z makes this conditional on the cached file's mtime, so a re-run that
# finds the server copy unchanged transfers nothing.
fetch() {
    url="$1"; out="$CACHE_DIR/$2"
    if [ "$FORCE_DOWNLOAD" = "1" ]; then
        log "downloading (forced) $2"
        curl -fsSL --retry 3 --retry-delay 2 -o "$out" "$url" || die "download failed: $url"
    elif [ -f "$out" ]; then
        log "checking cache for $2"
        curl -fsSL --retry 3 --retry-delay 2 -z "$out" -o "$out" "$url" || die "download failed: $url"
    else
        log "downloading $2"
        curl -fsSL --retry 3 --retry-delay 2 -o "$out" "$url" || die "download failed: $url"
    fi
    [ -s "$out" ] || die "$2 is empty"
    log "  $2: $(du -h "$out" | cut -f1)"
}

# Each archive is unpacked into its own empty directory: these are third-party
# zips and must not be able to write over the scripts or each other.
unpack() {
    zip="$CACHE_DIR/$1"; dest="$WORK_DIR/$2"
    rm -rf "$dest"; mkdir -p "$dest"
    unzip -o -q "$zip" -d "$dest" || die "unzip failed: $1"
}

record_dataset() {
    psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 \
      -v name="$1" -v titel="$2" -v hg="$3" -v lizenz="$4" -v lizenz_url="$5" \
      -v quelle="$6" -v download="$7" -v stand="$8" -v objekte="$9" -v bemerkung="${10}" <<'SQL'
SET ROLE geo_owner;
INSERT INTO meta.datensatz (name, titel, herausgeber, lizenz, lizenz_url, quelle_url, download_url, stand, bezogen_am, objekte, bemerkung)
VALUES (:'name', :'titel', :'hg', :'lizenz', :'lizenz_url', :'quelle', :'download', :'stand', now(),
        nullif(:'objekte','')::bigint, :'bemerkung')
ON CONFLICT (name) DO UPDATE SET
    titel = EXCLUDED.titel, herausgeber = EXCLUDED.herausgeber,
    lizenz = EXCLUDED.lizenz, lizenz_url = EXCLUDED.lizenz_url,
    quelle_url = EXCLUDED.quelle_url, download_url = EXCLUDED.download_url,
    stand = EXCLUDED.stand, bezogen_am = EXCLUDED.bezogen_am,
    objekte = EXCLUDED.objekte, bemerkung = EXCLUDED.bemerkung;
RESET ROLE;
SQL
}

# =========================================================== 1. staging tables
log "creating staging tables"
step_start "" "staging tables"
psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -f /srv/sql/00_stage.sql || die "staging DDL failed"
step_end ok

# ================================================== 2. swissBOUNDARIES3D (au)
SB3D_FILE="${SB3D_EDITION}_2056_5728.gpkg.zip"
step_start swissboundaries3d "download + unpack ${SB3D_FILE}"
fetch "${SB3D_BASE}/${SB3D_EDITION}/${SB3D_FILE}" "$SB3D_FILE"
unpack "$SB3D_FILE" sb3d
step_end ok
GPKG="$(find "$WORK_DIR/sb3d" -name '*.gpkg' | head -1)"
[ -n "$GPKG" ] || die "no .gpkg inside $SB3D_FILE"

step_start swissboundaries3d "ogr2ogr swissBOUNDARIES3D -> stage"
for pair in landesgebiet:tlm_landesgebiet kantonsgebiet:tlm_kantonsgebiet \
            bezirksgebiet:tlm_bezirksgebiet hoheitsgebiet:tlm_hoheitsgebiet; do
    target="stage.sb3d_${pair%%:*}"; layer="${pair##*:}"
    log "ogr2ogr ${layer} -> ${target}"
    ogr2ogr -f PostgreSQL "$PG_OGR" "$GPKG" "$layer" \
        -nln "$target" -overwrite \
        -nlt MULTIPOLYGON -dim XY \
        -a_srs EPSG:2056 \
        -lco GEOMETRY_NAME=geom -lco FID=fid -lco SPATIAL_INDEX=NONE \
        -gt 20000 --config PG_USE_COPY YES \
      || die "ogr2ogr failed for $layer"
done
step_end ok

log "transforming -> au.*"
step_start swissboundaries3d "transform -> au.*"
psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -f /srv/sql/10_au_transform.sql \
  || die "au transform failed"
step_end ok "$(psqlq 'select count(*) from au.gemeinde')"

record_dataset swissboundaries3d \
  "swissBOUNDARIES3D - administrative boundaries" \
  "Bundesamt fuer Landestopografie swisstopo" \
  "Open government data (swisstopo): free use, source must be credited" \
  "https://www.swisstopo.admin.ch/en/terms-of-use-free-geodata-and-geoservices" \
  "https://www.swisstopo.admin.ch/en/landscape-model-swissboundaries3d" \
  "${SB3D_BASE}/${SB3D_EDITION}/${SB3D_FILE}" \
  "$SB3D_EDITION" \
  "$(psqlq 'select count(*) from au.gemeinde')" \
  "Loaded from the GeoPackage delivery in EPSG:2056; 3D geometries forced to 2D. The same package is also published as INTERLIS .xtf."

# ================================================= 3. PLZ / Ortschaften (pa)
if [ "$LOAD_PLZ" = "1" ]; then
    step_start ortschaftenverzeichnis_plz "download + unpack PLZ perimeters"
    fetch "$PLZ_URL" ortschaftenverzeichnis_plz_2056.shp.zip
    unpack ortschaftenverzeichnis_plz_2056.shp.zip plz
    LOC="$(find "$WORK_DIR/plz" -iname 'AMTOVZ_LOCALITY.shp' | head -1)"
    ZIPS="$(find "$WORK_DIR/plz" -iname 'AMTOVZ_ZIP.shp' | head -1)"
    [ -n "$LOC" ] && [ -n "$ZIPS" ] || die "AMTOVZ shapefiles not found in the PLZ archive"
    step_end ok

    step_start ortschaftenverzeichnis_plz "ogr2ogr AMTOVZ -> stage"
    for pair in "plz_locality:$LOC" "plz_zip:$ZIPS"; do
        target="stage.${pair%%:*}"; shp="${pair#*:}"
        log "ogr2ogr $(basename "$shp") -> ${target}"
        ogr2ogr -f PostgreSQL "$PG_OGR" "$shp" \
            -nln "$target" -overwrite \
            -nlt MULTIPOLYGON -dim XY \
            -a_srs EPSG:2056 \
            -lco GEOMETRY_NAME=geom -lco FID=fid -lco SPATIAL_INDEX=NONE \
            -gt 20000 --config PG_USE_COPY YES --config SHAPE_ENCODING UTF-8 \
          || die "ogr2ogr failed for $shp"
    done
    step_end ok

    log "transforming -> pa.*"
    step_start ortschaftenverzeichnis_plz "transform -> pa.*"
    psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -f /srv/sql/20_pa_transform.sql \
      || die "pa transform failed"
    step_end ok "$(psqlq 'select count(*) from pa.plz_perimeter')"

    record_dataset ortschaftenverzeichnis_plz \
      "Amtliches Ortschaftenverzeichnis mit Postleitzahl und Perimeter" \
      "Bundesamt fuer Landestopografie swisstopo" \
      "Open government data (swisstopo): free use, source must be credited" \
      "https://www.swisstopo.admin.ch/en/terms-of-use-free-geodata-and-geoservices" \
      "https://www.swisstopo.admin.ch/en/official-directory-of-towns-and-cities" \
      "$PLZ_URL" "current" \
      "$(psqlq 'select count(*) from pa.plz_perimeter')" \
      "Two shapefiles with a real foreign key (AMTOVZ_ZIP.FK_LOCALIT -> AMTOVZ_LOCALITY.LOCALITYID), kept as two tables."
else
    log "LOAD_PLZ=0 - skipping the postcode perimeters"
    step_start ortschaftenverzeichnis_plz "postcode perimeters"
    step_end uebersprungen "" "LOAD_PLZ=0"
fi

# ================================================================ 4. GWR/MADD
# The per-canton archives are the whole point of using MADD here: no national
# file has to be downloaded and clipped.
cantons="$(echo "$MADD_CANTONS" | tr ',' ' ' | tr 'A-Z' 'a-z')"
log "GWR cantons: ${cantons}"

copy_csv() {   # copy_csv <table> <file>
    [ -f "$2" ] || die "expected CSV not found: $2"
    log "  COPY $(basename "$2") -> $1"
    # The MADD CSVs are tab-separated, CRLF, UTF-8 and contain no quote
    # characters at all; CSV mode is still the right choice because it treats
    # backslashes literally and maps empty fields to NULL.
    psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 \
         -c "\\copy $1 FROM '$2' WITH (FORMAT csv, DELIMITER E'\\t', HEADER true, NULL '', ENCODING 'UTF8')"
}

for c in $cantons; do
    step_start gwr_madd "download + stage canton ${c}"
    fetch "${MADD_BASE}/${c}.zip" "madd_${c}.zip"
    unpack "madd_${c}.zip" "madd_${c}"
    d="$WORK_DIR/madd_${c}"
    log "staging GWR canton ${c}"
    copy_csv stage.madd_kodes    "$d/kodes_codes_codici.csv"
    copy_csv stage.madd_gebaeude "$d/gebaeude_batiment_edificio.csv"
    copy_csv stage.madd_eingang  "$d/eingang_entree_entrata.csv"
    copy_csv stage.madd_wohnung  "$d/wohnung_logement_abitazione.csv"
    step_end ok
done

# The catalogue is identical in every canton archive; drop the duplicates
# before the upsert so the code tables are not loaded n times over.
psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 <<'SQL'
SET ROLE geo_owner;
DELETE FROM stage.madd_kodes k
 WHERE ctid <> (SELECT min(k2.ctid) FROM stage.madd_kodes k2
                 WHERE k2.cmerkm = k.cmerkm AND k2.cecodid = k.cecodid);
ANALYZE stage.madd_kodes;
ANALYZE stage.madd_gebaeude;
ANALYZE stage.madd_eingang;
ANALYZE stage.madd_wohnung;
RESET ROLE;
SQL

log "transforming -> code.* and gwr.*"
step_start gwr_madd "transform -> code.* and gwr.*"
psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -f /srv/sql/30_gwr_transform.sql \
  || die "gwr transform failed"
step_end ok "$(psqlq 'select count(*) from gwr.gebaeude')"

record_dataset gwr_madd \
  "Eidgenoessisches Gebaeude- und Wohnungsregister (GWR), MADD public export" \
  "Bundesamt fuer Statistik BFS" \
  "Open use. Must provide the source (opendata.swiss / BFS terms of use)" \
  "https://opendata.swiss/en/terms-of-use" \
  "https://www.bfs.admin.ch/bfs/en/home/registers/federal-register-buildings-dwellings.html" \
  "${MADD_BASE}/<canton>.zip" \
  "cantons: ${cantons}" \
  "$(psqlq 'select count(*) from gwr.gebaeude')" \
  "Per-canton public MADD export, refreshed daily. Normalised on load: code lists into code.*, streets into gwr.strasse, the 16 flat heating columns into gwr.gebaeude_waermeerzeuger."

# ===================================================== 5. finish: stats & report
log "ANALYZE"
step_start "" "analyze + drop staging"
psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 <<'SQL'
SET ROLE geo_owner;
ANALYZE code.gwr_code;
ANALYZE au.gemeinde; ANALYZE au.bezirk; ANALYZE au.kanton; ANALYZE au.landesgebiet;
ANALYZE pa.ortschaft; ANALYZE pa.plz_perimeter;
ANALYZE gwr.gebaeude; ANALYZE gwr.eingang; ANALYZE gwr.wohnung;
ANALYZE gwr.strasse; ANALYZE gwr.gebaeude_waermeerzeuger;
-- Staging data is not needed once the transforms are done, and the reader has
-- no rights on it anyway. Keep the empty tables so a re-run is cheap.
TRUNCATE stage.madd_gebaeude, stage.madd_eingang, stage.madd_wohnung, stage.madd_kodes;
DROP TABLE IF EXISTS stage.sb3d_landesgebiet, stage.sb3d_kantonsgebiet,
                     stage.sb3d_bezirksgebiet, stage.sb3d_hoheitsgebiet,
                     stage.plz_locality, stage.plz_zip;
RESET ROLE;
SQL
step_end ok

log "done. loaded:"
psql --no-psqlrc -v ON_ERROR_STOP=1 -c "
SELECT 'au.gemeinde' AS relation, count(*) FROM au.gemeinde
UNION ALL SELECT 'au.bezirk', count(*) FROM au.bezirk
UNION ALL SELECT 'au.kanton', count(*) FROM au.kanton
UNION ALL SELECT 'pa.ortschaft', count(*) FROM pa.ortschaft
UNION ALL SELECT 'pa.plz_perimeter', count(*) FROM pa.plz_perimeter
UNION ALL SELECT 'gwr.strasse', count(*) FROM gwr.strasse
UNION ALL SELECT 'gwr.gebaeude', count(*) FROM gwr.gebaeude
UNION ALL SELECT 'gwr.eingang', count(*) FROM gwr.eingang
UNION ALL SELECT 'gwr.wohnung', count(*) FROM gwr.wohnung
UNION ALL SELECT 'gwr.gebaeude_waermeerzeuger', count(*) FROM gwr.gebaeude_waermeerzeuger
ORDER BY 1;"
