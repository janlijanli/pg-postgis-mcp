-- ---------------------------------------------------------------------------
-- Roles.
--
--   geo_owner   owns every schema and table. The loader connects as this role.
--               NOT a superuser, NOCREATEDB, NOCREATEROLE.
--   geo_reader  SELECT only. Both MCP services connect as this role.
--
-- Passwords come from the environment (see .env.example). The entrypoint
-- substitutes them via psql variables set in 99_bootstrap.sh.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'geo_owner') THEN
    CREATE ROLE geo_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'geo_reader') THEN
    CREATE ROLE geo_reader LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
  END IF;
END $$;

ALTER ROLE geo_owner  PASSWORD :'owner_password';
ALTER ROLE geo_reader PASSWORD :'reader_password';

-- No statement should ever take minutes on a playground this size. A runaway
-- ST_Intersects from an LLM-written query gets cut off instead of pinning a Pi.
ALTER ROLE geo_reader SET statement_timeout        = '30s';
ALTER ROLE geo_reader SET idle_in_transaction_session_timeout = '60s';
ALTER ROLE geo_reader SET default_transaction_read_only = on;
ALTER ROLE geo_owner  SET statement_timeout        = '30min';

-- Nobody gets to create objects in public.
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT  USAGE ON SCHEMA public TO geo_owner, geo_reader;

GRANT CONNECT ON DATABASE :"db_name" TO geo_owner, geo_reader;

-- PostGIS puts spatial_ref_sys in public; the reader needs it for ST_Transform.
GRANT SELECT ON TABLE public.spatial_ref_sys TO geo_owner, geo_reader;
GRANT SELECT ON TABLE public.geometry_columns TO geo_owner, geo_reader;
GRANT SELECT ON TABLE public.geography_columns TO geo_owner, geo_reader;
