-- ---------------------------------------------------------------------------
-- stage.sb3d_* (written by ogr2ogr) -> au.*
--
-- Loaded parent-first so the foreign keys hold at every step. Re-runnable:
-- upserts rather than truncate, because gwr.gebaeude references au.gemeinde.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;
BEGIN;

INSERT INTO au.landesgebiet (icc, name, objektart, landesflaeche_ha, see_flaeche_ha, einwohnerzahl, uuid, geom)
SELECT icc, name, objektart, landesflaeche, see_flaeche, einwohnerzahl, uuid,
       ST_Multi(ST_Force2D(geom))::geometry(MultiPolygon, 2056)
  FROM stage.sb3d_landesgebiet
ON CONFLICT (icc) DO UPDATE SET
    name = EXCLUDED.name, objektart = EXCLUDED.objektart,
    landesflaeche_ha = EXCLUDED.landesflaeche_ha, see_flaeche_ha = EXCLUDED.see_flaeche_ha,
    einwohnerzahl = EXCLUDED.einwohnerzahl, uuid = EXCLUDED.uuid, geom = EXCLUDED.geom;

INSERT INTO au.kanton (kantonsnummer, kuerzel, name, icc, kantonsflaeche_ha, see_flaeche_ha, einwohnerzahl, uuid, geom)
SELECT k.kantonsnummer, kk.kuerzel, k.name, k.icc,
       k.kantonsflaeche, k.see_flaeche, k.einwohnerzahl, k.uuid,
       ST_Multi(ST_Force2D(k.geom))::geometry(MultiPolygon, 2056)
  FROM stage.sb3d_kantonsgebiet k
  JOIN code.kanton_kuerzel kk ON kk.kantonsnummer = k.kantonsnummer
ON CONFLICT (kantonsnummer) DO UPDATE SET
    name = EXCLUDED.name, icc = EXCLUDED.icc,
    kantonsflaeche_ha = EXCLUDED.kantonsflaeche_ha, see_flaeche_ha = EXCLUDED.see_flaeche_ha,
    einwohnerzahl = EXCLUDED.einwohnerzahl, uuid = EXCLUDED.uuid, geom = EXCLUDED.geom;

INSERT INTO au.bezirk (bezirksnummer, name, kantonsnummer, bezirksflaeche_ha, see_flaeche_ha, einwohnerzahl, uuid, geom)
SELECT bezirksnummer, name, kantonsnummer, bezirksflaeche, see_flaeche, einwohnerzahl, uuid,
       ST_Multi(ST_Force2D(geom))::geometry(MultiPolygon, 2056)
  FROM stage.sb3d_bezirksgebiet
ON CONFLICT (bezirksnummer) DO UPDATE SET
    name = EXCLUDED.name, kantonsnummer = EXCLUDED.kantonsnummer,
    bezirksflaeche_ha = EXCLUDED.bezirksflaeche_ha, see_flaeche_ha = EXCLUDED.see_flaeche_ha,
    einwohnerzahl = EXCLUDED.einwohnerzahl, uuid = EXCLUDED.uuid, geom = EXCLUDED.geom;

INSERT INTO au.gemeinde (bfs_nummer, name, bezirksnummer, kantonsnummer, objektart, shn, hist_nr,
                         gem_flaeche_ha, see_flaeche_ha, einwohnerzahl, uuid, geom)
SELECT bfs_nummer, name, bezirksnummer, kantonsnummer, objektart, shn, hist_nr,
       gem_flaeche, see_flaeche, einwohnerzahl, uuid,
       ST_Multi(ST_Force2D(geom))::geometry(MultiPolygon, 2056)
  FROM stage.sb3d_hoheitsgebiet
ON CONFLICT (bfs_nummer) DO UPDATE SET
    name = EXCLUDED.name, bezirksnummer = EXCLUDED.bezirksnummer,
    kantonsnummer = EXCLUDED.kantonsnummer, objektart = EXCLUDED.objektart,
    shn = EXCLUDED.shn, hist_nr = EXCLUDED.hist_nr,
    gem_flaeche_ha = EXCLUDED.gem_flaeche_ha, see_flaeche_ha = EXCLUDED.see_flaeche_ha,
    einwohnerzahl = EXCLUDED.einwohnerzahl, uuid = EXCLUDED.uuid, geom = EXCLUDED.geom;

COMMIT;
RESET ROLE;

\echo '--- au row counts ---'
SELECT 'landesgebiet' AS tabelle, count(*) FROM au.landesgebiet
UNION ALL SELECT 'kanton',   count(*) FROM au.kanton
UNION ALL SELECT 'bezirk',   count(*) FROM au.bezirk
UNION ALL SELECT 'gemeinde', count(*) FROM au.gemeinde;
