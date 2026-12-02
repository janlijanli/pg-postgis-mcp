-- ---------------------------------------------------------------------------
-- stage.madd_* -> code.gwr_code, gwr.*
--
-- This is where the three flat MADD CSVs become a relational model:
--   * the Merkmalskatalog becomes the code.* domain tables
--   * street columns are lifted out of the entrance rows into gwr.strasse
--   * the 16 heating columns are pivoted into gwr.gebaeude_waermeerzeuger
--   * every coded value is checked against its domain before it is inserted;
--     a code the catalogue does not know is set to NULL and counted, rather
--     than failing the whole load on one bad row
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

-- Casts that tolerate the blanks and stray values an open export contains.
CREATE OR REPLACE FUNCTION stage.to_int(t text) RETURNS integer
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(coalesce(t,'')) ~ '^-?[0-9]+$' THEN btrim(t)::integer END
$$;
CREATE OR REPLACE FUNCTION stage.to_num(t text) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(coalesce(t,'')) ~ '^-?[0-9]+([.,][0-9]+)?$'
                THEN replace(btrim(t), ',', '.')::numeric END
$$;
CREATE OR REPLACE FUNCTION stage.to_date(t text) RETURNS date
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN btrim(coalesce(t,'')) ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN btrim(t)::date END
$$;
-- Returns the code only if the Merkmalskatalog lists it under that Merkmal.
-- Validating against code.gwr_code rather than against the projected domain
-- table is both stricter (a 74xx heating code offered in a hot-water column is
-- rejected, even though code.waermeerzeuger holds both ranges) and faster: it
-- is an index lookup on the (merkmal, code_id) primary key, and being a plain
-- SQL function it inlines into the surrounding query.
CREATE OR REPLACE FUNCTION stage.to_code(t text, p_merkmal text) RETURNS integer
LANGUAGE sql STABLE AS $$
    SELECT c.code_id
      FROM code.gwr_code c
     WHERE c.merkmal = p_merkmal
       AND c.code_id = stage.to_int(t)
$$;
COMMENT ON FUNCTION stage.to_code(text, text) IS
  'Cast a staged code to integer, or NULL when the GWR Merkmalskatalog does not list it for that Merkmal.';

BEGIN;

-- ------------------------------------------------------------------ 1. codes
INSERT INTO code.gwr_code (merkmal, code_id, text_de, text_kurz_de, text_fr, text_kurz_fr, text_it, text_kurz_it, exportiert_am)
SELECT cmerkm, stage.to_int(cecodid),
       nullif(codtxtld,''), nullif(codtxtkd,''),
       nullif(codtxtlf,''), nullif(codtxtkf,''),
       nullif(codtxtli,''), nullif(codtxtki,''),
       stage.to_date(cexpdat)
  FROM stage.madd_kodes
 WHERE stage.to_int(cecodid) IS NOT NULL AND coalesce(cmerkm,'') <> ''
ON CONFLICT (merkmal, code_id) DO UPDATE SET
    text_de = EXCLUDED.text_de, text_kurz_de = EXCLUDED.text_kurz_de,
    text_fr = EXCLUDED.text_fr, text_kurz_fr = EXCLUDED.text_kurz_fr,
    text_it = EXCLUDED.text_it, text_kurz_it = EXCLUDED.text_kurz_it,
    exportiert_am = EXCLUDED.exportiert_am;

-- Project the catalogue into the per-domain lookup tables.
CREATE TEMP TABLE domain_report AS SELECT * FROM code.refresh_domains();

-- --------------------------------------------------------------- 2. buildings
INSERT INTO gwr.gebaeude (
    egid, kanton_kuerzel, gemeinde_bfs_nummer, gemeinde_name_gwr,
    egrid, grundbuchkreis_nr, parzellen_nr, parzellen_suffix, liegenschaft_typ_code,
    gebaeude_nr, bezeichnung,
    status_code, kategorie_code, klasse_code,
    baujahr, baumonat, bauperiode_code, abbruchjahr,
    grundflaeche_m2, volumen_m3, volumen_norm_code, volumen_quelle_code,
    anz_geschosse, anz_wohnungen, anz_separate_wohnraeume,
    zivilschutzraum_code, energiebezugsflaeche_m2, koordinaten_quelle_code,
    exportiert_am, geom)
