import CryptoKit
import Foundation

/// A regional display compatibility rule, not a MapKit provider detector.
/// Stored locations, GPX, EXIF and Photos-library coordinates remain WGS84.
enum MapDisplayCoordinatePolicy {
    static let schemaRevision = 2
    static let resourceName = "MapDisplayRegions"
    static let resourceSHA256 = "0726597317dffafc90b7e3b57e2f8c6c68cf0f8ecb43aa7b8e539ba942f006b9"

    enum Status: String, Equatable, Sendable {
        case standard
        case corrected
        case correctedNearCoast
        case outsideRegion
        case boundaryUncertain
        case assetUnavailable
        case invalidCoordinate
        case conversionFailed
    }

    struct Projection: Equatable, Sendable {
        let latitude: Double
        let longitude: Double
        let status: Status

        var corrected: Bool { status == .corrected || status == .correctedNearCoast }
    }

    private static let bundledCoverage: Coverage? = {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? Coverage(data: data)
    }()

    static func project(
        latitude: Double, longitude: Double, correctionEnabled: Bool
    ) -> Projection {
        // Do not load a resource or normalize even signed zero in standard mode.
        guard correctionEnabled else {
            return Projection(latitude: latitude, longitude: longitude, status: .standard)
        }
        return project(latitude: latitude, longitude: longitude,
                       correctionEnabled: true, coverage: bundledCoverage)
    }

