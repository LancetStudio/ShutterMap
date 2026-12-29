#!/usr/bin/env python3
"""Generate the pinned, offline coastal refinement used by ShutterMap.

This is a developer-only source generator. The app has no Python, Shapely or
network dependency. Install Shapely 2.0.7 into a temporary environment; its
bundled GEOS 3.11.4 is pinned because geometry operations can change by version.
No source is downloaded, no output directory is created, and no app asset is
modified unless that exact path is supplied with --output. Supply --base-asset
for a complete schema 2 resource; its Natural Earth core is independently pinned
using canonical JSON with sorted keys, compact separators and UTF-8 encoding.

Examples (PYTHONPATH may point to a temporary Shapely installation):
  python3 Scripts/GenerateMapCoastalCoverage.py \
    --coastal-land build/map-coastal-land-osm-20261023.geojson \
    --output /tmp/shuttermap-coastal-refinements.json
  python3 Scripts/GenerateMapCoastalCoverage.py \
    --source-zip /tmp/land-polygons-split-4326.zip \
    --output /tmp/shuttermap-coastal-refinements.json

Source: https://osmdata.openstreetmap.de/download/land-polygons-split-4326.zip
Snapshot: 2026-10-23T00:00:00Z. This URL changes; any other hash is rejected.
Data: Copyright 2026 OpenStreetMap contributors, ODbL-1.0.
https://www.openstreetmap.org/copyright
The output is a derivative database under ODbL-1.0. App source code is separate.
"""

import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import sys
import zipfile

SOURCE_URL = "https://osmdata.openstreetmap.de/download/land-polygons-split-4326.zip"
SOURCE_DATE = "2026-10-23T00:00:00Z"
SOURCE_SHA256 = "d7cd469ac7b3f7149af42b858b21beea9aa033c16fe79c6929675f878a4d88f9"
COASTAL_LAND_SHA256 = "79ffacd247453389039930b72a48fbd5f4185ab3afba77c81011e0198ae30031"
NATURAL_EARTH_CORE_SHA256 = "310b5165b5c2dabc0257d8872b508f4f4f8c48e771fe20b812a07c1450922479"
NATURAL_EARTH_CORE_KEYS = ("coordinateReferenceSystem", "source", "sourceVersion", "uncertaintyMeters", "regions")
BOUNDS = (110.0, 21.5, 122.5, 31.5)
CELL_DEGREES = 0.25
SIMPLIFY_DEGREES = 0.00002
ROUND_DIGITS = 7
EXPECTED_SHAPELY = "2.0.7"
EXPECTED_GEOS = "3.11.4"


def verify_source(path, expected_hash):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(8 * 1024 * 1024), b""):
            digest.update(chunk)
    actual = digest.hexdigest()
    if actual != expected_hash:
        raise ValueError(f"Input SHA-256 mismatch: expected {expected_hash}, got {actual}")


def load_geometry_tools():
    try:
        import shapely
        from shapely.geometry import (GeometryCollection, LinearRing, MultiPolygon,
                                      Point, Polygon, box, shape)
        from shapely.ops import unary_union
    except ImportError as error:
        raise ValueError("This source generator requires Shapely 2.0.7 in a developer environment.") from error
    if shapely.__version__ != EXPECTED_SHAPELY or shapely.geos_version_string != EXPECTED_GEOS:
        raise ValueError("Reproducible output requires Shapely 2.0.7 and GEOS 3.11.4; got "
                         f"{shapely.__version__} / {shapely.geos_version_string}")
    return shapely, GeometryCollection, LinearRing, MultiPolygon, Point, Polygon, box, shape, unary_union


def read_exact(source, count):
    value = source.read(count)
    if len(value) != count:
        raise ValueError("Truncated source shapefile")
    return value


def polygon_parts(geometry):
    if geometry.is_empty:
        return []
    if isinstance(geometry, Polygon):
        return [geometry]
    if isinstance(geometry, (MultiPolygon, GeometryCollection)):
        return [polygon for item in geometry.geoms for polygon in polygon_parts(item)]
    return []


