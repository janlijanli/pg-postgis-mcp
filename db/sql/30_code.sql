-- ---------------------------------------------------------------------------
-- code: domains.
--
-- INTERLIS models enumerations as DOMAINs. The GWR ships its enumerations as
-- one flat, trilingual Merkmalskatalog (kodes_codes_codici.csv), keyed by
-- (CMERKM = attribute name, CECODID = code value). We keep that file verbatim
-- in code.gwr_code as the single source of truth, then project one real lookup
-- table per domain out of it so that every coded column in gwr.* can carry an
-- honest foreign key instead of a magic integer.
--
-- code.domain_source is the mapping that drives that projection. Adding a
-- domain = one CREATE TABLE + one row here; see code.refresh_domains().
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

CREATE TABLE code.gwr_code (
    merkmal        text    NOT NULL,
    code_id        integer NOT NULL,
    text_de        text,
    text_kurz_de   text,
    text_fr        text,
    text_kurz_fr   text,
    text_it        text,
    text_kurz_it   text,
    exportiert_am  date,
    CONSTRAINT gwr_code_pkey PRIMARY KEY (merkmal, code_id)
);
COMMENT ON TABLE  code.gwr_code IS 'Verbatim GWR Merkmalskatalog (kodes_codes_codici.csv). Source of every code.* domain table.';
COMMENT ON COLUMN code.gwr_code.merkmal IS 'GWR attribute name the code belongs to, e.g. GSTAT, GKAT, WSTAT (CMERKM).';
COMMENT ON COLUMN code.gwr_code.code_id IS 'Code value as used in the data (CECODID).';

-- One table definition for every domain. Identical shape on purpose: the MCP
-- schema-introspection tool can describe them all the same way.
CREATE TABLE code.domain_source (
    domain_table text NOT NULL,
    merkmal      text NOT NULL,
    beschreibung text NOT NULL,
    CONSTRAINT domain_source_pkey PRIMARY KEY (domain_table, merkmal)
);
COMMENT ON TABLE code.domain_source IS
  'Maps each code.<domain> table to the GWR Merkmal(e) it is projected from. A domain may draw from several Merkmale when the GWR repeats an identical code list under different attribute names (GENH1/GENH2/GENW1/GENW2) or splits one conceptual domain across disjoint code ranges (GWAERZH1 7400s + GWAERZW1 7600s).';

