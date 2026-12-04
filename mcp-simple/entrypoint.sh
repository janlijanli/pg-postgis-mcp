#!/bin/sh
# Fronts the stdio shell server with a streamable-HTTP endpoint.
#
# mcp_simple.sh is a plain stdio MCP server and nothing more; stdio does not
# cross a container boundary without the client spawning a `docker compose
# exec`, so mcp-proxy is here purely as plumbing to give it a URL on localhost
# as well. Both ways of attaching are documented in the README.
#
# The proxy applies the same DNS-rebinding Host check as the SDK and refuses a
# wildcard, so MCP_ALLOWED_HOSTS is expanded into one --allowed-host per value.
set -eu

# --pass-environment: mcp-proxy starts the child with a bare environment
# otherwise, and the shell server takes its credentials from PG* variables.
set -- mcp-proxy --host 0.0.0.0 --port "${MCP_HTTP_PORT:-8000}" --stateless --pass-environment

old_ifs="$IFS"; IFS=','
for h in ${MCP_ALLOWED_HOSTS:-localhost,127.0.0.1}; do
    [ -n "$h" ] && set -- "$@" --allowed-host "$h"
done
IFS="$old_ifs"

for o in ${MCP_ALLOWED_ORIGINS:-}; do
    [ -n "$o" ] && set -- "$@" --allow-origin "$o"
done

echo "[entrypoint] $*" >&2
exec "$@" -- /srv/mcp_simple.sh
