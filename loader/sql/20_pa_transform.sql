-- ---------------------------------------------------------------------------
-- stage.plz_* (written by ogr2ogr) -> pa.*
-- Localities first, then the perimeters that reference them.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;
BEGIN;

INSERT INTO pa.ortschaft (localityid, name, kurzname, indexname, sprache, status, gueltig_ab, geaendert_am, geom)
SELECT localityid, name, shortname, indexname, language, status,
       validity, modified,
       ST_Multi(ST_Force2D(geom))::geometry(MultiPolygon, 2056)
  FROM stage.plz_locality
ON CONFLICT (localityid) DO UPDATE SET
    name = EXCLUDED.name, kurzname = EXCLUDED.kurzname, indexname = EXCLUDED.indexname,
    sprache = EXCLUDED.sprache, status = EXCLUDED.status,
    gueltig_ab = EXCLUDED.gueltig_ab, geaendert_am = EXCLUDED.geaendert_am, geom = EXCLUDED.geom;

-- A handful of perimeters reference a locality that is not in the locality
-- shapefile (shared perimeters along canton borders). They are dropped rather
-- than loaded with a dangling key; the count is reported below.
INSERT INTO pa.plz_perimeter (zip_id, plz4, zusatzziffer, status, localityid, geaendert_am, geom)
SELECT z.zip_id, z.zip4::smallint, nullif(btrim(z.additional), ''), z.status,
       z.fk_localit, z.modified,
       ST_Multi(ST_Force2D(z.geom))::geometry(MultiPolygon, 2056)
  FROM stage.plz_zip z
  JOIN pa.ortschaft o ON o.localityid = z.fk_localit
 WHERE z.zip4 ~ '^[0-9]{4}$'
ON CONFLICT (zip_id) DO UPDATE SET
    plz4 = EXCLUDED.plz4, zusatzziffer = EXCLUDED.zusatzziffer, status = EXCLUDED.status,
    localityid = EXCLUDED.localityid, geaendert_am = EXCLUDED.geaendert_am, geom = EXCLUDED.geom;

COMMIT;
RESET ROLE;

\echo '--- pa row counts (and perimeters skipped for a missing locality) ---'
SELECT 'ortschaft' AS tabelle, count(*)::text AS n FROM pa.ortschaft
UNION ALL SELECT 'plz_perimeter', count(*)::text FROM pa.plz_perimeter
UNION ALL SELECT 'uebersprungen', (
    SELECT count(*)::text FROM stage.plz_zip z
     WHERE NOT EXISTS (SELECT 1 FROM pa.ortschaft o WHERE o.localityid = z.fk_localit));
