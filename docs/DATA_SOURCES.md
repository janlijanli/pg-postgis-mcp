# Data sources and licences

Three open datasets, all fetched by `loader/load.sh` and recorded in
`meta.datensatz` at load time (so the MCP servers can report their own
provenance through `list_datasets` / `db_info`).

Nothing is redistributed in this repository: the loader downloads from the
publishers on first run. Attribution is required by all three licences — if you
publish anything derived from this playground, credit the sources.

---

## 1. GWR / MADD — Federal Register of Buildings and Dwellings

| | |
|---|---|
| Publisher | Bundesamt für Statistik (BFS) / Federal Statistical Office |
| Dataset | Eidgenössisches Gebäude- und Wohnungsregister (GWR), public MADD export |
| Download | `https://public.madd.bfs.admin.ch/<canton>.zip` |
| Info | <https://www.bfs.admin.ch/bfs/en/home/registers/federal-register-buildings-dwellings.html> |
| Licence | Open use. Must provide the source. (<https://opendata.swiss/en/terms-of-use>) |
| CRS | plain LV95 easting/northing columns (`GKODE`/`GKODN`, `DKODE`/`DKODN`) → EPSG:2056 |
| Refresh | daily |

Published **per canton**, which is why this playground needs no clipping step —
`MADD_CANTONS` is a download filter. Sizes as measured on 2026-12-02:

| canton | archive | buildings | dwellings |
|---|---|---|---|
| `ai` Appenzell Innerrhoden | 3 MB | | |
| `nw` | 5 MB | | |
| `ow`, `ur` | 6 MB | | |
| `ar`, `gl` | 7 MB | | |
| `zg`, `sh` | 9 MB | | |
| **`bs` Basel-Stadt (default)** | **11 MB** | **32 265** | **126 226** |
| `ju` | 13 MB | | |
| `zh` Zürich | 116 MB | | |
| `be` Bern | 118 MB | | |

Each archive contains four tab-separated, CRLF, UTF-8 CSVs (plus a GeoJSON and
a SQLite mirror of the same data, which the loader ignores, and the official PDF
specifications, which are worth reading):

| file | what | rows (BS) |
|---|---|---|
| `gebaeude_batiment_edificio.csv` | buildings, 47 columns, `EGID` key | 32 265 |
| `eingang_entree_entrata.csv` | entrances/addresses, `EGID`+`EDID` | 33 781 |
| `wohnung_logement_abitazione.csv` | dwellings, `EGID`+`EWID` | 126 226 |
| `kodes_codes_codici.csv` | **the official trilingual Merkmalskatalog** | 405 |

`kodes_codes_codici.csv` is what makes a properly typed model possible: it is
keyed by `(CMERKM, CECODID)` — attribute name plus code value — and covers 26
enumerations (`GSTAT`, `GKAT`, `GKLAS`, `GBAUP`, `GENH1`, `GWAERZH1`, `WSTAT`,
`WSTWK`, …). See [DATA_MODEL.md](DATA_MODEL.md) for how it becomes `code.*`.

## 2. swissBOUNDARIES3D — administrative boundaries

| | |
|---|---|
| Publisher | Bundesamt für Landestopografie swisstopo |
| Download | `https://data.geo.admin.ch/ch.swisstopo.swissboundaries3d/<edition>/<edition>_2056_5728.gpkg.zip` |
| Editions | <https://data.geo.admin.ch/api/stac/v0.9/collections/ch.swisstopo.swissboundaries3d/items> |
| Info | <https://www.swisstopo.admin.ch/en/landscape-model-swissboundaries3d> |
| Licence | Open government data: free use, source must be credited (<https://www.swisstopo.admin.ch/en/terms-of-use-free-geodata-and-geoservices>) |
| CRS | EPSG:2056 (LV95), heights LN02 |
| Size | 35 MB zipped, 74 MB open |

Loaded as GeoPackage via `ogr2ogr`. Layers used: `tlm_landesgebiet` (4),
`tlm_kantonsgebiet` (26), `tlm_bezirksgebiet` (135), `tlm_hoheitsgebiet`
(2 136). `tlm_hoheitsgrenze` (the boundary lines) is not loaded.

swisstopo publishes the same package as INTERLIS `.xtf` — the dataset really is
INTERLIS-modelled, which is why its keys nest so cleanly into a hierarchy.
This playground loads the GeoPackage rather than the transfer file, for the
reasons in [DATA_MODEL.md](DATA_MODEL.md#why-no-interlis-toolchain).

## 3. Amtliches Ortschaftenverzeichnis mit Postleitzahl und Perimeter

| | |
|---|---|
| Publisher | Bundesamt für Landestopografie swisstopo |
| Download | `https://data.geo.admin.ch/ch.swisstopo-vd.ortschaftenverzeichnis_plz/ortschaftenverzeichnis_plz/ortschaftenverzeichnis_plz_2056.shp.zip` |
| Info | <https://www.swisstopo.admin.ch/en/official-directory-of-towns-and-cities> |
| Licence | Open government data: free use, source must be credited |
| CRS | EPSG:2056 |
| Size | 40 MB zipped |

Two shapefiles with a genuine foreign key between them:
`AMTOVZ_LOCALITY` (3 974 localities) and `AMTOVZ_ZIP` (4 073 postcode
perimeters, `FK_LOCALIT` → `LOCALITYID`). Set `LOAD_PLZ=0` to skip it.

---

## Why not …

- **swissTLM3D / swissTLMRegio** (lakes, rivers, land cover) would make the
  spatial joins prettier, but the smallest useful delivery is an order of
  magnitude larger than everything above put together. The administrative
  hierarchy plus postcode perimeters already give three nested polygon layers to
  join against, which is enough for a playground. `au.gemeinde.see_flaeche_ha`
  carries the lake area per municipality if you want the figure without the
  geometry.
- **A Geofabrik OSM extract** for Switzerland is ~400 MB and would dominate the
  first run.
- **Cantonal GWR portals** (Basel-Stadt and Basel-Landschaft publish nice
  labelled CSV APIs) are easier to parse but only cover one canton each and use
  per-canton schemas; the federal MADD export is uniform across all 26.
