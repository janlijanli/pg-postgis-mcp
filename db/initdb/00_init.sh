#!/bin/sh
# ---------------------------------------------------------------------------
# The only script in /docker-entrypoint-initdb.d.
#
# The postgres entrypoint runs everything in that directory alphabetically, so
# the real DDL lives in /opt/geo/sql and is applied from here. That lets us pass
# psql variables (role passwords, the SRID) into the SQL, which a bare .sql file
# in initdb.d cannot do.
#
# Runs exactly once, on an empty PGDATA.
# ---------------------------------------------------------------------------
set -eu

: "${GEO_OWNER_PASSWORD:?GEO_OWNER_PASSWORD must be set}"
: "${GEO_READER_PASSWORD:?GEO_READER_PASSWORD must be set}"
SRID="${GEO_SRID:-2056}"

echo "[initdb] provisioning database '${POSTGRES_DB}' (SRID ${SRID})"

for f in /opt/geo/sql/*.sql; do
  echo "[initdb] >>> $(basename "$f")"
  psql -v ON_ERROR_STOP=1 \
       --username "$POSTGRES_USER" \
       --dbname "$POSTGRES_DB" \
       -v owner_password="$GEO_OWNER_PASSWORD" \
       -v reader_password="$GEO_READER_PASSWORD" \
       -v db_name="$POSTGRES_DB" \
       -v srid="$SRID" \
       --quiet --no-psqlrc \
       --file "$f"
done

echo "[initdb] done - schema is in place, tables are empty until the loader runs"