def from_zip(path, window):
    """Read only needed Polygon records without requiring a shapefile package."""
    verify_source(path, SOURCE_SHA256)
    selected = []
    with zipfile.ZipFile(path) as archive:
        readme = archive.read("land-polygons-split-4326/README.txt").decode("utf-8")
        if f"Date of the data used is {SOURCE_DATE}" not in readme:
            raise ValueError("Unexpected snapshot date in source archive")
        with archive.open("land-polygons-split-4326/land_polygons.shp") as source:
            header = read_exact(source, 100)
            if struct.unpack_from(">i", header, 0)[0] != 9994:
                raise ValueError("Invalid shapefile magic")
            if struct.unpack_from("<i", header, 32)[0] != 5:
                raise ValueError("Expected a Polygon shapefile")
            while True:
                record_header = source.read(8)
                if not record_header:
                    break
                if len(record_header) != 8:
                    raise ValueError("Truncated shapefile record header")
                _, words = struct.unpack(">2i", record_header)
                body = read_exact(source, words * 2)
                shape_type = struct.unpack_from("<i", body, 0)[0]
                if shape_type == 0:
                    continue
                if shape_type != 5:
                    raise ValueError(f"Unsupported shapefile type {shape_type}")
                west, south, east, north = struct.unpack_from("<4d", body, 4)
                if east < BOUNDS[0] or north < BOUNDS[1] or west > BOUNDS[2] or south > BOUNDS[3]:
                    continue
                part_count, point_count = struct.unpack_from("<2i", body, 36)
                expected_bytes = 44 + part_count * 4 + point_count * 16
                if part_count < 1 or point_count < 4 or expected_bytes != len(body):
                    raise ValueError("Invalid source polygon lengths")
                offsets = list(struct.unpack_from("<" + str(part_count) + "i", body, 44)) + [point_count]
                if offsets[0] != 0 or offsets != sorted(set(offsets)):
                    raise ValueError("Invalid source polygon parts")
                points = [struct.unpack_from("<2d", body, 44 + part_count * 4 + index * 16)
                          for index in range(point_count)]
                if not all(math.isfinite(x) and math.isfinite(y) for x, y in points):
                    raise ValueError("Non-finite source vertex")
                rings = [points[start:end] for start, end in zip(offsets, offsets[1:])]
                shells, holes = [], []
                for ring in rings:
                    if len(ring) < 4 or ring[0] != ring[-1]:
                        raise ValueError("Invalid source ring closure")
                    (holes if LinearRing(ring).is_ccw else shells).append(ring)
                if not shells:
                    raise ValueError("Source polygon has no clockwise exterior")
                shell_polygons = [Polygon(shell) for shell in shells]
                assigned_holes = [[] for _ in shells]
                for hole in holes:
                    representative = Polygon(hole).representative_point()
                    containers = [(polygon.area, index) for index, polygon in enumerate(shell_polygons)
                                  if polygon.covers(representative)]
                    if not containers:
                        raise ValueError("Source polygon has an unassigned hole")
                    assigned_holes[min(containers)[1]].append(hole)
                geometry = MultiPolygon([Polygon(shell, assigned_holes[index])
                                         for index, shell in enumerate(shells)])
                if not geometry.is_valid:
                    raise ValueError("Pinned source contains invalid geometry")
                clipped = geometry.intersection(window)
                if not clipped.is_valid:
                    raise ValueError("Clipping produced invalid source geometry")
                selected.extend(polygon_parts(clipped))
    return selected


def from_coastal_land(path, window):
    verify_source(path, COASTAL_LAND_SHA256)
    collection = json.loads(path.read_text(encoding="utf-8"))
    if collection.get("type") != "FeatureCollection" or collection.get("bbox") != list(BOUNDS):
        raise ValueError("Unexpected coastal land GeoJSON extent or type")
    selected = []
    for feature in collection["features"]:
        geometry = shape(feature["geometry"])
        if not geometry.is_valid:
            raise ValueError("Pinned coastal land GeoJSON contains invalid geometry")
        if not window.covers(geometry):
            raise ValueError("Pinned coastal land geometry exceeds the processing window")
        selected.extend(polygon_parts(geometry))
    return selected


