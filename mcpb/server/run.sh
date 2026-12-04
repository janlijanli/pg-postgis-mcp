#!/bin/sh
# ===========================================================================
# Launcher for the pg-postgis-mcp bundles.
#
# The MCP server itself lives in a container; this script is only the bridge
# that Claude Desktop spawns. It finds docker, checks the container is up, and
# hands stdio over to the server inside it.
#
# stdout carries the MCP protocol and nothing else -- every diagnostic goes to
# stderr, which Claude Desktop shows in the extension's logs.
#
# Configured through the environment, set by manifest.json:
#   PGMCP_MODE       advanced | simple
#   PGMCP_CONTAINER  container name to exec into
#   PGMCP_DOCKER     optional explicit path to the docker binary
#   PGMCP_CONTAINER_OVERRIDE  optional container name from the extension's settings
# ===========================================================================
set -eu

MODE="${PGMCP_MODE:-advanced}"
CONTAINER="${PGMCP_CONTAINER:-pgmcp-advanced}"
# The settings field wins when the user has filled it in; it is empty by
# default, and an empty value must not blank out the manifest's name.
[ -n "${PGMCP_CONTAINER_OVERRIDE:-}" ] && CONTAINER="$PGMCP_CONTAINER_OVERRIDE"

die() {
    printf '[pg-postgis-mcp] %s\n' "$1" >&2
    exit 1
}

# A GUI app does not inherit the shell's PATH, so "docker" is usually not
# findable the way it is in a terminal. Try the explicit setting, then the
# places the common installs put it, then PATH as a last resort.
find_docker() {
    if [ -n "${PGMCP_DOCKER:-}" ]; then
        [ -x "$PGMCP_DOCKER" ] || die "PGMCP_DOCKER is set to '$PGMCP_DOCKER' but that is not executable."
        printf '%s' "$PGMCP_DOCKER"; return 0
    fi
    for candidate in \
        /usr/local/bin/docker \
        /opt/homebrew/bin/docker \
        /usr/bin/docker \
        "$HOME/.docker/bin/docker" \
        "$HOME/.rd/bin/docker" \
        /Applications/Docker.app/Contents/Resources/bin/docker
    do
        [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
    done
    command -v docker 2>/dev/null && return 0
    die "Could not find the docker binary. Set 'Path to the docker binary' in this extension's settings (find it with: which docker)."
}

DOCKER="$(find_docker)"

"$DOCKER" info >/dev/null 2>&1 \
    || die "Docker is not responding. Is Docker Desktop running?"

# "docker exec" into a stopped container fails with a message the client never
# sees, so check first and say something useful instead.
state="$("$DOCKER" inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null || true)"
case "$state" in
    running) : ;;
    "")      die "Container '$CONTAINER' does not exist. Start the stack first: docker compose up -d (in your pg-postgis-mcp checkout)." ;;
    *)       die "Container '$CONTAINER' is '$state', not running. Start it with: docker compose up -d" ;;
esac

printf '[pg-postgis-mcp] %s server, container %s, via %s\n' "$MODE" "$CONTAINER" "$DOCKER" >&2

case "$MODE" in
    advanced)
        exec "$DOCKER" exec -i -e MCP_TRANSPORT=stdio "$CONTAINER" python -u server.py
        ;;
    simple)
        exec "$DOCKER" exec -i "$CONTAINER" /srv/mcp_simple.sh
        ;;
    *)
        die "Unknown PGMCP_MODE '$MODE' (expected 'advanced' or 'simple')."
        ;;
esac
