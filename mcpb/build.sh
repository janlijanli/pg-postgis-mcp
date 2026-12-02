#!/bin/sh
# Build the drag-and-drop .mcpb bundles into ../dist/.
#
# With the stack running, the tool lists in the manifests are refreshed from
# the live servers so they cannot drift; without it, the existing lists are
# kept. Then each manifest is validated against the schema Claude Desktop
# enforces and packed.
set -eu
cd "$(dirname "$0")"

echo "[mcpb] refreshing manifests"
python3 make_manifests.py

echo "[mcpb] validating and packing"
python3 pack.py

echo "[mcpb] done - drag a file from dist/ onto Claude Desktop > Settings > Extensions"