-- Template applied to every domain table below.
CREATE OR REPLACE FUNCTION code.create_domain(p_table text, p_merkmale text[], p_comment text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE m text;
BEGIN
    EXECUTE format($ddl$
        CREATE TABLE IF NOT EXISTS code.%I (
            code_id   integer PRIMARY KEY,
            bez_de    text NOT NULL,
            kurz_de   text,
            bez_fr    text,
            kurz_fr   text,
            bez_it    text,
            kurz_it   text
        )$ddl$, p_table);
    EXECUTE format('COMMENT ON TABLE code.%I IS %L', p_table,
                   p_comment || ' (GWR Merkmal ' || array_to_string(p_merkmale, ', ') || ')');
    FOREACH m IN ARRAY p_merkmale LOOP
        INSERT INTO code.domain_source (domain_table, merkmal, beschreibung)
             VALUES (p_table, m, p_comment)
        ON CONFLICT (domain_table, merkmal) DO UPDATE
             SET beschreibung = EXCLUDED.beschreibung;
    END LOOP;
END $$;
COMMENT ON FUNCTION code.create_domain(text, text[], text) IS
  'Creates one code.<domain> lookup table and registers the GWR Merkmal(e) it is projected from.';

SELECT code.create_domain('gebaeude_status',      ARRAY['GSTAT'],       'Gebäudestatus');
SELECT code.create_domain('gebaeude_kategorie',   ARRAY['GKAT'],        'Gebäudekategorie');
SELECT code.create_domain('gebaeude_klasse',      ARRAY['GKLAS'],       'Gebäudeklasse');
SELECT code.create_domain('bauperiode',           ARRAY['GBAUP'],       'Bauperiode');
SELECT code.create_domain('energietraeger',       ARRAY['GENH1','GENH2','GENW1','GENW2'],
                                                                        'Energie-/Wärmequelle');
SELECT code.create_domain('waermeerzeuger',       ARRAY['GWAERZH1','GWAERZH2','GWAERZW1','GWAERZW2'],
                                                                        'Wärmeerzeuger (Heizung 74xx und Warmwasser 76xx)');
SELECT code.create_domain('info_quelle',          ARRAY['GWAERSCEH1','GWAERSCEH2','GWAERSCEW1','GWAERSCEW2'],
                                                                        'Informationsquelle der Energie-/Wärmeangabe');
SELECT code.create_domain('koordinaten_quelle',   ARRAY['GKSCE'],       'Quelle der Gebäudekoordinaten');
SELECT code.create_domain('volumen_quelle',       ARRAY['GVOLSCE'],     'Quelle der Volumenangabe');
SELECT code.create_domain('volumen_norm',         ARRAY['GVOLNORM'],    'Norm der Volumenberechnung');
SELECT code.create_domain('wohnung_status',       ARRAY['WSTAT'],       'Wohnungsstatus');
SELECT code.create_domain('stockwerk',            ARRAY['WSTWK'],       'Stockwerk');
SELECT code.create_domain('ja_nein',              ARRAY['DOFFADR','GSCHUTZR','WKCHE','WMEHRG'],
                                                                        'Ja/Nein');
SELECT code.create_domain('liegenschaft_typ',     ARRAY['LTYP'],        'Art der Liegenschaft');
SELECT code.create_domain('sprache',              ARRAY['STRSP'],       'Sprache der Strassenbezeichnung');

-- Re-projects every domain table from code.gwr_code. Idempotent; called by the
-- loader after code.gwr_code has been refreshed. Uses DELETE rather than
-- TRUNCATE so that the foreign keys from gwr.* stay enforced throughout.
CREATE OR REPLACE FUNCTION code.refresh_domains()
RETURNS TABLE (domain_table text, merkmal text, zeilen bigint)
LANGUAGE plpgsql AS $$
DECLARE r record; n bigint;
BEGIN
    FOR r IN SELECT ds.domain_table,
                    array_agg(ds.merkmal ORDER BY ds.merkmal) AS merkmale
               FROM code.domain_source ds GROUP BY ds.domain_table ORDER BY 1 LOOP
        EXECUTE format($sql$
            INSERT INTO code.%I (code_id, bez_de, kurz_de, bez_fr, kurz_fr, bez_it, kurz_it)
            -- DISTINCT ON: a domain fed from several Merkmale sees the same
            -- code_id once per Merkmal (GENH1/GENH2/GENW1/GENW2 are the same
            -- list under four names), and ON CONFLICT cannot update a row twice
            -- within one statement.
            SELECT DISTINCT ON (code_id)
                   code_id, coalesce(text_de, text_kurz_de, code_id::text),
                   text_kurz_de, text_fr, text_kurz_fr, text_it, text_kurz_it
              FROM code.gwr_code WHERE merkmal = ANY (%L)
             ORDER BY code_id, merkmal
            ON CONFLICT (code_id) DO UPDATE SET
                bez_de  = EXCLUDED.bez_de,  kurz_de = EXCLUDED.kurz_de,
                bez_fr  = EXCLUDED.bez_fr,  kurz_fr = EXCLUDED.kurz_fr,
                bez_it  = EXCLUDED.bez_it,  kurz_it = EXCLUDED.kurz_it
        $sql$, r.domain_table, r.merkmale);
        EXECUTE format('SELECT count(*) FROM code.%I', r.domain_table) INTO n;
        RETURN QUERY SELECT r.domain_table, array_to_string(r.merkmale, ','), n;
    END LOOP;
END $$;
COMMENT ON FUNCTION code.refresh_domains() IS 'Projects code.gwr_code into the per-domain lookup tables listed in code.domain_source.';

-- Canton abbreviations are not in swissBOUNDARIES3D (its "icc" is the country
-- code) and only appear in the GWR as a free-text column. Static reference
-- data, so it lives in the DDL rather than in a download.
CREATE TABLE code.kanton_kuerzel (
    kantonsnummer smallint PRIMARY KEY,
    kuerzel       char(2)  NOT NULL UNIQUE,
    name_de       text     NOT NULL
);
COMMENT ON TABLE code.kanton_kuerzel IS 'BFS canton number <-> two-letter abbreviation. Static reference data (BFS canton numbering).';

INSERT INTO code.kanton_kuerzel (kantonsnummer, kuerzel, name_de) VALUES
 (1,'ZH','Zürich'),(2,'BE','Bern'),(3,'LU','Luzern'),(4,'UR','Uri'),
 (5,'SZ','Schwyz'),(6,'OW','Obwalden'),(7,'NW','Nidwalden'),(8,'GL','Glarus'),
 (9,'ZG','Zug'),(10,'FR','Fribourg'),(11,'SO','Solothurn'),(12,'BS','Basel-Stadt'),
 (13,'BL','Basel-Landschaft'),(14,'SH','Schaffhausen'),(15,'AR','Appenzell Ausserrhoden'),
 (16,'AI','Appenzell Innerrhoden'),(17,'SG','St. Gallen'),(18,'GR','Graubünden'),
 (19,'AG','Aargau'),(20,'TG','Thurgau'),(21,'TI','Ticino'),(22,'VD','Vaud'),
 (23,'VS','Valais'),(24,'NE','Neuchâtel'),(25,'GE','Genève'),(26,'JU','Jura');

RESET ROLE;
