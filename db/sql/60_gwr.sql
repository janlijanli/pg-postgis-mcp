-- ---------------------------------------------------------------------------
-- Topic gwr: Federal Register of Buildings and Dwellings (GWR), from the
-- public MADD export (BFS).
--
-- The MADD export is three flat CSVs. Three things are changed on the way in:
--
--  1. Every coded column gets a foreign key into a code.* domain table instead
--     of carrying a bare integer. (INTERLIS: attributes are typed by a DOMAIN.)
--  2. Street names are lifted out of the entrance rows into gwr.strasse. In the
--     CSV, STRNAME/STRNAMK/STRINDX/STRSP/STROFFIZIEL repeat on every entrance of
--     the same street; ESID is the street's own identifier, so this is a plain
--     1 -- 0..* that the export has flattened.
--  3. The four heating/hot-water installations that the CSV flattens into 16
--     columns (GWAERZH1/2, GWAERZW1/2 x Erzeuger/Energietraeger/Quelle/Datum)
--     become rows in gwr.gebaeude_waermeerzeuger. (INTERLIS: a 0..4 STRUCTURE,
--     not four optional attribute groups.)
--
-- Cardinalities:
--   au.gemeinde   1 -- 0..* gwr.gebaeude  (nullable: see gemeinde_bfs_nummer)
--   gwr.gebaeude  1 -- 0..* gwr.eingang
--   gwr.gebaeude  1 -- 0..* gwr.wohnung
--   gwr.gebaeude  1 -- 0..4 gwr.gebaeude_waermeerzeuger
--   gwr.eingang   1 -- 0..* gwr.wohnung   (a dwelling is reached via one entrance)
--   gwr.strasse   1 -- 0..* gwr.eingang
--
-- Geometry: GKODE/GKODN and DKODE/DKODN are LV95 easting/northing in metres;
-- the loader turns them into geometry(Point, 2056).
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

-- --------------------------------------------------------------------- street
CREATE TABLE gwr.strasse (
    esid          bigint PRIMARY KEY,
    name          text NOT NULL,
    name_kurz     text,
    index_name    text,
    sprache_code  integer REFERENCES code.sprache (code_id),
    offiziell     boolean,
    CONSTRAINT strasse_name_not_blank CHECK (btrim(name) <> '')
);
COMMENT ON TABLE  gwr.strasse IS 'Streets (ESID), lifted out of the repeated street columns of the entrance export.';
COMMENT ON COLUMN gwr.strasse.esid IS 'Eidgenoessischer Strassenidentifikator (ESID).';
COMMENT ON COLUMN gwr.strasse.offiziell IS 'STROFFIZIEL: whether this is the official designation of the street.';

-- ------------------------------------------------------------------- building
CREATE TABLE gwr.gebaeude (
    egid                 bigint PRIMARY KEY,
    kanton_kuerzel       char(2)  REFERENCES code.kanton_kuerzel (kuerzel),
    gemeinde_bfs_nummer  integer  REFERENCES au.gemeinde (bfs_nummer),
    gemeinde_name_gwr    text,
    egrid                text,
    grundbuchkreis_nr    integer,
    parzellen_nr         text,
    parzellen_suffix     text,
    liegenschaft_typ_code integer REFERENCES code.liegenschaft_typ (code_id),
    gebaeude_nr          text,
    bezeichnung          text,
    status_code          integer  REFERENCES code.gebaeude_status (code_id),
    kategorie_code       integer  REFERENCES code.gebaeude_kategorie (code_id),
    klasse_code          integer  REFERENCES code.gebaeude_klasse (code_id),
    baujahr              smallint,
    baumonat             smallint,
    bauperiode_code      integer  REFERENCES code.bauperiode (code_id),
    abbruchjahr          smallint,
    grundflaeche_m2      integer,
    volumen_m3           integer,
    volumen_norm_code    integer  REFERENCES code.volumen_norm (code_id),
    volumen_quelle_code  integer  REFERENCES code.volumen_quelle (code_id),
    anz_geschosse        smallint,
    anz_wohnungen        smallint,
    anz_separate_wohnraeume smallint,
    zivilschutzraum_code integer  REFERENCES code.ja_nein (code_id),
    energiebezugsflaeche_m2 integer,
    koordinaten_quelle_code integer REFERENCES code.koordinaten_quelle (code_id),
    exportiert_am        date,
    geom                 geometry(Point, :srid),
    CONSTRAINT gebaeude_baujahr_sane  CHECK (baujahr IS NULL OR baujahr BETWEEN 500 AND 2100),
    CONSTRAINT gebaeude_baumonat_sane CHECK (baumonat IS NULL OR baumonat BETWEEN 1 AND 12),
    CONSTRAINT gebaeude_abbruch_after_bau CHECK (abbruchjahr IS NULL OR baujahr IS NULL OR abbruchjahr >= baujahr)
);
COMMENT ON TABLE  gwr.gebaeude IS 'Buildings (EGID). One row per building in the GWR.';
COMMENT ON COLUMN gwr.gebaeude.egid IS 'Eidgenoessischer Gebaeudeidentifikator (EGID).';
COMMENT ON COLUMN gwr.gebaeude.gemeinde_bfs_nummer IS
  'FK to au.gemeinde. NULL when the GWR municipality number has no counterpart in the loaded swissBOUNDARIES3D edition (municipality mergers between the two reference dates). gemeinde_name_gwr keeps the name the GWR delivered either way.';