def canonical_ring(coordinates, clockwise):
    vertices = []
    for longitude, latitude in coordinates:
        vertex = (round(longitude, ROUND_DIGITS), round(latitude, ROUND_DIGITS))
        # Avoid outputting a platform-dependent signed-zero spelling.
        vertex = tuple(0.0 if value == 0 else value for value in vertex)
        if not vertices or vertex != vertices[-1]:
            vertices.append(vertex)
    if vertices and vertices[0] == vertices[-1]:
        vertices.pop()
    if len(vertices) < 3:
        raise ValueError("A polygon component collapsed at seven-decimal precision")
    origin_x, origin_y = vertices[0]
    area_twice = sum((a[0] - origin_x) * (b[1] - origin_y)
                     - (b[0] - origin_x) * (a[1] - origin_y)
                     for a, b in zip(vertices, vertices[1:] + vertices[:1]))
    if area_twice == 0:
        raise ValueError("A polygon component has zero area after rounding")
    if (area_twice < 0) != clockwise:
        vertices.reverse()
    smallest = min(vertices)
    candidates = [vertices[index:] + vertices[:index]
                  for index, vertex in enumerate(vertices) if vertex == smallest]
    vertices = min(candidates)
    return vertices + [vertices[0]]


def canonical_polygon(polygon):
    exterior = canonical_ring(polygon.exterior.coords, clockwise=True)
    holes = sorted(canonical_ring(ring.coords, clockwise=False) for ring in polygon.interiors)
    return [exterior] + holes


def ring_bounds(vertices):
    return (min(vertex[0] for vertex in vertices), min(vertex[1] for vertex in vertices),
            max(vertex[0] for vertex in vertices), max(vertex[1] for vertex in vertices))


def artificial_edge(a, b, cell_bounds, unsplit_land):
    west, south, east, north = cell_bounds
    on_vertical = a[0] == b[0] and a[0] in (west, east)
    on_horizontal = a[1] == b[1] and a[1] in (south, north)
    if not (on_vertical or on_horizontal):
        return False
    # The pinned input has already been clipped to this processing window;
    # its outer frame is never treated as a real coastline.
    if (on_vertical and a[0] in (BOUNDS[0], BOUNDS[2])) or (
            on_horizontal and a[1] in (BOUNDS[1], BOUNDS[3])):
        return True
    # A real straight coastline can coincide with a grid line. Only exclude
    # closure edges whose midpoint is strictly inside the unsplit land geometry.
    return unsplit_land.contains(Point((a[0] + b[0]) / 2, (a[1] + b[1]) / 2))


def generate(selected):
    if not selected:
        raise ValueError("No coastal land polygons were loaded")
    # Normalize before simplification so both accepted input formats begin with
    # identical ring orientation and starting vertices. The data defines shapes;
    # no landmark, test coordinate or per-city adjustment enters this generator.
    merged = shapely.normalize(unary_union(selected))
    if not merged.is_valid:
        raise ValueError("Union produced invalid coastal land geometry")
    original_count = len(polygon_parts(merged))
    simplified = shapely.normalize(merged.simplify(SIMPLIFY_DEGREES, preserve_topology=True))
    if not simplified.is_valid or len(polygon_parts(simplified)) != original_count:
        raise ValueError("Topology-preserving simplification changed island component count")
    source_polygons = polygon_parts(simplified)
    tree = shapely.STRtree(source_polygons)
    shapely.prepare(simplified)
    result = []
    west_cell, south_cell = (round(BOUNDS[0] / CELL_DEGREES), round(BOUNDS[1] / CELL_DEGREES))
    east_cell, north_cell = (round(BOUNDS[2] / CELL_DEGREES), round(BOUNDS[3] / CELL_DEGREES))
    for x in range(west_cell, east_cell):
        for y in range(south_cell, north_cell):
            cell_bounds = (x * CELL_DEGREES, y * CELL_DEGREES,
                           (x + 1) * CELL_DEGREES, (y + 1) * CELL_DEGREES)
            cell = box(*cell_bounds)
            candidates = tree.query(cell, predicate="intersects")
            for index in sorted(int(value) for value in candidates):
                clipped = source_polygons[index].intersection(cell)
                for polygon in polygon_parts(clipped):
                    rings = canonical_polygon(polygon)
                    rounded = Polygon(rings[0], rings[1:])
                    if not rounded.is_valid:
                        raise ValueError("Seven-decimal rounding produced invalid geometry")
                    output_rings = []
                    for vertices in rings:
                        internal = [edge for edge, (a, b) in enumerate(zip(vertices, vertices[1:]))
                                    if artificial_edge(a, b, cell_bounds, simplified)]
                        output_rings.append({"vertices": vertices, "internalEdges": internal})
                    result.append(output_rings)
    result.sort(key=lambda rings: (ring_bounds(rings[0]["vertices"]),
                                   tuple(tuple(ring["vertices"]) for ring in rings)))
    return {"source": "OpenStreetMap", "bounds": list(BOUNDS), "sourceDate": SOURCE_DATE,
            "sourceSHA256": SOURCE_SHA256, "polygons": result}


