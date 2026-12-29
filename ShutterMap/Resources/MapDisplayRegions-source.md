# Map display regional rule — source and limitations

This asset limits ShutterMap’s optional regional display adaptation. It combines a global Natural Earth base with a detailed coastal land refinement. It is not an official map-provider coverage map or a runtime MapKit provider detector. Only display coordinates are projected; recorded locations, GPX, EXIF and Photos-library coordinates stay WGS84. Standard mode returns the supplied values unchanged. The caller chooses whether adaptation is enabled.

## Source and permission

- Natural Earth, Admin 0 map units, version 5.1.1, downloaded 2026-09-10.
- [Layer documentation](https://www.naturalearthdata.com/downloads/10m-cultural-vectors/10m-admin-0-details/).
- [Original archive](https://naturalearth.s3.amazonaws.com/10m_cultural/ne_10m_admin_0_map_units.zip).
- [Public-domain terms](https://www.naturalearthdata.com/about/terms-of-use/): modification and redistribution, including commercial use, are permitted. Made with Natural Earth.
- The original `.prj` specifies GCS_WGS_1984 / D_WGS_1984, longitude and latitude in degrees.
- Scale is **1:10,000,000**. “10m” in this dataset name does **not** mean 10-metre accuracy. Coastlines, small islands and administrative boundaries are generalized and may be outdated; no surveyed accuracy is implied.

Original ZIP: 5,003,719 bytes; SHA-256 `45bebe2aaf8bf42b9daf4428594925bcb11eabd32fe9dc6e0acf681438053eb5`.

## Reproducible extraction

Select the four map-unit `GU_A3` identifiers `CHN`, `HKG`, `MAC`, and `TWN`. These identifiers select geographic features for a display rule, not a statement about sovereignty or a map service contract. Keep all 77 rings and 15,113 vertices; round coordinates to seven decimal places and remove only consecutive duplicates created by that rounding. This introduces no separate geometry simplification, but does not improve the original geographic accuracy.

Match undirected edges against **all** original map units using the same rounded coordinates:

- Edges shared by two selected features are internal to the selected union and excluded from the uncertainty boundary: 14 unique segments.
- Edges shared with a non-selected feature are external land-border segments: 5,903 segments.
- Remaining selected edges are treated as coastline: 9,105 segments.

The original schema-1 `MapDisplayRegions.json` stored these rings and land/internal edge indices without duplicated coordinate arrays: 405,955 bytes, SHA-256 `6896cdbd49bed2cdf52ecf676f29b4c4626bb46b3bcea2c7cd94b62ab7dde0fb`. Schema 2 retains the base geometry unchanged and adds the coastal refinement below. Its complete resource is 11,681,689 bytes, SHA-256 `0726597317dffafc90b7e3b57e2f8c6c68cf0f8ecb43aa7b8e539ba942f006b9`. The policy pins that digest and schema revision 2; missing, changed or invalid assets leave display coordinates unchanged. The generator additionally checks the canonical Natural Earth core digest before rebuilding.

## Coastal land refinement (2026-10-24)

The generalized base omits some small islands and reclaimed ground. Within the processing window `[110, 21.5, 122.5, 31.5]` (west, south, east, north in WGS84), membership is therefore replaced by actual OpenStreetMap-derived **land polygons**. The rectangle selects a source dataset; it is never itself a region to correct. Open sea inside the window remains outside coverage. The window ends west of foreign Japanese islands and north of Philippine islands; regional controls for nearby foreign islands remain outside. Outside this window the original Natural Earth base is retained.

- Source: [OSM land polygons, split, WGS84](https://osmdata.openstreetmap.de/data/land-polygons.html), derived from `natural=coastline` by the upstream coastline processor.
- [Input archive](https://osmdata.openstreetmap.de/download/land-polygons-split-4326.zip); source data date recorded in its README: **2026-10-23T00:00:00Z**.
- Input archive: 928,504,538 bytes; SHA-256 `d7cd469ac7b3f7149af42b858b21beea9aa033c16fe79c6929675f878a4d88f9`.
- Copyright 2026 OpenStreetMap contributors. The resulting `MapDisplayRegions.json` database is distributed under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/). Attribution and a machine-readable copy are accessible from Settings → Map Display. The app source code is separate from this database license.

The extraction clips source polygons to the processing window and unions overlapping source tiles before any membership decisions. Topology-preserving simplification uses 0.00002 degrees (at most about 2.3 metres in angular displacement here, **not** a claim about source geographic accuracy). The land is then partitioned into 0.25-degree cells so a point does not scan a whole mainland coastline. Shells and holes are retained, coordinates are rounded to seven decimals, and artificial cell/window edges are marked `internalEdges`; they must not be treated as coastline. No city-radius exceptions, landmark-dependent geometry or sea buffers are added.

The refinement contains 12,179 cell-clipped polygons, 443,605 vertices and 6,980 internal edges, retaining all 10,216 original island/land components.

The source archive URL is mutable. `Scripts/GenerateMapCoastalCoverage.py` requires its recorded SHA-256, or the SHA-pinned clipped intermediate. It refuses a silently changed input. The clipped full-resolution intermediate used locally is `build/map-coastal-land-osm-20261023.geojson`; it is internal rebuild input, not an app runtime dependency. Shapely is required only by the offline generator, not by the app. The JSON resource remains self-contained and hash checked at runtime. Rebuild the complete resource into a reviewable temporary file with:

```sh
python3 Scripts/GenerateMapCoastalCoverage.py \
  --coastal-land build/map-coastal-land-osm-20261023.geojson \
  --base-asset ShutterMap/Resources/MapDisplayRegions.json \
  --output /tmp/MapDisplayRegions.json
```

Use the pinned Shapely 2.0.7 / GEOS 3.11.4 developer environment. Only after reviewing the resulting resource should its digest in the Swift policy be updated.

## Behavior and uncertainty

The policy first requires membership in the detailed land polygons within the refinement window, or the original selected polygon union elsewhere. All outside points remain WGS84, even where the converter’s numerical rectangle would accept them. No landmark or city exceptions are encoded.

Inside points within 2,000 metres of an external land border remain unchanged with `boundaryUncertain`. Interior points near coastlines may be projected with `correctedNearCoast`; suppressing all coastal points within 2 km would exclude the independently sourced Hong Kong Clock Tower reference and much of Macau. Points numerically on a coastline (distance no more than 0.1 metre) remain unchanged; that threshold only guards on-edge ambiguity, not geographic accuracy. Exact boundary membership can resolve to outside instead, which also leaves the point unchanged.

Other interior points use the existing approximate WGS84-to-GCJ02 converter. Converter failure leaves the original coordinate unchanged. `Projection.corrected` identifies whether projection actually occurred, allowing the caller to split rendered tracks at adaptation boundaries. The 2 km margin is a conservative product rule, not a published provider tolerance; it cannot resolve all inaccurate polygons, reclaimed land, small islands or disputed boundaries.

Local MapKit snapshots on 2026-10-24 using independently sourced landmark coordinates support adaptation at Tiananmen, Hong Kong Clock Tower and Taipei 101, while the Seoul N Seoul Tower control aligns using WGS84. This observation is limited to those images, host and date. It does not establish global provider behavior, and provider changes may require standard-mode fallback. Public geographic polygons must never be presented as official MapKit service coverage.

## Bounded local verification

On 2026-10-24, the new coastal regressions first failed against the original resource, then passed with schema 2. They cover 16 land controls (including Nangan, Beigan, Gulangyu, Putuo, both airports and Hong Kong reclaimed areas), nine sea/foreign-island exclusions, four synthetic display-run continuity cases and exact partition seams. Coordinates are approximate geographic controls, not surveyed fixes. One initially proposed Putuo control was found to be offshore and replaced with a genuine land control rather than changing the geometry to fit it.

The real Swift policy was also checked against 2,221 independent full-resolution source-land controls, including deterministic random samples and exact cell seams: zero membership mismatches. Standard mode preserves supplied double bit patterns; missing/corrupt resources retain original values. The original external land-border protection stays in force. The source-ZIP and clipped-GeoJSON generation paths produced identical bytes, and wrong input hashes failed without writing an output.

Local unoptimized Swift timing on this Mac: resource loading about 2 seconds; 2,401 inland projections about 0.006 seconds, dense Hong Kong airport projections about 1.1 seconds, and Nangan projections about 0.6 seconds. These are local diagnostics, not device performance promises.

Actual MapKit shoreline overlays at Nangan and Hong Kong airport show that the corrected candidate removes the large overall offset on this host's current standard basemap. Local shore and reclamation details can still differ. These checks do not establish GNSS accuracy, complete global map alignment or behavior under every regional MapKit service. The app retains Standard mode, with an explanation in Settings, when the device's basemap differs.

Final repair validation: macOS 62/62 and iPhone simulator 62/62 focused regressions passed, including the mixed-region viewport endpoint regression and Chinese/English resources. Four system-location UI tests passed after resetting location permission, covering the first grant, latest-point selection, improved precision, regional Beijing, the same stored record in Standard, foreign Tokyo, Nangan and Hong Kong airport. Receipts now observe the exact plan installed in the real map view. The Release iOS simulator build passed; its bundled resource matches the pinned digest and contains no DEBUG verification callback. This is local QA, not an upload or store release.
