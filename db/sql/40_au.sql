-- ---------------------------------------------------------------------------
-- Topic au: administrative units, from swissBOUNDARIES3D (swisstopo).
--
-- The source is itself INTERLIS-modelled (swisstopo ships the same package as
-- .xtf), which is why its keys line up cleanly: every level carries the BFS
-- numbers of the levels above it, so the hierarchy becomes real foreign keys.
--
-- Cardinalities:
--   au.landesgebiet 1    -- 0..* au.kanton   (only CH has cantons in this dataset)
--   au.kanton       1    -- 0..* au.bezirk
--   au.bezirk       0..1 -- 0..* au.gemeinde
--
-- The district link is genuinely optional: nine cantons (UR, OW, NW, GL, ZG,
-- BS, AI, NE, GE) have no districts, and swissBOUNDARIES3D leaves
-- bezirksnummer empty for their municipalities rather than inventing one. The
-- canton link is optional too, because the dataset carries a handful of
-- Kantonsgebiet fragments along the national border that belong to no canton.
-- Both are modelled as nullable foreign keys instead of being forced.
--
-- Geometry: source is 3D MultiPolygon in EPSG:2056 (LV95) with LN02 heights.
-- The loader forces 2D -- the third ordinate is the boundary's terrain height
-- and is of no use for the queries this playground is for.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

CREATE TABLE au.landesgebiet (
    icc             char(2) PRIMARY KEY,
    name            text        NOT NULL,
    objektart       text,
    landesflaeche_ha numeric(12,2),
    see_flaeche_ha  numeric(12,2),
    einwohnerzahl   integer,
    uuid            text        NOT NULL UNIQUE,
    geom            geometry(MultiPolygon, :srid) NOT NULL
);
COMMENT ON TABLE  au.landesgebiet IS 'Country-level territory. Contains CH plus the neighbouring slivers swissBOUNDARIES3D carries (DE/IT/AT/FR/LI fragments along the border).';
COMMENT ON COLUMN au.landesgebiet.icc IS 'ISO country code as delivered by swisstopo (attribute icc).';

CREATE TABLE au.kanton (
    kantonsnummer   smallint PRIMARY KEY,
    kuerzel         char(2)  NOT NULL UNIQUE REFERENCES code.kanton_kuerzel (kuerzel),
    name            text     NOT NULL,
    icc             char(2)  NOT NULL REFERENCES au.landesgebiet (icc),
    kantonsflaeche_ha numeric(12,2),
    see_flaeche_ha  numeric(12,2),
    einwohnerzahl   integer,
    uuid            text     NOT NULL UNIQUE,
    geom            geometry(MultiPolygon, :srid) NOT NULL,
    CONSTRAINT kanton_nummer_range CHECK (kantonsnummer BETWEEN 1 AND 26)
);
COMMENT ON TABLE au.kanton IS 'The 26 cantons. kuerzel is joined in from code.kanton_kuerzel; swissBOUNDARIES3D does not carry it.';

CREATE TABLE au.bezirk (
    bezirksnummer   integer PRIMARY KEY,
    name            text    NOT NULL,
    kantonsnummer   smallint NOT NULL REFERENCES au.kanton (kantonsnummer),
    bezirksflaeche_ha numeric(12,2),
    see_flaeche_ha  numeric(12,2),
    einwohnerzahl   integer,
    uuid            text    NOT NULL UNIQUE,
    geom            geometry(MultiPolygon, :srid) NOT NULL
);
COMMENT ON TABLE au.bezirk IS 'Districts (Bezirke / districts / distretti). Only 17 of the 26 cantons are divided into districts; the other nine have no row here at all.';

CREATE TABLE au.gemeinde (
    bfs_nummer      integer PRIMARY KEY,
    name            text    NOT NULL,
    bezirksnummer   integer  REFERENCES au.bezirk (bezirksnummer),
    kantonsnummer   smallint REFERENCES au.kanton (kantonsnummer),
    objektart       text,
    shn             text,
    hist_nr         integer,
    gem_flaeche_ha  numeric(12,2),
    see_flaeche_ha  numeric(12,2),
    einwohnerzahl   integer,
    uuid            text    NOT NULL UNIQUE,
    geom            geometry(MultiPolygon, :srid) NOT NULL
);
COMMENT ON TABLE  au.gemeinde IS 'Municipalities (Gemeinden), plus Kommunanzen and canton-level fragments -- see objektart.';
COMMENT ON COLUMN au.gemeinde.objektart IS 'Gemeindegebiet | Kantonsgebiet | Kommunanz. Only Gemeindegebiet rows are real municipalities.';
COMMENT ON COLUMN au.gemeinde.hist_nr IS 'Historicised municipality id (BFS), for joining against time series.';
COMMENT ON COLUMN au.gemeinde.bezirksnummer IS 'NULL in the nine cantons that have no districts (UR, OW, NW, GL, ZG, BS, AI, NE, GE).';
COMMENT ON COLUMN au.gemeinde.kantonsnummer IS 'NULL for the Kantonsgebiet fragments along the national border that belong to no canton.';

CREATE INDEX landesgebiet_geom_gix ON au.landesgebiet USING gist (geom);
CREATE INDEX kanton_geom_gix       ON au.kanton       USING gist (geom);
CREATE INDEX bezirk_geom_gix       ON au.bezirk       USING gist (geom);
CREATE INDEX gemeinde_geom_gix     ON au.gemeinde     USING gist (geom);

CREATE INDEX bezirk_kanton_idx     ON au.bezirk   (kantonsnummer);
CREATE INDEX gemeinde_bezirk_idx   ON au.gemeinde (bezirksnummer);
CREATE INDEX gemeinde_kanton_idx   ON au.gemeinde (kantonsnummer);
-- Fuzzy name lookup ("find the municipality called Bazel") without a seq scan.
CREATE INDEX gemeinde_name_trgm_idx ON au.gemeinde USING gin (name gin_trgm_ops);
CREATE INDEX kanton_name_trgm_idx   ON au.kanton   USING gin (name gin_trgm_ops);

RESET ROLE;
