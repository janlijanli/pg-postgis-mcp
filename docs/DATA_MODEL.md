# Data model

Loose INTERLIS thinking, plain PostGIS implementation. No INTERLIS toolchain —
see [the bottom of this page](#why-no-interlis-toolchain) for why.

All geometries are **EPSG:2056 (LV95)**, so distances and areas come out in
metres without a transform. Every geometry column has a GiST index.

## Topics = schemas

INTERLIS separates a model into topics; here each topic is a schema, which also
makes the boundary grantable on its own.

| schema | topic | contents |
|---|---|---|
| `code` | domains | code lists projected from the GWR Merkmalskatalog, plus canton abbreviations |
| `au` | AdministrativeUnits | country → canton → district → municipality |
| `pa` | PostalAddressing | localities and postcode perimeters |
| `gwr` | BuildingsAndDwellings | buildings, entrances, dwellings, heating installations, streets |
| `meta` | — | which dataset came from where, under which licence, and the load log |
| `stage` | — | transient raw loads; owner-only, the read-only role has no rights on it |
| `api` | — | views with codes resolved to labels. **Query these.** |

## ERD

```mermaid
erDiagram
    LANDESGEBIET  ||--o{ KANTON      : "has"
    KANTON        ||--o{ BEZIRK      : "has 0..n"
    KANTON        ||--o{ GEMEINDE    : "has"
    BEZIRK        |o--o{ GEMEINDE    : "0..1 has"
    GEMEINDE      |o--o{ GEBAEUDE    : "0..1 contains"
    GEBAEUDE      ||--o{ EINGANG     : "has"
    GEBAEUDE      ||--o{ WOHNUNG     : "has"
    GEBAEUDE      ||--o{ WAERMEERZEUGER : "has 0..4"
    EINGANG       |o--o{ WOHNUNG     : "0..1 reached via"
    STRASSE       |o--o{ EINGANG     : "0..1 named by"
    ORTSCHAFT     ||--o{ PLZ_PERIMETER : "has 1..n"

    LANDESGEBIET {
        char2 icc PK
        text name
        geometry geom "MultiPolygon 2056"
    }
    KANTON {
        smallint kantonsnummer PK
        char2 kuerzel UK "FK code.kanton_kuerzel"
        text name
        char2 icc FK
        int einwohnerzahl
        geometry geom "MultiPolygon 2056"
    }
    BEZIRK {
        int bezirksnummer PK
        text name
        smallint kantonsnummer FK
        geometry geom "MultiPolygon 2056"
    }
    GEMEINDE {
        int bfs_nummer PK
        text name
        int bezirksnummer FK "NULL in 9 cantons"
        smallint kantonsnummer FK "NULL for border fragments"
        text objektart "Gemeindegebiet | Kantonsgebiet | Kommunanz"
        int einwohnerzahl
        geometry geom "MultiPolygon 2056"
    }
    GEBAEUDE {
        bigint egid PK
        int gemeinde_bfs_nummer FK "NULL after a merger"
        char2 kanton_kuerzel FK
        text egrid "parcel identifier"
        int status_code FK "code.gebaeude_status"
        int kategorie_code FK "code.gebaeude_kategorie"
        int klasse_code FK "code.gebaeude_klasse"
        smallint baujahr
        int bauperiode_code FK "code.bauperiode"
        int grundflaeche_m2
        int volumen_m3
        smallint anz_geschosse
        smallint anz_wohnungen
        geometry geom "Point 2056"
    }
    WAERMEERZEUGER {
        bigint egid PK, FK
        enum zweck PK "heizung | warmwasser"
        smallint rang PK "1 | 2"
        int waermeerzeuger_code FK "code.waermeerzeuger"
        int energietraeger_code FK "code.energietraeger"
        date aktualisiert_am
    }
    EINGANG {
        bigint egid PK, FK
        smallint edid PK
        bigint egaid UK "address identifier"
        text hausnummer
        bigint esid FK "gwr.strasse"
        smallint plz4
        text plz_ortschaft
        geometry geom "Point 2056"
    }
    WOHNUNG {
        bigint egid PK, FK
        int ewid PK
        smallint edid FK
        int stockwerk_code FK "code.stockwerk"
        smallint anz_zimmer
        int flaeche_m2
        int status_code FK "code.wohnung_status"
    }
    STRASSE {
        bigint esid PK
        text name
        text name_kurz
        int sprache_code FK "code.sprache"
        boolean offiziell
    }
    ORTSCHAFT {
        text localityid PK
        text name
        text sprache
        geometry geom "MultiPolygon 2056"
    }
    PLZ_PERIMETER {
        text zip_id PK
        smallint plz4
        char2 zusatzziffer
        text localityid FK
        geometry geom "MultiPolygon 2056"
    }
```

`code.*` is left out of the diagram for legibility: every `*_code` column above
is a real foreign key into a `code.<domain>` table with
`(code_id, bez_de, kurz_de, bez_fr, kurz_fr, bez_it, kurz_it)`.

## Mapping decisions

### Enumerations become real lookup tables, not magic integers

INTERLIS types an attribute by a `DOMAIN`. The GWR delivers all of its
enumerations in one flat file keyed `(CMERKM, CECODID)`. The load keeps that
file verbatim in `code.gwr_code` as the single source of truth, then projects
one lookup table per domain out of it:

```
code.gwr_code  ──code.refresh_domains()──▶  code.gebaeude_status
(405 rows,                                  code.gebaeude_kategorie
 26 Merkmale)                               code.gebaeude_klasse
                                            code.bauperiode
                                            code.energietraeger
                                            code.waermeerzeuger
                                            ... 15 tables
```

The mapping lives in `code.domain_source`, so adding a domain is one
`code.create_domain(...)` call. Two wrinkles the data forced:

- The GWR repeats **identical** code lists under four names
  (`GENH1`/`GENH2`/`GENW1`/`GENW2`; likewise `GWAERSCEH1/2`, `GWAERSCEW1/2`,
  and `DOFFADR`/`GSCHUTZR`/`WKCHE`/`WMEHRG` which are all plain yes/no). Those
  collapse into one domain each, which is why `code.domain_source` is keyed
  `(domain_table, merkmal)` and the projection needs a `DISTINCT ON (code_id)`.
- `GWAERZH*` (heating producers, codes 74xx) and `GWAERZW*` (hot-water
  producers, 76xx) are disjoint ranges of one conceptual domain, so they are
  unioned into `code.waermeerzeuger` — otherwise the pivoted installation table
  below could not carry a single foreign key.

Validation on load is stricter than the foreign keys alone: `stage.to_code()`
checks each value against `code.gwr_code` **for its own Merkmal**, so a heating
code appearing in a hot-water column is rejected even though
`code.waermeerzeuger` holds both ranges. A code the catalogue does not know
becomes NULL and is counted, rather than failing the load.

### Four heating installations become rows, not sixteen columns

The CSV flattens up to four installations into 16 columns:

```
GWAERZH1 GENH1 GWAERSCEH1 GWAERDATH1   ──┐
GWAERZH2 GENH2 GWAERSCEH2 GWAERDATH2     │   gwr.gebaeude_waermeerzeuger
GWAERZW1 GENW1 GWAERSCEW1 GWAERDATW1     ├──▶  (egid, zweck, rang) PK
GWAERZW2 GENW2 GWAERSCEW2 GWAERDATW2   ──┘      0..4 rows per building
```

In INTERLIS terms this is a `0..4` structure attribute, not four optional
attribute groups. For Basel-Stadt that is 123 917 rows against 32 265
buildings, and it makes `heating_mix` a `GROUP BY` instead of a four-way
`UNION`.

### Streets are lifted out of the entrance rows

`STRNAME`/`STRNAMK`/`STRINDX`/`STRSP`/`STROFFIZIEL` repeat on every entrance of
the same street, and `ESID` is the street's own federal identifier — a `1..n`
the export has flattened. 33 781 entrances in Basel-Stadt resolve to 1 074
streets.

### Optional relationships are modelled as optional

Discovered by loading the real data rather than assumed:

- **Nine cantons have no districts at all** (UR, OW, NW, GL, ZG, BS, AI, NE,
  GE). swissBOUNDARIES3D leaves `bezirksnummer` empty for their 141
  municipalities instead of inventing one, so `au.gemeinde.bezirksnummer` is a
  nullable foreign key. Consequence: `aggregate_by_admin_unit(level="bezirk")`
  returns nothing for those cantons.
- The dataset also carries 11 `Kantonsgebiet` and 2 `Kommunanz` rows in the
  municipality layer, and 13 rows with no canton at all (border fragments), so
  `kantonsnummer` is nullable too and `objektart` tells you which rows are real
  municipalities.
- `gwr.gebaeude.gemeinde_bfs_nummer` is nullable because the GWR and
  swissBOUNDARIES3D have different reference dates and a merger can leave a
  municipality number without a boundary. `gemeinde_name_gwr` keeps the name the
  register delivered either way. With the 2026-01 boundaries and the current
  MADD export this is 0 rows for Basel-Stadt — the loader prints the count on
  every run.
- Canton abbreviations are **not** in swissBOUNDARIES3D (its `icc` is the
  country code) and appear in the GWR only as free text, so
  `code.kanton_kuerzel` is 26 rows of static reference data in the DDL.

### What is deliberately not normalised

- `gwr.eingang` keeps `plz4`/`plz_ortschaft` as the register delivered them
  rather than joining to `pa.plz_perimeter`. The two come from different
  publishers and disagree in places; keeping both lets you see that. Use
  `locate_point` for the authoritative perimeter.
- `api.*` views denormalise hard on purpose — municipality, canton and every
  code label are repeated on each row. They exist for a language model, which
  should not have to discover a seven-table join before answering "how many
  buildings in Riehen".

## Constraints that caught real problems

`CHECK` constraints on `baujahr` (500–2100), `baumonat`, `abbruchjahr >=
baujahr`, `plz4` (1000–9999), `anz_zimmer` (0–60), `rang IN (1,2)`, and a
`waermeerzeuger_not_empty` check so a row exists only if it says something.
Every one of them passed on the real Basel-Stadt data — which is the point of
writing them: they are the assertion that the loader's casts did what they
claim.

## Why no INTERLIS toolchain

The brief was INTERLIS *thinking*, and the thinking is what paid off: explicit
domains, topic separation, honest cardinalities, and a model that says what is
optional.

An actual toolchain would mean `ili2pg` (Java) in the loader image to read the
`.xtf` transfer files that swisstopo publishes alongside the GeoPackage. That
is a real option and it would give a schema generated from the official model
file. It is not used here because:

- it adds a JRE to an otherwise 90 MB Alpine loader, on a stack that is meant to
  run on a Raspberry Pi;
- `ili2pg` generates its own table and column naming (`t_id`, `t_ili_tid`,
  enumeration tables per attribute), which is good for round-tripping INTERLIS
  and poor for a model a language model is supposed to read;
- the GWR — the most interesting dataset here — is not published as INTERLIS at
  all, so half the schema would be hand-written regardless.

If you want the INTERLIS route, `swissboundaries3d_<edition>_2056_5728.xtf.zip`
is in the same STAC item the loader already reads.