def read_base_asset(path):
    asset = json.loads(path.read_text(encoding="utf-8"))
    if asset.get("schemaRevision") not in (1, 2):
        raise ValueError("The base asset must use schema revision 1 or 2")
    core = {key: asset[key] for key in NATURAL_EARTH_CORE_KEYS}
    canonical = json.dumps(core, sort_keys=True, ensure_ascii=False,
                           separators=(",", ":"), allow_nan=False).encode("utf-8")
    actual = hashlib.sha256(canonical).hexdigest()
    if actual != NATURAL_EARTH_CORE_SHA256:
        raise ValueError("Natural Earth base core SHA-256 mismatch: expected "
                         f"{NATURAL_EARTH_CORE_SHA256}, got {actual}")
    return asset


def complete_asset(base, refinement):
    asset = dict(base)
    asset["schemaRevision"] = 2
    asset["coastalRefinements"] = [refinement]
    asset["license"] = "ODbL-1.0"
    asset["attribution"] = "Copyright 2026 OpenStreetMap contributors; Natural Earth public-domain base"
    return asset


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    source_group = parser.add_mutually_exclusive_group(required=True)
    source_group.add_argument("--source-zip", type=Path, help="Exact pinned OSM land-polygons-split-4326.zip")
    source_group.add_argument("--coastal-land", type=Path, help="Exact pinned clipped coastal land GeoJSON")
    parser.add_argument("--base-asset", type=Path,
                        help="Optional pinned Natural Earth schema 1/2 asset; emit a complete schema 2 resource")
    parser.add_argument("--output", required=True, type=Path,
                        help="Write only this refinement JSON, or complete resource when --base-asset is supplied")
    args = parser.parse_args()
    if not args.output.parent.is_dir():
        parser.error("The output parent directory must already exist; no directory is created.")
    input_path = args.source_zip or args.coastal_land
    if input_path.resolve() == args.output.resolve():
        parser.error("The output must not overwrite the source input.")
    try:
        global shapely, GeometryCollection, LinearRing, MultiPolygon, Point, Polygon, box, shape, unary_union
        (shapely, GeometryCollection, LinearRing, MultiPolygon, Point, Polygon,
         box, shape, unary_union) = load_geometry_tools()
        base = read_base_asset(args.base_asset) if args.base_asset else None
        window = box(*BOUNDS)
        selected = from_zip(args.source_zip, window) if args.source_zip else from_coastal_land(args.coastal_land, window)
        result = generate(selected)
        output = complete_asset(base, result) if base is not None else result
        encoded = (json.dumps(output, ensure_ascii=False, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")
        args.output.write_bytes(encoded)
        vertices = sum(len(ring["vertices"]) for polygon in result["polygons"] for ring in polygon)
        internal = sum(len(ring["internalEdges"]) for polygon in result["polygons"] for ring in polygon)
        print(json.dumps({"output": str(args.output), "bytes": len(encoded),
                          "sha256": hashlib.sha256(encoded).hexdigest(),
                          "polygons": len(result["polygons"]), "vertices": vertices,
                          "internalEdges": internal, "simplifyToleranceDegrees": SIMPLIFY_DEGREES,
                          "cellDegrees": CELL_DEGREES}, separators=(",", ":")))
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        parser.exit(1, f"error: {error}\n")


if __name__ == "__main__":
    main()
