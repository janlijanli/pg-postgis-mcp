# python:3.13-slim is multi-arch (amd64 + arm64). psycopg[binary] ships its own
# libpq wheel, so no build toolchain and no system postgres client is needed.
FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /srv

COPY requirements.txt /srv/requirements.txt
RUN pip install --no-cache-dir -r /srv/requirements.txt

COPY server.py db.py logging_setup.py /srv/

RUN mkdir -p /var/log/mcp && \
    useradd --create-home --uid 10001 mcp && \
    chown -R mcp:mcp /var/log/mcp /srv
USER mcp

ENV MCP_TRANSPORT=streamable-http \
    MCP_HTTP_HOST=0.0.0.0 \
    MCP_HTTP_PORT=8000 \
    MCP_HTTP_PATH=/mcp \
    MCP_LOG_DIR=/var/log/mcp

EXPOSE 8000
CMD ["python", "-u", "server.py"]