COMMENT ON COLUMN gwr.gebaeude.egrid IS 'E-GRID of the parcel the building stands on (federal real-estate identifier).';
COMMENT ON COLUMN gwr.gebaeude.anz_separate_wohnraeume IS 'GAZZI: separate habitable rooms outside a dwelling.';
COMMENT ON COLUMN gwr.gebaeude.energiebezugsflaeche_m2 IS 'GEBF: energy reference area.';

-- -------------------------------------------------- heating / hot water (0..4)
CREATE TYPE gwr.waerme_zweck AS ENUM ('heizung', 'warmwasser');
COMMENT ON TYPE gwr.waerme_zweck IS 'What an installation serves: space heating (GWAERZH*) or hot water (GWAERZW*).';

CREATE TABLE gwr.gebaeude_waermeerzeuger (
    egid                 bigint  NOT NULL REFERENCES gwr.gebaeude (egid) ON DELETE CASCADE,
    zweck                gwr.waerme_zweck NOT NULL,
    rang                 smallint NOT NULL,
    waermeerzeuger_code  integer REFERENCES code.waermeerzeuger (code_id),
    energietraeger_code  integer REFERENCES code.energietraeger (code_id),
    info_quelle_code     integer REFERENCES code.info_quelle (code_id),
    aktualisiert_am      date,
    CONSTRAINT gebaeude_waermeerzeuger_pkey PRIMARY KEY (egid, zweck, rang),
    CONSTRAINT waermeerzeuger_rang_range CHECK (rang IN (1, 2)),
    CONSTRAINT waermeerzeuger_not_empty  CHECK (
        waermeerzeuger_code IS NOT NULL OR energietraeger_code IS NOT NULL)
);
COMMENT ON TABLE gwr.gebaeude_waermeerzeuger IS
  'Heating and hot-water installations, pivoted out of the 16 flat GWAERZ*/GEN*/GWAERSCE*/GWAERDAT* columns. rang 1 = primary, 2 = secondary.';

-- ------------------------------------------------------------------- entrance
CREATE TABLE gwr.eingang (
    egid                 bigint   NOT NULL REFERENCES gwr.gebaeude (egid) ON DELETE CASCADE,
    edid                 smallint NOT NULL,
    egaid                bigint   UNIQUE,
    hausnummer           text,
    esid                 bigint   REFERENCES gwr.strasse (esid),
    plz4                 smallint,
    plz_zusatzziffer     char(2),
    plz_ortschaft        text,
    offizielle_adresse_code integer REFERENCES code.ja_nein (code_id),
    exportiert_am        date,
    geom                 geometry(Point, :srid),
    CONSTRAINT eingang_pkey PRIMARY KEY (egid, edid),
    CONSTRAINT eingang_plz4_range CHECK (plz4 IS NULL OR plz4 BETWEEN 1000 AND 9999)
);
COMMENT ON TABLE  gwr.eingang IS 'Building entrances = addresses (EGID + EDID). A building with two street doors has two rows.';
COMMENT ON COLUMN gwr.eingang.egaid IS 'Eidgenoessischer Gebaeudeadressidentifikator (EGAID) -- stable id of the address itself.';
COMMENT ON COLUMN gwr.eingang.hausnummer IS 'DEINR, as delivered: may carry letters and suffixes ("12a", "3bis").';