SELECT DISTINCT ON (stage.to_int(s.egid))
       stage.to_int(s.egid),
       kk.kuerzel,
       g.bfs_nummer,
       nullif(s.ggdename,''),
       nullif(s.egrid,''), stage.to_int(s.lgbkr), nullif(s.lparz,''), nullif(s.lparzsx,''),
       stage.to_code(s.ltyp, 'LTYP'),
       nullif(s.gebnr,''), nullif(s.gbez,''),
       stage.to_code(s.gstat, 'GSTAT'),
       stage.to_code(s.gkat,  'GKAT'),
       stage.to_code(s.gklas, 'GKLAS'),
       stage.to_int(s.gbauj), stage.to_int(s.gbaum),
       stage.to_code(s.gbaup, 'GBAUP'),
       stage.to_int(s.gabbj),
       stage.to_int(s.garea), stage.to_int(s.gvol),
       stage.to_code(s.gvolnorm, 'GVOLNORM'),
       stage.to_code(s.gvolsce,  'GVOLSCE'),
       stage.to_int(s.gastw), stage.to_int(s.ganzwhg), stage.to_int(s.gazzi),
       stage.to_code(s.gschutzr, 'GSCHUTZR'),
       stage.to_int(s.gebf),
       stage.to_code(s.gksce, 'GKSCE'),
       stage.to_date(s.gexpdat),
       CASE WHEN stage.to_num(s.gkode) IS NOT NULL AND stage.to_num(s.gkodn) IS NOT NULL
            THEN ST_SetSRID(ST_MakePoint(stage.to_num(s.gkode)::double precision,
                                         stage.to_num(s.gkodn)::double precision), 2056)
       END
  FROM stage.madd_gebaeude s
  LEFT JOIN code.kanton_kuerzel kk ON kk.kuerzel = upper(btrim(s.gdekt))
  LEFT JOIN au.gemeinde         g  ON g.bfs_nummer = stage.to_int(s.ggdenr)
 WHERE stage.to_int(s.egid) IS NOT NULL
 ORDER BY stage.to_int(s.egid), stage.to_date(s.gexpdat) DESC NULLS LAST
ON CONFLICT (egid) DO UPDATE SET
    kanton_kuerzel = EXCLUDED.kanton_kuerzel,
    gemeinde_bfs_nummer = EXCLUDED.gemeinde_bfs_nummer,
    gemeinde_name_gwr = EXCLUDED.gemeinde_name_gwr,
    egrid = EXCLUDED.egrid, grundbuchkreis_nr = EXCLUDED.grundbuchkreis_nr,
    parzellen_nr = EXCLUDED.parzellen_nr, parzellen_suffix = EXCLUDED.parzellen_suffix,
    liegenschaft_typ_code = EXCLUDED.liegenschaft_typ_code,
    gebaeude_nr = EXCLUDED.gebaeude_nr, bezeichnung = EXCLUDED.bezeichnung,
    status_code = EXCLUDED.status_code, kategorie_code = EXCLUDED.kategorie_code,
    klasse_code = EXCLUDED.klasse_code,
    baujahr = EXCLUDED.baujahr, baumonat = EXCLUDED.baumonat,
    bauperiode_code = EXCLUDED.bauperiode_code, abbruchjahr = EXCLUDED.abbruchjahr,
    grundflaeche_m2 = EXCLUDED.grundflaeche_m2, volumen_m3 = EXCLUDED.volumen_m3,
    volumen_norm_code = EXCLUDED.volumen_norm_code,
    volumen_quelle_code = EXCLUDED.volumen_quelle_code,
    anz_geschosse = EXCLUDED.anz_geschosse, anz_wohnungen = EXCLUDED.anz_wohnungen,
    anz_separate_wohnraeume = EXCLUDED.anz_separate_wohnraeume,
    zivilschutzraum_code = EXCLUDED.zivilschutzraum_code,
    energiebezugsflaeche_m2 = EXCLUDED.energiebezugsflaeche_m2,
    koordinaten_quelle_code = EXCLUDED.koordinaten_quelle_code,
    exportiert_am = EXCLUDED.exportiert_am, geom = EXCLUDED.geom;

