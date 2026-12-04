# GDAL's own Alpine image: multi-arch (amd64 + arm64), and it already carries
# ogr2ogr with the PostgreSQL and GPKG/Shapefile drivers plus unzip.
# Pinned: alpine-small-latest is a development build of the next GDAL.
FROM ghcr.io/osgeo/gdal:alpine-small-3.12.4

# psql for the CSV COPY and the transform SQL, curl for the downloads --
# neither is in alpine-small.
RUN apk add --no-cache postgresql17-client curl ca-certificates tzdata

WORKDIR /srv
COPY load.sh /srv/load.sh
COPY sql/    /srv/sql/
RUN chmod +x /srv/load.sh

ENV CACHE_DIR=/cache \
    WORK_DIR=/tmp/geo-work

ENTRYPOINT ["/srv/load.sh"]
