# No pip install at all: the viewer is standard-library Python, so this image is
# the base plus two files. Keeps it small and keeps arm64 trivial.
FROM python:3.13-slim

WORKDIR /srv
COPY app.py /srv/app.py
COPY static/ /srv/static/

RUN useradd --create-home --uid 10001 mcp
USER mcp

ENV MCP_LOG_DIR=/var/log/mcp \
    VIEWER_PORT=8000

EXPOSE 8000
CMD ["python", "-u", "app.py"]