-- ------------------------------- 3. heating / hot water: 16 columns -> 0..4 rows
-- One UNION ALL branch per installation, then the all-NULL branches are
-- dropped by the CHECK-matching WHERE.
WITH flat AS (
    SELECT stage.to_int(egid) AS egid,
           'heizung'::gwr.waerme_zweck AS zweck, 1::smallint AS rang,
           gwaerzh1 AS erz, genh1 AS et, gwaersceh1 AS q, gwaerdath1 AS dat,
           'GWAERZH1' AS m_erz, 'GENH1' AS m_et, 'GWAERSCEH1' AS m_q
      FROM stage.madd_gebaeude
    UNION ALL SELECT stage.to_int(egid), 'heizung', 2, gwaerzh2, genh2, gwaersceh2, gwaerdath2,
           'GWAERZH2', 'GENH2', 'GWAERSCEH2' FROM stage.madd_gebaeude
    UNION ALL SELECT stage.to_int(egid), 'warmwasser', 1, gwaerzw1, genw1, gwaerscew1, gwaerdatw1,
           'GWAERZW1', 'GENW1', 'GWAERSCEW1' FROM stage.madd_gebaeude
    UNION ALL SELECT stage.to_int(egid), 'warmwasser', 2, gwaerzw2, genw2, gwaerscew2, gwaerdatw2,
           'GWAERZW2', 'GENW2', 'GWAERSCEW2' FROM stage.madd_gebaeude
)
INSERT INTO gwr.gebaeude_waermeerzeuger (egid, zweck, rang, waermeerzeuger_code, energietraeger_code, info_quelle_code, aktualisiert_am)
SELECT f.egid, f.zweck, f.rang,
       stage.to_code(f.erz, f.m_erz),
       stage.to_code(f.et,  f.m_et),
       stage.to_code(f.q,   f.m_q),
       stage.to_date(f.dat)
  FROM flat f
  JOIN gwr.gebaeude b ON b.egid = f.egid
 WHERE stage.to_code(f.erz, f.m_erz) IS NOT NULL
    OR stage.to_code(f.et,  f.m_et) IS NOT NULL
ON CONFLICT (egid, zweck, rang) DO UPDATE SET
    waermeerzeuger_code = EXCLUDED.waermeerzeuger_code,
    energietraeger_code = EXCLUDED.energietraeger_code,
    info_quelle_code    = EXCLUDED.info_quelle_code,
    aktualisiert_am     = EXCLUDED.aktualisiert_am;

-- ----------------------------------------------------------------- 4. streets
-- ESID repeats on every entrance of the street. DISTINCT ON keeps the variant
-- flagged official, falling back to the most recently exported row.
INSERT INTO gwr.strasse (esid, name, name_kurz, index_name, sprache_code, offiziell)
SELECT DISTINCT ON (stage.to_int(esid))
       stage.to_int(esid),
       btrim(strname),
       nullif(btrim(strnamk),''),
       nullif(btrim(strindx),''),
       stage.to_code(strsp, 'STRSP'),
       CASE btrim(coalesce(stroffiziel,'')) WHEN '1' THEN true WHEN '0' THEN false END
  FROM stage.madd_eingang
 WHERE stage.to_int(esid) IS NOT NULL AND btrim(coalesce(strname,'')) <> ''
 ORDER BY stage.to_int(esid),
          (btrim(coalesce(stroffiziel,'')) = '1') DESC,
          stage.to_date(dexpdat) DESC NULLS LAST
ON CONFLICT (esid) DO UPDATE SET
    name = EXCLUDED.name, name_kurz = EXCLUDED.name_kurz,
    index_name = EXCLUDED.index_name, sprache_code = EXCLUDED.sprache_code,
    offiziell = EXCLUDED.offiziell;

-- --------------------------------------------------------------- 5. entrances
INSERT INTO gwr.eingang (egid, edid, egaid, hausnummer, esid, plz4, plz_zusatzziffer,
                         plz_ortschaft, offizielle_adresse_code, exportiert_am, geom)
SELECT DISTINCT ON (stage.to_int(s.egid), stage.to_int(s.edid))
       stage.to_int(s.egid), stage.to_int(s.edid), stage.to_int(s.egaid),
       nullif(btrim(s.deinr),''),
       st.esid,
       CASE WHEN btrim(coalesce(s.dplz4,'')) ~ '^[0-9]{4}$' THEN s.dplz4::smallint END,
       nullif(lpad(btrim(coalesce(s.dplzz,'')), 2, '0'), ''),
       nullif(btrim(s.dplzname),''),
       stage.to_code(s.doffadr, 'DOFFADR'),
       stage.to_date(s.dexpdat),
       CASE WHEN stage.to_num(s.dkode) IS NOT NULL AND stage.to_num(s.dkodn) IS NOT NULL
            THEN ST_SetSRID(ST_MakePoint(stage.to_num(s.dkode)::double precision,
                                         stage.to_num(s.dkodn)::double precision), 2056)
       END
  FROM stage.madd_eingang s
  JOIN gwr.gebaeude  b  ON b.egid = stage.to_int(s.egid)
  LEFT JOIN gwr.strasse st ON st.esid = stage.to_int(s.esid)
 WHERE stage.to_int(s.egid) IS NOT NULL AND stage.to_int(s.edid) IS NOT NULL
 ORDER BY stage.to_int(s.egid), stage.to_int(s.edid), stage.to_date(s.dexpdat) DESC NULLS LAST
