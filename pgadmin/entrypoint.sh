#!/bin/sh
# ---------------------------------------------------------------------------
# pgAdmin wants its pgpass file to be private (0600) and owned by the user it
# runs as. A bind-mounted file arrives with the host's ownership and whatever
# permissions git gave it, so pgAdmin would refuse to use it and prompt for a
# password instead -- which defeats the point of shipping it preconfigured.
#
# So: write it at start-up into the pgadmin data volume, which the pgadmin user
# owns, with the right mode, then hand over to the image's real entrypoint.
#
# The passwords come from the environment, so nothing secret is in the image.
# ---------------------------------------------------------------------------
set -eu

PASSFILE=/var/lib/pgadmin/pgpass

umask 077
{
    printf 'db:5432:*:geo_reader:%s\n' "${GEO_READER_PASSWORD:-pgmcp-reader-dev}"
    printf 'db:5432:*:geo_owner:%s\n'  "${GEO_OWNER_PASSWORD:-pgmcp-owner-dev}"
} > "$PASSFILE"
chmod 600 "$PASSFILE"

echo "[pgadmin] wrote $PASSFILE for geo_reader and geo_owner" >&2
exec /entrypoint.sh "$@"
