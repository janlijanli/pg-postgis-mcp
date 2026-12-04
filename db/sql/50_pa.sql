-- ---------------------------------------------------------------------------
-- Topic pa: postal addressing, from the Amtliches Ortschaftenverzeichnis mit
-- Postleitzahl und Perimeter (swisstopo).
--
-- Cardinality: pa.ortschaft 1 -- 1..* pa.plz_perimeter. The source ships this
-- as two shapefiles with a real foreign key (AMTOVZ_ZIP.FK_LOCALIT ->
-- AMTOVZ_LOCALITY.LOCALITYID), so it is kept as two tables rather than being
-- flattened into one PLZ layer.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

CREATE TABLE pa.ortschaft (
    localityid  text PRIMARY KEY,
    name        text NOT NULL,
    kurzname    text,
    indexname   text,
    sprache     text,
    status      text,
    gueltig_ab  date,
    geaendert_am date,
    geom        geometry(MultiPolygon, :srid) NOT NULL
);
COMMENT ON TABLE  pa.ortschaft IS 'Official localities (Ortschaften). One locality can carry several postcodes.';
COMMENT ON COLUMN pa.ortschaft.sprache IS 'Language of the official name as delivered (LANGUAGE).';

CREATE TABLE pa.plz_perimeter (
    zip_id       text PRIMARY KEY,
    plz4         smallint NOT NULL,
    zusatzziffer char(2),
    status       text,
    localityid   text NOT NULL REFERENCES pa.ortschaft (localityid),
    geaendert_am date,
    geom         geometry(MultiPolygon, :srid) NOT NULL,
    CONSTRAINT plz4_range CHECK (plz4 BETWEEN 1000 AND 9999)
);
COMMENT ON TABLE  pa.plz_perimeter IS 'Postcode perimeters. plz4 + zusatzziffer together form the six-digit PLZ6.';
COMMENT ON COLUMN pa.plz_perimeter.zusatzziffer IS 'PLZ-Zusatzziffer (ADDITIONAL) -- the two digits that turn a PLZ4 into a PLZ6.';

CREATE INDEX ortschaft_geom_gix     ON pa.ortschaft     USING gist (geom);
CREATE INDEX plz_perimeter_geom_gix ON pa.plz_perimeter USING gist (geom);
CREATE INDEX plz_perimeter_plz4_idx ON pa.plz_perimeter (plz4);
CREATE INDEX plz_perimeter_loc_idx  ON pa.plz_perimeter (localityid);
CREATE INDEX ortschaft_name_trgm_idx ON pa.ortschaft USING gin (name gin_trgm_ops);

RESET ROLE;
