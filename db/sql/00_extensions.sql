-- ---------------------------------------------------------------------------
-- Extensions. Runs as the superuser created by the image entrypoint, in the
-- database named by POSTGRES_DB. This is the only script that needs superuser.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS postgis;             -- geometry, spatial indexes, ST_*
CREATE EXTENSION IF NOT EXISTS postgis_topology;    -- topology schema (requested; unused by the loader)
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;       -- used by postgis_tiger_geocoder-style matching, and by api address search
CREATE EXTENSION IF NOT EXISTS unaccent;            -- accent-insensitive street/place search
CREATE EXTENSION IF NOT EXISTS pg_trgm;             -- trigram indexes for fuzzy name search

-- postgis_raster is deliberately NOT installed: none of the datasets in this
-- playground are rasters, and it pulls in out-db raster handling we do not want
-- exposed to a read-only role. Uncomment if you add a raster dataset.
-- CREATE EXTENSION IF NOT EXISTS postgis_raster;

SELECT postgis_full_version();

-- unaccent() is STABLE, not IMMUTABLE, so it cannot be used in an index
-- expression directly. Wrapping it with an explicit dictionary makes it
-- genuinely immutable (the usual PostgreSQL idiom).
CREATE OR REPLACE FUNCTION public.immutable_unaccent(text)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $$ SELECT public.unaccent('public.unaccent'::regdictionary, $1) $$;
COMMENT ON FUNCTION public.immutable_unaccent(text) IS
  'IMMUTABLE wrapper around unaccent(), for use in index expressions.';
GRANT EXECUTE ON FUNCTION public.immutable_unaccent(text) TO PUBLIC;