    /// The explicit coverage argument permits isolated tests of a missing or
    /// invalid asset, without changing process-wide bundle or user settings.
    static func project(
        latitude: Double, longitude: Double, correctionEnabled: Bool, coverage: Coverage?
    ) -> Projection {
        func unchanged(_ status: Status) -> Projection {
            Projection(latitude: latitude, longitude: longitude, status: status)
        }
        guard correctionEnabled else { return unchanged(.standard) }
        guard latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            return unchanged(.invalidCoordinate)
        }
        guard let coverage else { return unchanged(.assetUnavailable) }
        let point = Vertex(longitude: longitude, latitude: latitude)
        guard coverage.contains(point) else { return unchanged(.outsideRegion) }
        let nearby = coverage.nearbyBoundary(to: point)
        // Protect both sides of an international land boundary. The caller
        // cannot turn an ambiguous land-border point into a corrected point.
        guard !nearby.land && !nearby.exactCoast else { return unchanged(.boundaryUncertain) }
        do {
            let projected = try GeographicCoordinateConverter.fromWGS84(
                GeographicCoordinate(latitude: latitude, longitude: longitude), target: .gcj02
            )
            return Projection(latitude: projected.latitude, longitude: projected.longitude,
                              status: nearby.coast ? .correctedNearCoast : .corrected)
        } catch {
            // The numerical converter has its own smaller supported range.
            // A geographic match does not permit extrapolating that formula.
            return unchanged(.conversionFailed)
        }
    }

    struct Coverage: Sendable {
        private let regions: [Region]
        private let coastalRefinements: [CoastalRefinement]
        private let boundaryIndex: [Cell: [Segment]]
        private let uncertaintyMeters: Double

        init(data: Data) throws {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == resourceSHA256 else { throw AssetError.invalid }
            let asset = try JSONDecoder().decode(Asset.self, from: data)
            guard asset.schemaRevision == schemaRevision,
                  asset.coordinateReferenceSystem == "WGS84",
                  asset.sourceVersion == "5.1.1",
                  asset.uncertaintyMeters == 2_000,
                  asset.regions.count == 4,
                  Set(asset.regions.map(\.id)) == Set(["CHN", "HKG", "MAC", "TWN"]),
                  asset.coastalRefinements.count == 1 else {
                throw AssetError.invalid
            }
            var loaded: [Region] = []
            var index: [Cell: [Segment]] = [:]
            for region in asset.regions {
                guard !region.rings.isEmpty else { throw AssetError.invalid }
                var rings: [Ring] = []
                for item in region.rings {
                    let vertices = item.vertices
                    guard vertices.count >= 4, vertices.first == vertices.last,
                          vertices.allSatisfy(\.isValid) else { throw AssetError.invalid }
                    let land = Set(item.landEdges), internalEdges = Set(item.internalEdges)
                    guard land.count == item.landEdges.count,
                          internalEdges.count == item.internalEdges.count,
                          land.isDisjoint(with: internalEdges),
                          land.union(internalEdges).allSatisfy({ $0 >= 0 && $0 < vertices.count - 1 }) else {
                        throw AssetError.invalid
                    }
                    rings.append(Ring(vertices: vertices, bounds: Bounds(vertices)))
                    for edge in 0..<(vertices.count - 1) where !internalEdges.contains(edge) {
                        let segment = Segment(a: vertices[edge], b: vertices[edge + 1],
                                              isLand: land.contains(edge))
                        Self.index(segment, into: &index)
                    }
                }
                loaded.append(Region(rings: rings, bounds: Bounds(rings.flatMap(\.vertices))))
            }
            regions = loaded
            coastalRefinements = try asset.coastalRefinements.map { item in
                // This window selects a detailed coastline asset, never a
                // rectangle of coordinates to correct. Sea inside stays outside.
                guard item.bounds == [110, 21.5, 122.5, 31.5],
                      item.source == "OpenStreetMap", !item.polygons.isEmpty else {
                    throw AssetError.invalid
                }
                let bounds = Bounds(west: item.bounds[0], south: item.bounds[1],
                                    east: item.bounds[2], north: item.bounds[3])
                var polygons: [Region] = []
                var polygonIndex: [Cell: [Int]] = [:]
                var coastIndex: [Cell: [Segment]] = [:]
                for polygon in item.polygons {
                    guard !polygon.isEmpty else { throw AssetError.invalid }
                    var rings: [Ring] = []
                    for item in polygon {
                        let vertices = item.vertices
                        guard vertices.count >= 4, vertices.first == vertices.last,
                              vertices.allSatisfy({ $0.isValid && bounds.contains($0) }) else {
                            throw AssetError.invalid
                        }
                        let internalEdges = Set(item.internalEdges)
                        guard internalEdges.count == item.internalEdges.count,
                              internalEdges.allSatisfy({ $0 >= 0 && $0 < vertices.count - 1 }) else {
                            throw AssetError.invalid
                        }
                        rings.append(Ring(vertices: vertices, bounds: Bounds(vertices)))
                        for edge in 0..<(vertices.count - 1) where !internalEdges.contains(edge) {
                            let a = vertices[edge], b = vertices[edge + 1]
                            // Cell/window clipping edges are declared internal,
                            // so they cannot become false coast uncertainty.
                            Self.index(Segment(a: a, b: b, isLand: false), into: &coastIndex)
                        }
                    }
                    let region = Region(rings: rings, bounds: Bounds(rings.flatMap(\.vertices)))
                    let low = Cell(region.bounds.west, region.bounds.south)
                    let high = Cell(region.bounds.east, region.bounds.north)
                    for x in low.x...high.x {
                        for y in low.y...high.y {
                            polygonIndex[Cell(x: x, y: y), default: []].append(polygons.count)
                        }
                    }
                    polygons.append(region)
                }
                return CoastalRefinement(bounds: bounds, regions: polygons,
                                         regionIndex: polygonIndex, boundaryIndex: coastIndex)
            }
            boundaryIndex = index
            uncertaintyMeters = asset.uncertaintyMeters
        }

        private static func index(_ segment: Segment, into index: inout [Cell: [Segment]]) {
            let bounds = Bounds([segment.a, segment.b])
            let low = Cell(bounds.west, bounds.south), high = Cell(bounds.east, bounds.north)
            for x in low.x...high.x {
                for y in low.y...high.y {
                    index[Cell(x: x, y: y), default: []].append(segment)
                }
            }
        }

        fileprivate func contains(_ point: Vertex) -> Bool {
            if let refinement = coastalRefinements.first(where: { $0.bounds.contains(point) }) {
                return (refinement.regionIndex[Cell(point.longitude, point.latitude)] ?? [])
                    .contains { refinement.regions[$0].contains(point) }
            }
            return regions.contains { $0.contains(point) }
        }

        fileprivate func nearbyBoundary(to point: Vertex) -> (land: Bool, coast: Bool, exactCoast: Bool) {
            let latitudeRadius = uncertaintyMeters / 110_000
            let longitudeRadius = latitudeRadius / max(0.1, cos(point.latitude * .pi / 180))
            let low = Cell(point.longitude - longitudeRadius, point.latitude - latitudeRadius)
            let high = Cell(point.longitude + longitudeRadius, point.latitude + latitudeRadius)
            let refinement = coastalRefinements.first { $0.bounds.contains(point) }
            var nearLand = false, nearCoast = false, exactCoast = false
            for x in low.x...high.x {
                for y in low.y...high.y {
                    let cell = Cell(x: x, y: y)
                    let original = (boundaryIndex[cell] ?? []).filter {
                        refinement == nil || $0.isLand
                    }
                    let detailed = refinement?.boundaryIndex[cell] ?? []
                    for segment in original + detailed {
                        // Retain every original external land-border safeguard;
                        // refined land replaces only the old generalized coast.
                        let distance = segment.distanceMeters(to: point)
                        guard distance <= uncertaintyMeters else { continue }
                        if segment.isLand { nearLand = true }
                        else {
                            nearCoast = true
                            // Only floating-point/on-edge ambiguity; this is
                            // not a claim of sub-metre geographic precision.
                            exactCoast = exactCoast || distance <= 0.1
                        }
                    }
                }
            }
            return (nearLand, nearCoast, exactCoast)
        }
    }

    private enum AssetError: Error { case invalid }
    private struct Asset: Decodable {
        let schemaRevision: Int
        let coordinateReferenceSystem: String
        let sourceVersion: String
        let uncertaintyMeters: Double
        let regions: [RegionData]
        let coastalRefinements: [CoastalRefinementData]
    }
    private struct CoastalRefinementData: Decodable {
        let source: String
        let bounds: [Double]
        let polygons: [[CoastalRingData]]
    }
    private struct CoastalRingData: Decodable {
        let vertices: [Vertex]
        let internalEdges: [Int]
    }
    private struct RegionData: Decodable { let id: String; let rings: [RingData] }
    private struct RingData: Decodable {
        let vertices: [Vertex]
        let landEdges: [Int]
        let internalEdges: [Int]
    }
    fileprivate struct Vertex: Decodable, Equatable, Sendable {
        let longitude: Double
        let latitude: Double
        init(longitude: Double, latitude: Double) {
            self.longitude = longitude; self.latitude = latitude
        }
        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            longitude = try values.decode(Double.self)
            latitude = try values.decode(Double.self)
            guard values.isAtEnd else { throw AssetError.invalid }
        }
        var isValid: Bool {
            longitude.isFinite && latitude.isFinite
                && (-180...180).contains(longitude) && (-90...90).contains(latitude)
        }
    }
    private struct Bounds: Sendable {
        let west: Double, south: Double, east: Double, north: Double
        init(west: Double, south: Double, east: Double, north: Double) {
            self.west = west; self.south = south; self.east = east; self.north = north
        }
        init(_ vertices: [Vertex]) {
            west = vertices.map(\.longitude).min()!
            east = vertices.map(\.longitude).max()!
            south = vertices.map(\.latitude).min()!
            north = vertices.map(\.latitude).max()!
        }
        func contains(_ point: Vertex) -> Bool {
            point.longitude >= west && point.longitude <= east
                && point.latitude >= south && point.latitude <= north
        }
    }
    private struct CoastalRefinement: Sendable {
        let bounds: Bounds
        let regions: [Region]
        let regionIndex: [Cell: [Int]]
        let boundaryIndex: [Cell: [Segment]]
    }
    private struct Region: Sendable {
        let rings: [Ring]
        let bounds: Bounds
        func contains(_ point: Vertex) -> Bool {
            guard bounds.contains(point) else { return false }
            // Even/odd is applied within a polygon, never across overlapping
            // polygons. This preserves holes without cancelling overlaps.
            return rings.reduce(false) { inside, ring in
                guard ring.bounds.contains(point) else { return inside }
                return ring.contains(point) ? !inside : inside
            }
        }
    }
    private struct Ring: Sendable {
        let vertices: [Vertex]
        let bounds: Bounds
        func contains(_ point: Vertex) -> Bool {
            var inside = false
            for index in 0..<(vertices.count - 1) {
                let a = vertices[index], b = vertices[index + 1]
                // Adjacent clipped cells share an edge. Accept membership on
                // either side; actual coastline points are still rejected by
                // the independent exact-coast distance guard.
                let dx = b.longitude - a.longitude, dy = b.latitude - a.latitude
                let cross = (point.longitude - a.longitude) * dy
                    - (point.latitude - a.latitude) * dx
                if abs(cross) <= 1e-12 * max(abs(dx), abs(dy)),
                   point.longitude >= min(a.longitude, b.longitude),
                   point.longitude <= max(a.longitude, b.longitude),
                   point.latitude >= min(a.latitude, b.latitude),
                   point.latitude <= max(a.latitude, b.latitude) { return true }
                if (a.latitude > point.latitude) != (b.latitude > point.latitude),
                   point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude)
                    / (b.latitude - a.latitude) + a.longitude {
                    inside.toggle()
                }
            }
            return inside
        }
    }
    private struct Cell: Hashable, Sendable {
        let x: Int, y: Int
        init(_ longitude: Double, _ latitude: Double) {
            x = Int(floor(longitude * 4)); y = Int(floor(latitude * 4))
        }
        init(x: Int, y: Int) { self.x = x; self.y = y }
    }
    private struct Segment: Sendable {
        let a: Vertex, b: Vertex
        let isLand: Bool
        func distanceMeters(to point: Vertex) -> Double {
            let radians = Double.pi / 180
            let yScale = 6_371_008.8 * radians
            let xScale = yScale * cos(point.latitude * radians)
            let ax = (a.longitude - point.longitude) * xScale
            let ay = (a.latitude - point.latitude) * yScale
            let bx = (b.longitude - point.longitude) * xScale
            let by = (b.latitude - point.latitude) * yScale
            let dx = bx - ax, dy = by - ay
            let squared = dx * dx + dy * dy
            let t = squared > 0 ? min(1, max(0, -(ax * dx + ay * dy) / squared)) : 0
            return hypot(ax + t * dx, ay + t * dy)
        }
    }
}
