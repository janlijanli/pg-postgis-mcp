-- ---------------------------------------------------------------------------
-- Schema api: the surface the MCP servers query.
--
-- Normalisation is good for the database and awkward for a language model: an
-- LLM asked "how many oil-heated buildings in Basel" should not have to know
-- that 7430 means oil. These views resolve every code to its German label (the
-- French/Italian labels stay one join away in code.*), flatten the
-- municipality/district/canton hierarchy onto each row, and add WGS84
-- longitude/latitude next to the LV95 geometry.
--
-- Everything here is a plain view, so there is nothing to refresh after a load.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

CREATE VIEW api.kanton AS
SELECT k.kantonsnummer, k.kuerzel, k.name,
       k.einwohnerzahl, k.kantonsflaeche_ha, k.see_flaeche_ha,
       k.geom
  FROM au.kanton k;
COMMENT ON VIEW api.kanton IS 'Cantons with their two-letter abbreviation. geom: MultiPolygon, EPSG:2056.';

CREATE VIEW api.bezirk AS
SELECT b.bezirksnummer, b.name, b.kantonsnummer, k.kuerzel AS kanton_kuerzel, k.name AS kanton_name,
       b.einwohnerzahl, b.bezirksflaeche_ha, b.geom
  FROM au.bezirk b JOIN au.kanton k USING (kantonsnummer);
COMMENT ON VIEW api.bezirk IS 'Districts with their canton denormalised onto the row.';

CREATE VIEW api.gemeinde AS
SELECT g.bfs_nummer, g.name, g.objektart,
       g.bezirksnummer, b.name AS bezirk_name,
       g.kantonsnummer, k.kuerzel AS kanton_kuerzel, k.name AS kanton_name,
       g.einwohnerzahl, g.gem_flaeche_ha, g.see_flaeche_ha, g.geom
  FROM au.gemeinde g
  LEFT JOIN au.bezirk b ON b.bezirksnummer = g.bezirksnummer
  LEFT JOIN au.kanton k ON k.kantonsnummer = g.kantonsnummer;
COMMENT ON VIEW api.gemeinde IS 'Municipalities with district and canton denormalised onto the row. bezirk_name is NULL in the nine cantons without districts. Filter objektart = ''Gemeindegebiet'' for real municipalities.';

CREATE VIEW api.plz AS
SELECT p.zip_id, p.plz4, p.zusatzziffer,
       (p.plz4::text || coalesce(p.zusatzziffer, '')) AS plz6,
       o.localityid, o.name AS ortschaft, o.sprache, p.status, p.geom
  FROM pa.plz_perimeter p JOIN pa.ortschaft o USING (localityid);
COMMENT ON VIEW api.plz IS 'Postcode perimeters with their locality name.';

CREATE VIEW api.gebaeude AS
SELECT b.egid,
       b.gemeinde_bfs_nummer, coalesce(g.name, b.gemeinde_name_gwr) AS gemeinde,
       b.kanton_kuerzel, kk.name_de AS kanton,
       b.egrid, b.parzellen_nr, b.gebaeude_nr, b.bezeichnung,
       b.status_code,    st.bez_de  AS status,
       b.kategorie_code, kat.bez_de AS kategorie,
       b.klasse_code,    kl.bez_de  AS klasse,
       b.baujahr, b.baumonat,
       b.bauperiode_code, bp.bez_de AS bauperiode,
       b.abbruchjahr,
       b.grundflaeche_m2, b.volumen_m3, b.energiebezugsflaeche_m2,
       b.anz_geschosse, b.anz_wohnungen, b.anz_separate_wohnraeume,
       jn.bez_de AS zivilschutzraum,
       kq.bez_de AS koordinaten_quelle,
       b.exportiert_am,
       b.geom,
       ST_X(b.geom) AS e_lv95, ST_Y(b.geom) AS n_lv95,
       ST_X(ST_Transform(b.geom, 4326)) AS lon, ST_Y(ST_Transform(b.geom, 4326)) AS lat
  FROM gwr.gebaeude b
  LEFT JOIN au.gemeinde            g   ON g.bfs_nummer = b.gemeinde_bfs_nummer
  LEFT JOIN code.kanton_kuerzel    kk  ON kk.kuerzel   = b.kanton_kuerzel
  LEFT JOIN code.gebaeude_status   st  ON st.code_id   = b.status_code
  LEFT JOIN code.gebaeude_kategorie kat ON kat.code_id = b.kategorie_code
  LEFT JOIN code.gebaeude_klasse   kl  ON kl.code_id   = b.klasse_code
  LEFT JOIN code.bauperiode        bp  ON bp.code_id   = b.bauperiode_code
  LEFT JOIN code.ja_nein           jn  ON jn.code_id   = b.zivilschutzraum_code
  LEFT JOIN code.koordinaten_quelle kq ON kq.code_id   = b.koordinaten_quelle_code;
