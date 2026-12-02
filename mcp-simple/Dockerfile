# python:3.13-alpine only because mcp-proxy is a Python tool; the server itself
# is a shell script and needs nothing but psql and jq.
FROM python:3.13-alpine3.22

# coreutils: busybox date has no %N, so the logs would carry no sub-second
# timestamps and every duration_ms would round to 0.
RUN apk add --no-cache postgresql17-client jq tini tzdata coreutils

# mcp-proxy fronts the stdio script with a streamable-HTTP endpoint so that an
# MCP client on the host can reach it without a docker exec wrapper. The script
# below is plain stdio and can also be used that way -- see the README.
RUN pip install --no-cache-dir 'mcp-proxy==0.15.2'

WORKDIR /srv
COPY mcp_simple.sh /srv/mcp_simple.sh
# Same uid as the advanced server so both can write the shared log volume.
RUN chmod +x /srv/mcp_simple.sh && mkdir -p /var/log/mcp && \
    adduser -D -u 10001 mcp && chown -R mcp:mcp /var/log/mcp /srv

COPY entrypoint.sh /srv/entrypoint.sh
RUN chmod +x /srv/entrypoint.sh

ENV MCP_LOG_FILE=/var/log/mcp/simple.jsonl \
    MCP_HTTP_PORT=8000 \
    MCP_ALLOWED_HOSTS=localhost,127.0.0.1,localhost:8000,127.0.0.1:8000,localhost:8809,127.0.0.1:8809,mcp-simple:8000,mcp-simple

EXPOSE 8000
USER mcp

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["/srv/entrypoint.sh"]
