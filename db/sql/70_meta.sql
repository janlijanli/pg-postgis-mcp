-- ---------------------------------------------------------------------------
-- Topic meta: provenance. Which dataset came from where, under which licence,
-- when, and how many objects landed. The MCP servers expose this so that an
-- LLM answering a question can also say how old the data is.
-- ---------------------------------------------------------------------------
\set ON_ERROR_STOP on
SET ROLE geo_owner;

CREATE TABLE meta.datensatz (
    name          text PRIMARY KEY,
    titel         text NOT NULL,
    herausgeber   text NOT NULL,
    lizenz        text NOT NULL,
    lizenz_url    text,
    quelle_url    text NOT NULL,
    download_url  text,
    stand         text,
    bezogen_am    timestamptz,
    objekte       bigint,
    bemerkung     text
);
COMMENT ON TABLE  meta.datensatz IS 'One row per source dataset, with its licence and the edition actually loaded.';
COMMENT ON COLUMN meta.datensatz.stand IS 'Edition / reference date of the source as published, e.g. "swissboundaries3d_2026-01".';

CREATE TABLE meta.ladevorgang (
    id            bigserial PRIMARY KEY,
    -- Deliberately not a foreign key to meta.datensatz: a step is logged
    -- before the dataset row is written (the row carries the fetch time and
    -- object count, which are only known afterwards), and a failed load must
    -- still leave its trail even though no dataset row was ever created.
    datensatz     text,
    schritt       text NOT NULL,
    gestartet_am  timestamptz NOT NULL DEFAULT clock_timestamp(),
    beendet_am    timestamptz,
    status        text NOT NULL DEFAULT 'laufend',
    zeilen        bigint,
    meldung       text,
    CONSTRAINT ladevorgang_status CHECK (status IN ('laufend','ok','fehler','uebersprungen'))
);
COMMENT ON TABLE meta.ladevorgang IS 'Append-only log of loader steps, so a half-finished or failed load is visible in the database afterwards, not only in the container logs.';

CREATE INDEX ladevorgang_datensatz_idx ON meta.ladevorgang (datensatz, gestartet_am DESC);

-- Convenience for the loader: open a step, close it with a count or an error.
CREATE OR REPLACE FUNCTION meta.schritt_start(p_datensatz text, p_schritt text)
RETURNS bigint LANGUAGE sql AS $$
    INSERT INTO meta.ladevorgang (datensatz, schritt) VALUES (p_datensatz, p_schritt)
    RETURNING id;
$$;

CREATE OR REPLACE FUNCTION meta.schritt_ende(p_id bigint, p_status text, p_zeilen bigint DEFAULT NULL, p_meldung text DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    UPDATE meta.ladevorgang
       SET beendet_am = clock_timestamp(), status = p_status,
           zeilen = p_zeilen, meldung = p_meldung
     WHERE id = p_id;
$$;

RESET ROLE;