-- ------------------------------------------------------------------- dwelling
CREATE TABLE gwr.wohnung (
    egid              bigint   NOT NULL REFERENCES gwr.gebaeude (egid) ON DELETE CASCADE,
    ewid              integer  NOT NULL,
    edid              smallint,
    wohnungs_nr       text,
    physische_wohnungs_nr text,
    stockwerk_code    integer  REFERENCES code.stockwerk (code_id),
    bezeichnung       text,
    mehrgeschossig_code integer REFERENCES code.ja_nein (code_id),
    baujahr           smallint,
    abbruchjahr       smallint,
    status_code       integer  REFERENCES code.wohnung_status (code_id),
    flaeche_m2        integer,
    anz_zimmer        smallint,
    kueche_code       integer  REFERENCES code.ja_nein (code_id),
    exportiert_am     date,
    CONSTRAINT wohnung_pkey PRIMARY KEY (egid, ewid),
    CONSTRAINT wohnung_eingang_fkey FOREIGN KEY (egid, edid)
        REFERENCES gwr.eingang (egid, edid) ON DELETE SET NULL (edid),
    CONSTRAINT wohnung_zimmer_sane CHECK (anz_zimmer IS NULL OR anz_zimmer BETWEEN 0 AND 60)
);
COMMENT ON TABLE  gwr.wohnung IS 'Dwellings (EGID + EWID).';
COMMENT ON COLUMN gwr.wohnung.edid IS 'Entrance the dwelling is reached through. NULL where the GWR does not record one.';
COMMENT ON COLUMN gwr.wohnung.anz_zimmer IS 'WAZIM: number of rooms. The GWR counts whole rooms only, so a "3.5-Zimmer-Wohnung" is recorded as 3 — do not read this as the figure used in rental adverts.';

-- -------------------------------------------------------------------- indexes
CREATE INDEX gebaeude_geom_gix        ON gwr.gebaeude USING gist (geom);
CREATE INDEX eingang_geom_gix         ON gwr.eingang  USING gist (geom);
CREATE INDEX gebaeude_gemeinde_idx    ON gwr.gebaeude (gemeinde_bfs_nummer);
CREATE INDEX gebaeude_kanton_idx      ON gwr.gebaeude (kanton_kuerzel);
CREATE INDEX gebaeude_status_idx      ON gwr.gebaeude (status_code);
CREATE INDEX gebaeude_kategorie_idx   ON gwr.gebaeude (kategorie_code);
CREATE INDEX gebaeude_bauperiode_idx  ON gwr.gebaeude (bauperiode_code);
CREATE INDEX gebaeude_baujahr_idx     ON gwr.gebaeude (baujahr);
CREATE INDEX waermeerzeuger_egid_idx  ON gwr.gebaeude_waermeerzeuger (egid);
CREATE INDEX waermeerzeuger_et_idx    ON gwr.gebaeude_waermeerzeuger (energietraeger_code);
CREATE INDEX eingang_esid_idx         ON gwr.eingang (esid);
CREATE INDEX eingang_plz4_idx         ON gwr.eingang (plz4);
CREATE INDEX wohnung_eingang_idx      ON gwr.wohnung (egid, edid);
CREATE INDEX wohnung_status_idx       ON gwr.wohnung (status_code);
CREATE INDEX wohnung_zimmer_idx       ON gwr.wohnung (anz_zimmer);
-- Address search is the single most useful thing an LLM does against this data,
-- so the street name gets a trigram index and an unaccented expression index.
CREATE INDEX strasse_name_trgm_idx    ON gwr.strasse USING gin (name gin_trgm_ops);
CREATE INDEX strasse_name_unaccent_idx ON gwr.strasse (lower(public.immutable_unaccent(name)));

RESET ROLE;
