-- ---------------------------------------------------------------------------
-- Schemas = INTERLIS "topics". One schema per topic, so that the boundary
-- between topics is visible in the object names and grantable on its own.
--
--   code   domains / code lists (INTERLIS DOMAIN + enumerations)
--   au     administrative units        (topic: AdministrativeUnits)
--   pa     postal addressing           (topic: PostalAddressing)
--   gwr    building & dwelling register(topic: BuildingsAndDwellings)
--   meta   dataset provenance & load log (not an INTERLIS topic; housekeeping)
--   stage  transient raw loads, owner-only, truncated on every run
--   api    read-only, label-joined views -- the only surface the MCP services
--          are expected to use
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

CREATE SCHEMA IF NOT EXISTS code  AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS au    AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS pa    AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS gwr   AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS meta  AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS stage AUTHORIZATION geo_owner;
CREATE SCHEMA IF NOT EXISTS api   AUTHORIZATION geo_owner;

COMMENT ON SCHEMA code  IS 'Code lists / domains, loaded from the official GWR Merkmalskatalog plus a few static lists.';
COMMENT ON SCHEMA au    IS 'Administrative units (swissBOUNDARIES3D): country, canton, district, municipality.';
COMMENT ON SCHEMA pa    IS 'Postal addressing (Amtliches Ortschaftenverzeichnis): localities and PLZ perimeters.';
COMMENT ON SCHEMA gwr   IS 'Federal Register of Buildings and Dwellings (GWR/MADD): buildings, entrances, dwellings, heating systems, streets.';
COMMENT ON SCHEMA meta  IS 'Which dataset was loaded from where, under which licence, when.';
COMMENT ON SCHEMA stage IS 'Transient staging tables for raw ogr2ogr / COPY output. Truncated by every loader run.';
COMMENT ON SCHEMA api   IS 'Read-only views with code values resolved to labels. The intended entry point for MCP clients.';

-- The loader runs as geo_owner and should never have to qualify stage tables.
ALTER ROLE geo_owner SET search_path = stage, gwr, au, pa, code, meta, public;
ALTER ROLE geo_reader SET search_path = api, gwr, au, pa, code, meta, public;