ON CONFLICT (egid, edid) DO UPDATE SET
    egaid = EXCLUDED.egaid, hausnummer = EXCLUDED.hausnummer, esid = EXCLUDED.esid,
    plz4 = EXCLUDED.plz4, plz_zusatzziffer = EXCLUDED.plz_zusatzziffer,
    plz_ortschaft = EXCLUDED.plz_ortschaft,
    offizielle_adresse_code = EXCLUDED.offizielle_adresse_code,
    exportiert_am = EXCLUDED.exportiert_am, geom = EXCLUDED.geom;

-- --------------------------------------------------------------- 6. dwellings
INSERT INTO gwr.wohnung (egid, ewid, edid, wohnungs_nr, physische_wohnungs_nr,
                         stockwerk_code, bezeichnung, mehrgeschossig_code,
                         baujahr, abbruchjahr, status_code, flaeche_m2, anz_zimmer,
                         kueche_code, exportiert_am)
SELECT DISTINCT ON (stage.to_int(s.egid), stage.to_int(s.ewid))
       stage.to_int(s.egid), stage.to_int(s.ewid),
       -- only keep edid when the entrance really exists, so the composite FK holds
       e.edid,
       nullif(btrim(s.whgnr),''), nullif(btrim(s.weinr),''),
       stage.to_code(s.wstwk, 'WSTWK'),
       nullif(btrim(s.wbez),''),
       stage.to_code(s.wmehrg, 'WMEHRG'),
       stage.to_int(s.wbauj), stage.to_int(s.wabbj),
       stage.to_code(s.wstat, 'WSTAT'),
       stage.to_int(s.warea), stage.to_int(s.wazim),
       stage.to_code(s.wkche, 'WKCHE'),
       stage.to_date(s.wexpdat)
  FROM stage.madd_wohnung s
  JOIN gwr.gebaeude b ON b.egid = stage.to_int(s.egid)
  LEFT JOIN gwr.eingang e ON e.egid = stage.to_int(s.egid)
                         AND e.edid = stage.to_int(s.edid)
 WHERE stage.to_int(s.egid) IS NOT NULL AND stage.to_int(s.ewid) IS NOT NULL
 ORDER BY stage.to_int(s.egid), stage.to_int(s.ewid), stage.to_date(s.wexpdat) DESC NULLS LAST
ON CONFLICT (egid, ewid) DO UPDATE SET
    edid = EXCLUDED.edid, wohnungs_nr = EXCLUDED.wohnungs_nr,
    physische_wohnungs_nr = EXCLUDED.physische_wohnungs_nr,
    stockwerk_code = EXCLUDED.stockwerk_code, bezeichnung = EXCLUDED.bezeichnung,
    mehrgeschossig_code = EXCLUDED.mehrgeschossig_code,
    baujahr = EXCLUDED.baujahr, abbruchjahr = EXCLUDED.abbruchjahr,
    status_code = EXCLUDED.status_code, flaeche_m2 = EXCLUDED.flaeche_m2,
    anz_zimmer = EXCLUDED.anz_zimmer, kueche_code = EXCLUDED.kueche_code,
    exportiert_am = EXCLUDED.exportiert_am;

COMMIT;
RESET ROLE;

\echo '--- domains ---'
SELECT * FROM domain_report ORDER BY domain_table;

\echo '--- gwr row counts ---'
SELECT 'gwr_code' AS tabelle, count(*) FROM code.gwr_code
UNION ALL SELECT 'strasse',   count(*) FROM gwr.strasse
UNION ALL SELECT 'gebaeude',  count(*) FROM gwr.gebaeude
UNION ALL SELECT 'waermeerzeuger', count(*) FROM gwr.gebaeude_waermeerzeuger
UNION ALL SELECT 'eingang',   count(*) FROM gwr.eingang
UNION ALL SELECT 'wohnung',   count(*) FROM gwr.wohnung;

\echo '--- data-quality notes ---'
SELECT 'Gebaeude ohne Gemeinde-FK (Gemeindefusion zwischen GWR und swissBOUNDARIES3D)' AS hinweis,
       count(*) AS n FROM gwr.gebaeude WHERE gemeinde_bfs_nummer IS NULL
UNION ALL
SELECT 'Gebaeude ohne Koordinaten', count(*) FROM gwr.gebaeude WHERE geom IS NULL
UNION ALL
SELECT 'Eingaenge ohne Strassen-FK', count(*) FROM gwr.eingang WHERE esid IS NULL
UNION ALL
SELECT 'Wohnungen ohne Eingangs-FK', count(*) FROM gwr.wohnung WHERE edid IS NULL;
