-- ---------------------------------------------------------------------------
-- Grants. geo_reader gets SELECT and nothing else, and never sees stage.
--
-- The default privileges clause matters: the loader creates staging tables and
-- could otherwise hand the reader access to raw, unconstrained data by
-- accident.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

GRANT USAGE ON SCHEMA code, au, pa, gwr, meta, api TO geo_reader;
-- stage deliberately omitted: the reader must not see raw loads.
REVOKE ALL ON SCHEMA stage FROM geo_reader;

GRANT SELECT ON ALL TABLES    IN SCHEMA code, au, pa, gwr, meta, api TO geo_reader;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA meta TO geo_reader;

-- Anything geo_owner creates in these schemas later is readable too...
ALTER DEFAULT PRIVILEGES FOR ROLE geo_owner IN SCHEMA code, au, pa, gwr, meta, api
    GRANT SELECT ON TABLES TO geo_reader;
-- ...but not in stage.
ALTER DEFAULT PRIVILEGES FOR ROLE geo_owner IN SCHEMA stage
    REVOKE ALL ON TABLES FROM geo_reader;

GRANT EXECUTE ON FUNCTION code.refresh_domains()   TO geo_owner;
GRANT EXECUTE ON FUNCTION meta.schritt_start(text, text) TO geo_owner;
GRANT EXECUTE ON FUNCTION meta.schritt_ende(bigint, text, bigint, text) TO geo_owner;

-- The reader is additionally capped by the role-level settings in 10_roles.sql
-- (default_transaction_read_only, statement_timeout). Belt and braces: it owns
-- nothing, so even a successful injection has nothing to drop.

\echo '--- role privileges ---'
SELECT grantee, table_schema, count(*) AS tables, string_agg(DISTINCT privilege_type, ',') AS privs
  FROM information_schema.table_privileges
 WHERE grantee IN ('geo_reader','geo_owner')
 GROUP BY 1, 2 ORDER BY 1, 2;