COMMENT ON VIEW api.gebaeude IS 'Buildings with codes resolved to German labels, municipality/canton names, LV95 and WGS84 coordinates. geom: Point, EPSG:2056.';

CREATE VIEW api.adresse AS
SELECT e.egaid, e.egid, e.edid,
       s.name AS strasse, e.hausnummer,
       (coalesce(s.name, '') ||
        CASE WHEN e.hausnummer IS NULL THEN '' ELSE ' ' || e.hausnummer END) AS strasse_hausnummer,
       e.plz4, e.plz_ortschaft,
       (coalesce(s.name,'') || CASE WHEN e.hausnummer IS NULL THEN '' ELSE ' ' || e.hausnummer END ||
        ', ' || coalesce(e.plz4::text,'') || ' ' || coalesce(e.plz_ortschaft,'')) AS adresse,
       e.esid,
       jn.bez_de AS offizielle_adresse,
       b.gemeinde_bfs_nummer, coalesce(g.name, b.gemeinde_name_gwr) AS gemeinde,
       b.kanton_kuerzel,
       b.status_code, st.bez_de AS gebaeude_status,
       b.kategorie_code, kat.bez_de AS gebaeude_kategorie,
       b.baujahr, b.anz_wohnungen,
       e.geom,
       ST_X(ST_Transform(e.geom, 4326)) AS lon, ST_Y(ST_Transform(e.geom, 4326)) AS lat
  FROM gwr.eingang e
  JOIN gwr.gebaeude b USING (egid)
  LEFT JOIN gwr.strasse s ON s.esid = e.esid
  LEFT JOIN au.gemeinde g ON g.bfs_nummer = b.gemeinde_bfs_nummer
  LEFT JOIN code.ja_nein jn ON jn.code_id = e.offizielle_adresse_code
  LEFT JOIN code.gebaeude_status st ON st.code_id = b.status_code
  LEFT JOIN code.gebaeude_kategorie kat ON kat.code_id = b.kategorie_code;
COMMENT ON VIEW api.adresse IS 'Addresses (building entrances) with a ready-made "adresse" string for text search, plus the building attributes most often asked about.';

CREATE VIEW api.wohnung AS
SELECT w.egid, w.ewid, w.edid,
       w.wohnungs_nr, w.bezeichnung,
       sw.bez_de AS stockwerk,
       w.anz_zimmer, w.flaeche_m2,
       ws.bez_de AS status,
       kue.bez_de AS kueche,
       mg.bez_de  AS mehrgeschossig,
       w.baujahr, w.abbruchjahr,
       b.gemeinde_bfs_nummer, coalesce(g.name, b.gemeinde_name_gwr) AS gemeinde,
       b.kanton_kuerzel, b.geom
  FROM gwr.wohnung w
  JOIN gwr.gebaeude b USING (egid)
  LEFT JOIN au.gemeinde g ON g.bfs_nummer = b.gemeinde_bfs_nummer
  LEFT JOIN code.stockwerk      sw  ON sw.code_id  = w.stockwerk_code
  LEFT JOIN code.wohnung_status ws  ON ws.code_id  = w.status_code
  LEFT JOIN code.ja_nein        kue ON kue.code_id = w.kueche_code
  LEFT JOIN code.ja_nein        mg  ON mg.code_id  = w.mehrgeschossig_code;
COMMENT ON VIEW api.wohnung IS 'Dwellings with labels. geom is the building point (dwellings have no geometry of their own).';

CREATE VIEW api.gebaeude_waerme AS
SELECT h.egid, h.zweck, h.rang,
       h.waermeerzeuger_code, we.bez_de AS waermeerzeuger,
       h.energietraeger_code, et.bez_de AS energietraeger,
       iq.bez_de AS info_quelle,
       h.aktualisiert_am,
       b.gemeinde_bfs_nummer, coalesce(g.name, b.gemeinde_name_gwr) AS gemeinde,
       b.kanton_kuerzel, b.baujahr, b.geom
  FROM gwr.gebaeude_waermeerzeuger h
  JOIN gwr.gebaeude b USING (egid)
  LEFT JOIN au.gemeinde g ON g.bfs_nummer = b.gemeinde_bfs_nummer
  LEFT JOIN code.waermeerzeuger  we ON we.code_id = h.waermeerzeuger_code
  LEFT JOIN code.energietraeger  et ON et.code_id = h.energietraeger_code
  LEFT JOIN code.info_quelle     iq ON iq.code_id = h.info_quelle_code;
COMMENT ON VIEW api.gebaeude_waerme IS 'Heating and hot-water installations per building, with labels. zweck: heizung | warmwasser.';

CREATE VIEW api.datensatz AS
SELECT name, titel, herausgeber, lizenz, lizenz_url, quelle_url, stand, bezogen_am, objekte, bemerkung
  FROM meta.datensatz;
COMMENT ON VIEW api.datensatz IS 'Provenance and licence of every loaded dataset.';

RESET ROLE;
