-- ---------------------------------------------------------------------------
-- Staging tables for the GWR/MADD CSVs.
--
-- Every column is text on purpose: the export is a text interchange format and
-- the type casts belong in one place (10_gwr_transform.sql) where a bad value
-- produces a readable error instead of a COPY failure 200 000 rows in.
--
-- Column order must match the CSV header order exactly -- COPY is positional.
-- The boundary and PLZ staging tables are created by ogr2ogr -overwrite.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on

DROP TABLE IF EXISTS stage.madd_gebaeude, stage.madd_eingang, stage.madd_wohnung, stage.madd_kodes;

CREATE TABLE stage.madd_gebaeude (
    egid text, gdekt text, ggdenr text, ggdename text, egrid text,
    lgbkr text, lparz text, lparzsx text, ltyp text, gebnr text, gbez text,
    gkode text, gkodn text, gksce text, gstat text, gkat text, gklas text,
    gbauj text, gbaum text, gbaup text, gabbj text, garea text, gvol text,
    gvolnorm text, gvolsce text, gastw text, ganzwhg text, gazzi text,
    gschutzr text, gebf text,
    gwaerzh1 text, genh1 text, gwaersceh1 text, gwaerdath1 text,
    gwaerzh2 text, genh2 text, gwaersceh2 text, gwaerdath2 text,
    gwaerzw1 text, genw1 text, gwaerscew1 text, gwaerdatw1 text,
    gwaerzw2 text, genw2 text, gwaerscew2 text, gwaerdatw2 text,
    gexpdat text
);

CREATE TABLE stage.madd_eingang (
    egid text, edid text, egaid text, deinr text, esid text,
    strname text, strnamk text, strindx text, strsp text, stroffiziel text,
    dplz4 text, dplzz text, dplzname text, dkode text, dkodn text,
    doffadr text, dexpdat text
);

CREATE TABLE stage.madd_wohnung (
    egid text, ewid text, edid text, whgnr text, weinr text, wstwk text,
    wbez text, wmehrg text, wbauj text, wabbj text, wstat text, warea text,
    wazim text, wkche text, wexpdat text
);

CREATE TABLE stage.madd_kodes (
    cecodid text, cmerkm text,
    codtxtld text, codtxtkd text,
    codtxtlf text, codtxtkf text,
    codtxtli text, codtxtki text,
    cexpdat text
);
