import CoreLocation
import MapKit
import XCTest
@testable import ShutterMap

final class MapCoordinateRegressionTests: XCTestCase {
    // Synthetic regional anchors exercise the old coarse China bounds and all
    // hemispheres. They are regression inputs, not surveyed ground-truth fixes.
    private let regions: [(String, Double, Double)] = [
        ("Harbin", 45.68819, 126.587676), ("Beijing", 39.9042, 116.4074),
        ("Shanghai", 31.2304, 121.4737), ("Shenzhen", 22.54, 114.06),
        ("Zhuhai", 22.27, 113.58), ("Pingtan", 25.5, 119.8),
        ("Lhasa", 29.65, 91.12), ("Urumqi", 43.83, 87.62),
        ("Hong Kong", 22.28, 114.16), ("Macau", 22.20, 113.54),
        ("Taipei", 25.03, 121.56), ("Kinmen", 24.44, 118.32),
        ("Matsu", 26.16, 119.95), ("Seoul", 37.6, 127),
        ("Jeju", 33.4, 126.5), ("Fukuoka", 33.6, 130.4),
        ("Hiroshima", 34.4, 132.5), ("Tokyo", 35.68, 139.69),
        ("Vladivostok", 43.1, 131.9), ("Hanoi", 21, 105.8),
        ("New Delhi", 28.6, 77.2), ("Kathmandu", 27.7, 85.3),
        ("Ulaanbaatar", 47.9, 106.9), ("Bangkok", 13.76, 100.50),
        ("Singapore", 1.35, 103.82), ("Jakarta", -6.21, 106.85),
        ("Sydney", -33.87, 151.21), ("Auckland", -36.85, 174.76),
        ("Dubai", 25.20, 55.27), ("London", 51.51, -0.13),
        ("Paris", 48.86, 2.35), ("Reykjavik", 64.15, -21.94),
        ("Cape Town", -33.92, 18.42), ("Nairobi", -1.29, 36.82),
        ("New York", 40.71, -74.01), ("Vancouver", 49.28, -123.12),
        ("Mexico City", 19.43, -99.13), ("Sao Paulo", -23.55, -46.63),
        ("Ushuaia", -54.80, -68.30), ("Svalbard", 78.22, 15.65),
        ("Antarctica", -77.85, 166.67), ("Null Island", 0, 0)
    ]

    private func point(_ index: Int, latitude: Double, longitude: Double) -> LocationPoint {
        LocationPoint(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                      latitude: latitude, longitude: longitude, altitude: 31,
                      horizontalAccuracy: 7, source: .refinedGPS)
    }

    func testMapSelectionFollowsNewLatestObservation() throws {
        let previous = point(0, latitude: 51.5074, longitude: -0.1278)
        let current = point(30, latitude: 51.5174, longitude: -0.1278)
        var selection = TrackMapPointSelectionState()
        let initial = DayTrackRenderPlan(track: DayTrack(day: previous.timestamp, points: [previous]))
        selection.reconcile(orderedPointIDs: initial.renderedPoints.map(\.id))
        XCTAssertEqual(selection.selectedPointID, previous.id)
        let updated = DayTrackRenderPlan(track: DayTrack(day: previous.timestamp, points: [previous, current]))
        selection.reconcile(orderedPointIDs: updated.renderedPoints.map(\.id))
        let selected = try XCTUnwrap(selection.selectedPointID.flatMap { updated.renderedPointByID[$0] })
        XCTAssertEqual(selected.id, current.id, "The automatically selected map marker must follow a new fix.")
        XCTAssertEqual(selected.point.timestamp, current.timestamp)
        XCTAssertEqual(selected.displayCoordinate.latitude, current.latitude)
        XCTAssertEqual(selected.sequenceIndex, 1)
    }

    func testMapSelectionUsesUpdatedPayloadForSameLatestIdentity() throws {
        let previous = point(0, latitude: 51.5074, longitude: -0.1278)
        let replacement = LocationPoint(id: previous.id, timestamp: previous.timestamp.addingTimeInterval(30),
                                        latitude: 51.5084, longitude: -0.1278,
                                        horizontalAccuracy: 3, source: .refinedGPS)
        var selection = TrackMapPointSelectionState()
        selection.reconcile(orderedPointIDs: [previous.id])
        let updated = DayTrackRenderPlan(track: DayTrack(day: previous.timestamp, points: [replacement]))
        selection.reconcile(orderedPointIDs: updated.renderedPoints.map(\.id))
        let selected = try XCTUnwrap(selection.selectedPointID.flatMap { updated.renderedPointByID[$0] })
        XCTAssertEqual(selected.point, replacement)
        XCTAssertEqual(selected.displayCoordinate.latitude, replacement.latitude)
        XCTAssertEqual(selected.point.timestamp, replacement.timestamp)
    }

    func testMapSelectionPreservesExplicitHistoryAndCanResumeLatest() throws {
        let originals = [point(0, latitude: 51.5074, longitude: -0.1278),
                         point(30, latitude: 51.5174, longitude: -0.1278),
                         point(60, latitude: 51.5274, longitude: -0.1278),
                         point(90, latitude: 51.5374, longitude: -0.1278)]
        var selection = TrackMapPointSelectionState()
        selection.reconcile(orderedPointIDs: Array(originals.prefix(2)).map(\.id))
        selection.select(originals[0].id, orderedPointIDs: Array(originals.prefix(2)).map(\.id))
        let plan = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp,
                                                    points: Array(originals.prefix(3))))
        selection.reconcile(orderedPointIDs: plan.renderedPoints.map(\.id))
        XCTAssertEqual(selection.selectedPointID, originals[0].id,
                       "A new fix must preserve an explicitly selected historical location.")
        selection.select(originals[2].id, orderedPointIDs: plan.renderedPoints.map(\.id))
        let updated = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp, points: originals))
        selection.reconcile(orderedPointIDs: updated.renderedPoints.map(\.id))
        XCTAssertEqual(selection.selectedPointID, originals[3].id,
                       "Selecting the latest location resumes following incoming observations.")
        selection.select(originals[0].id, orderedPointIDs: updated.renderedPoints.map(\.id))
        selection.reconcile(orderedPointIDs: [originals[3].id])
        XCTAssertEqual(selection.selectedPointID, originals[3].id)
        selection.reconcile(orderedPointIDs: [])
        XCTAssertNil(selection.selectedPointID)
    }

    func testStandardDisplayPreservesRegionalCoordinateInputs() throws {
        for (name, latitude, longitude) in regions {
            let original = point(0, latitude: latitude, longitude: longitude)
            let track = DayTrack(day: original.timestamp, points: [original])
            let plan = DayTrackRenderPlan(track: track)
            let rendered = try XCTUnwrap(plan.renderedPointByID[original.id], name)
            XCTAssertEqual(rendered.point, original, name)
            XCTAssertEqual(rendered.displayCoordinate.latitude, latitude, name)
            XCTAssertEqual(rendered.displayCoordinate.longitude, longitude, name)
            XCTAssertEqual(plan.displayCoordinates.first?.latitude, latitude, name)
            XCTAssertEqual(plan.displayCoordinates.first?.longitude, longitude, name)
            XCTAssertTrue(try XCTUnwrap(plan.mapBounds).contains(rendered.displayCoordinate), name)
        }
    }

    func testStoredPhotoCloudAndGPXCoordinatesRemainOriginalInEveryHemisphere() throws {
        for (name, latitude, longitude) in regions {
            let original = point(0, latitude: latitude, longitude: longitude)
            let plan = DayTrackRenderPlan(track: DayTrack(day: original.timestamp, points: [original]))
            let photo = PhotoLibraryLocationFactory.location(for: original)
            let cloud = original.cloudPayloadVersion
            let parsed = try XCTUnwrap(GPXImporter.points(from: Data(
                GPXExporter.string(points: [original], name: name).utf8
            )).first)
            XCTAssertEqual(photo.coordinate.latitude, latitude, name)
            XCTAssertEqual(photo.coordinate.longitude, longitude, name)
            XCTAssertEqual(cloud.latitude, latitude, name)
            XCTAssertEqual(cloud.longitude, longitude, name)
            XCTAssertEqual(parsed.latitude, latitude, accuracy: 0.00000001, name)
            XCTAssertEqual(parsed.longitude, longitude, accuracy: 0.00000001, name)
            XCTAssertEqual(plan.renderedPoints.first?.point, original, name)
            XCTAssertEqual(photo.horizontalAccuracy, original.horizontalAccuracy, name)
            XCTAssertEqual(photo.timestamp, original.timestamp, name)
        }
    }

    func testStandardDisplayKeepsDenseCrossBorderCoordinatesThroughSamplingAndGradientSegments() throws {
        let originals = (0..<2_401).map { index in
            point(index, latitude: 20 + Double(index) / 200,
                  longitude: 105 + Double(index) / 100)
        }
        let track = DayTrack(day: originals[0].timestamp, chronologicalPoints: originals)
        let plan = DayTrackRenderPlan(track: track)
        XCTAssertEqual(plan.renderedPoints.count, originals.count)
        XCTAssertEqual(plan.displayCoordinates.count, DayTrackRenderPlan.maximumDisplayPointCount)
        let expectedPairs = Set(originals.map { "\($0.latitude),\($0.longitude)" })
        for coordinate in plan.displayCoordinates + plan.timedSegments.flatMap(\.coordinates) {
            XCTAssertTrue(expectedPairs.contains("\(coordinate.latitude),\(coordinate.longitude)"),
                          "Every marker and line vertex must come from an original WGS 84 record")
        }
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
        XCTAssertEqual(plan.displayCoordinates.first?.longitude, originals.first?.longitude)
        XCTAssertEqual(plan.displayCoordinates.last?.longitude, originals.last?.longitude)
    }

    func testPolarRecordsStayIntactAndProduceFiniteMapViewports() throws {
        // MapKit limits its Mercator canvas near the poles. Keep the original
        // geographic latitude for data and metadata even when the canvas clamps it.
        for latitude in [-90.0, -89, -85, 85, 89, 90] {
            let originals = [-180.0, -90, 0, 90, 180].enumerated().map { index, longitude in
                point(index, latitude: latitude, longitude: longitude)
            }
            let plan = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp, points: originals))
            let bounds = try XCTUnwrap(plan.mapBounds)
            for value in [bounds.minX, bounds.maxX, bounds.minY, bounds.maxY,
                          bounds.mapRect.width, bounds.mapRect.height] {
                XCTAssertTrue(value.isFinite)
            }
            XCTAssertEqual(plan.renderedPoints.map { $0.displayCoordinate.latitude },
                           originals.map(\.latitude))
            XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
        }
    }

    func testTransPacificBoundsFitTheShortRouteWithoutRewritingLongitudes() throws {
        let originals = [
            point(0, latitude: -17.7, longitude: 178.1),
            point(1, latitude: -17.5, longitude: 180),
            point(2, latitude: -17.4, longitude: -180),
            point(3, latitude: -17.2, longitude: -178.1)
        ]
        let plan = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp, points: originals))
        let bounds = try XCTUnwrap(plan.mapBounds)
        XCTAssertLessThan(bounds.width, MKMapSize.world.width * 0.02)
        XCTAssertTrue(plan.renderedPoints.allSatisfy { bounds.contains($0.displayCoordinate) })
        XCTAssertEqual(plan.renderedPoints.map { $0.displayCoordinate.longitude },
                       originals.map(\.longitude))
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
    }

    func testMixedRegionalViewportRetainsItsEasternEndpoint() throws {
        // Captured by the real-map UI test: subtracting a gap from the world
        // width and adding the range start rounded Beijing one ULP outside.
        let originals = [point(0, latitude: 51.5074, longitude: -0.1278),
                         point(1, latitude: 48.2082, longitude: 16.3738),
                         point(2, latitude: 39.907359, longitude: 116.391263)]
        let plan = DayTrackRenderPlan(
            track: DayTrack(day: originals[0].timestamp, points: originals), correctionEnabled: true)
        let bounds = try XCTUnwrap(plan.mapBounds)
        XCTAssertTrue(plan.renderedPoints.allSatisfy { bounds.contains($0.displayCoordinate) })
        XCTAssertLessThan(bounds.width, MKMapSize.world.width / 2)
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
    }

    func testAntipodalDistancesRemainFiniteAndSymmetric() {
        // The spherical distance policy must remain defined when round-off
        // puts its Haversine intermediate slightly above one.
        for latitude in [-89.0, -63, -45, 0, 45, 63, 89] {
            for longitude in [0.0, 45, 179.5] {
                let oppositeLongitude = longitude + 180 > 180
                    ? longitude - 180 : longitude + 180
                let first = point(0, latitude: latitude, longitude: longitude)
                let opposite = point(1, latitude: -latitude, longitude: oppositeLongitude)
                let forward = first.distance(to: opposite)
                let reverse = opposite.distance(to: first)
                XCTAssertTrue(forward.isFinite)
                XCTAssertTrue(reverse.isFinite)
                XCTAssertEqual(forward, 6_371_000 * Double.pi, accuracy: 1)
                XCTAssertEqual(forward, reverse, accuracy: 0.000001)
                XCTAssertEqual(first.distance(to: first), 0)
            }
        }
    }

    func testNearbyDistanceCrossingDateLineUsesTheShortArc() {
        let west = point(0, latitude: 10, longitude: 179.999)
        let east = point(1, latitude: 10, longitude: -179.999)
        let shiftedWest = point(0, latitude: 10, longitude: -0.001)
        let shiftedEast = point(1, latitude: 10, longitude: 0.001)
        let distance = west.distance(to: east)
        XCTAssertTrue(distance.isFinite)
        XCTAssertGreaterThan(distance, 215)
        XCTAssertLessThan(distance, 225)
        XCTAssertEqual(distance, shiftedWest.distance(to: shiftedEast), accuracy: 0.001)
        XCTAssertEqual(distance, east.distance(to: west), accuracy: 0.000001)
    }

    // Building references are independently sourced from OSM relation 8847697,
    // way 40778038, way 338425563, way 37664321, and way 1159328965.
    // These regression values retain the display candidates reviewed against
    // actual MapKit tiles on 2026-09-10; they do not certify GNSS accuracy.
    func testChinaDisplayCompatibilityKeepsStoragePhotoCloudAndGPXInWGS84() throws {
        let landmarks: [(Double, Double)] = [
            (39.9073590, 116.3912630), (31.2419464, 121.4952604),
            (45.7681948, 126.6212774), (22.2935926, 114.1695378),
            (25.0338352, 121.5644995)
        ]
        for (latitude, longitude) in landmarks {
            let original = point(0, latitude: latitude, longitude: longitude)
            let track = DayTrack(day: original.timestamp, points: [original])
            let corrected = DayTrackRenderPlan(track: track, correctionEnabled: true)
            let rendered = try XCTUnwrap(corrected.renderedPointByID[original.id])
            XCTAssertTrue(rendered.isDisplayCorrected)
            let candidate = try GeographicCoordinateConverter.fromWGS84(
                GeographicCoordinate(latitude: latitude, longitude: longitude), target: .gcj02)
            XCTAssertEqual(rendered.displayCoordinate.latitude, candidate.latitude, accuracy: 1e-10)
            XCTAssertEqual(rendered.displayCoordinate.longitude, candidate.longitude, accuracy: 1e-10)
            XCTAssertTrue(try XCTUnwrap(corrected.mapBounds).contains(rendered.displayCoordinate))
            XCTAssertEqual(rendered.point, original)
            let photo = PhotoLibraryLocationFactory.location(for: rendered.point)
            XCTAssertEqual(photo.coordinate.latitude.bitPattern, latitude.bitPattern)
            XCTAssertEqual(photo.coordinate.longitude.bitPattern, longitude.bitPattern)
            XCTAssertEqual(rendered.point.cloudPayloadVersion, original.cloudPayloadVersion)
            let exported = GPXExporter.string(points: [rendered.point], name: "Display-only")
            let imported = try XCTUnwrap(GPXImporter.points(from: Data(exported.utf8)).first)
            XCTAssertEqual(imported.latitude, latitude, accuracy: 1e-8)
            XCTAssertEqual(imported.longitude, longitude, accuracy: 1e-8)
            let standard = DayTrackRenderPlan(track: track, correctionEnabled: false)
            XCTAssertEqual(standard.renderedPoints.first?.displayCoordinate.latitude, latitude)
            XCTAssertEqual(standard.renderedPoints.first?.displayCoordinate.longitude, longitude)
            let repeated = DayTrackRenderPlan(track: track, correctionEnabled: true)
            XCTAssertEqual(repeated.displayCoordinates.first?.latitude, rendered.displayCoordinate.latitude)
            XCTAssertEqual(repeated.displayCoordinates.first?.longitude, rendered.displayCoordinate.longitude)
        }
    }

    func testCoastalAndIslandDisplayCoveragePreservesOriginalRecords() throws {
        // Approximate inland/on-airport controls chosen independently of the
        // coverage asset. They test regional inclusion, not surveyed accuracy
        // or agreement with a particular MapKit provider's imagery.
        let controls: [(String, Double, Double)] = [
            ("Nangan west", 26.1598, 119.9499), ("Nangan east", 26.1596, 119.9520),
            ("Beigan west", 26.2250, 120.0000), ("Beigan east", 26.2248, 120.0015),
            ("Gulangyu north", 24.4470, 118.0690), ("Gulangyu south", 24.4450, 118.0680),
            ("Putuo west", 29.9820, 122.3840), ("Putuo north", 30.0020, 122.3900),
            ("Hong Kong airport west", 22.3080, 113.9185),
            ("Hong Kong airport east", 22.3120, 113.9280),
            ("Macau airport north", 22.1496, 113.5916),
            ("Macau airport south", 22.1470, 113.5930),
            ("Central west", 22.2819, 114.1589), ("Central east", 22.2820, 114.1605),
            ("Tseung Kwan O west", 22.3071, 114.2594),
            ("Tseung Kwan O east", 22.3073, 114.2601)
        ]
        for (name, latitude, longitude) in controls {
            let original = point(0, latitude: latitude, longitude: longitude)
            let track = DayTrack(day: original.timestamp, points: [original])
            let plan = DayTrackRenderPlan(track: track, correctionEnabled: true)
            let rendered = try XCTUnwrap(plan.renderedPoints.first, name)
            let projection = MapDisplayCoordinatePolicy.project(
                latitude: latitude, longitude: longitude, correctionEnabled: true)
            XCTAssertTrue(projection.corrected, "\(name): \(projection.status)")
            XCTAssertTrue(rendered.isDisplayCorrected, name)
            // A generous offset range detects an identity projection or a
            // malformed jump without pinning the approximate conversion formula.
            let offset = CLLocation(latitude: latitude, longitude: longitude).distance(from:
                CLLocation(latitude: rendered.displayCoordinate.latitude,
                           longitude: rendered.displayCoordinate.longitude))
            XCTAssertGreaterThan(offset, 100, name)
            XCTAssertLessThan(offset, 1_500, name)
            XCTAssertTrue(try XCTUnwrap(plan.mapBounds, name).contains(rendered.displayCoordinate), name)
            XCTAssertEqual(rendered.point, original, name)
            let photo = PhotoLibraryLocationFactory.location(for: rendered.point)
            XCTAssertEqual(photo.coordinate.latitude.bitPattern, latitude.bitPattern, name)
            XCTAssertEqual(photo.coordinate.longitude.bitPattern, longitude.bitPattern, name)
            XCTAssertEqual(rendered.point.cloudPayloadVersion, original.cloudPayloadVersion, name)
            let exported = GPXExporter.string(points: [rendered.point], name: name)
            let imported = try XCTUnwrap(GPXImporter.points(from: Data(exported.utf8)).first, name)
            XCTAssertEqual(imported.latitude, latitude, accuracy: 1e-8, name)
            XCTAssertEqual(imported.longitude, longitude, accuracy: 1e-8, name)
            let standard = DayTrackRenderPlan(track: track, correctionEnabled: false)
            let raw = try XCTUnwrap(standard.renderedPoints.first, name)
            XCTAssertFalse(raw.isDisplayCorrected, name)
            XCTAssertEqual(raw.displayCoordinate.latitude.bitPattern, latitude.bitPattern, name)
            XCTAssertEqual(raw.displayCoordinate.longitude.bitPattern, longitude.bitPattern, name)
            XCTAssertEqual(raw.point, original, name)
        }
    }

    func testCoastalCoverageDoesNotSplitDisplayRunsBetweenCoveredLandControls() {
        // Each synthetic route connects land controls to a nearby area already
        // covered before the coastline repair. No intermediate sea track is
        // implied. A missing coastal control must not silently split the run.
        let routes: [[(Double, Double)]] = [
            [(22.3080, 113.9185), (22.3120, 113.9280), (22.2892, 113.9413)],
            [(22.2819, 114.1589), (22.2820, 114.1605), (22.2935926, 114.1695378)],
            [(22.1496, 113.5916), (22.1470, 113.5930), (22.1466, 113.5604)],
            [(29.9820, 122.3840), (30.0020, 122.3900), (29.9342, 122.3622)]
        ]
        for (routeIndex, controls) in routes.enumerated() {
            let originals = controls.enumerated().map { index, coordinate in
                point(index, latitude: coordinate.0, longitude: coordinate.1)
            }
            let plan = DayTrackRenderPlan(
                track: DayTrack(day: originals[0].timestamp, chronologicalPoints: originals),
                correctionEnabled: true)
            let message = "coastal route \(routeIndex)"
            XCTAssertTrue(plan.renderedPoints.allSatisfy(\.isDisplayCorrected), message)
            XCTAssertEqual(Set(plan.renderedPoints.map(\.displayRunID)).count, 1, message)
            XCTAssertEqual(plan.displayPolylines.map(\.count), [originals.count], message)
            XCTAssertEqual(plan.renderedPoints.map(\.point), originals, message)
        }
    }

    func testExpandedCoastalCoverageKeepsNearbyForeignIslandsAndSeaUnshifted() throws {
        // These controls constrain regional coverage independently of its
        // polygons; a larger bounding box or blanket coastline buffer is unsafe.
        let controls: [(String, Double, Double)] = [
            ("Jeju", 33.3617, 126.5292), ("Yonaguni", 24.4667, 123.0000),
            ("Ishigaki", 24.4060, 124.1760), ("Tsushima", 34.2000, 129.2900),
            ("Sea east of Nangan", 26.1598, 119.9900),
            ("Sea south of Gulangyu", 24.4300, 118.0700),
            ("Sea east of Putuo", 29.9800, 122.4600),
            ("Sea north of Hong Kong airport", 22.3700, 113.9200),
            ("Sea southeast of Macau airport", 22.1300, 113.6100)
        ]
        for (name, latitude, longitude) in controls {
            let projection = MapDisplayCoordinatePolicy.project(
                latitude: latitude, longitude: longitude, correctionEnabled: true)
            XCTAssertEqual(projection.status, .outsideRegion, name)
            XCTAssertEqual(projection.latitude.bitPattern, latitude.bitPattern, name)
            XCTAssertEqual(projection.longitude.bitPattern, longitude.bitPattern, name)
            let original = point(0, latitude: latitude, longitude: longitude)
            let plan = DayTrackRenderPlan(
                track: DayTrack(day: original.timestamp, points: [original]), correctionEnabled: true)
            let rendered = try XCTUnwrap(plan.renderedPoints.first, name)
            XCTAssertFalse(rendered.isDisplayCorrected, name)
            XCTAssertEqual(rendered.displayCoordinate.latitude.bitPattern, latitude.bitPattern, name)
            XCTAssertEqual(rendered.displayCoordinate.longitude.bitPattern, longitude.bitPattern, name)
            XCTAssertEqual(rendered.point, original, name)
        }
    }

    func testDetailedCoverageCellSeamsDoNotBecomeFalseCoastlines() {
        // Inland controls exactly on partition lines and their intersections.
        // Cell edges are processing artefacts, never geographic uncertainty.
        for (latitude, longitude) in [(30.25, 120.0), (25.0, 121.5),
                                      (23.0, 114.0), (31.25, 121.5)] {
            for delta in [-0.0000001, 0.0, 0.0000001] {
                let projection = MapDisplayCoordinatePolicy.project(
                    latitude: latitude + delta, longitude: longitude,
                    correctionEnabled: true)
                XCTAssertTrue(projection.corrected, "\(latitude + delta),\(longitude): \(projection.status)")
            }
        }
    }

    func testChinaDisplayCompatibilityDoesNotShiftForeignCoordinatesInTheFormulaRectangle() throws {
        for (name, latitude, longitude) in regions.dropFirst(13) {
            let original = point(0, latitude: latitude, longitude: longitude)
            let plan = DayTrackRenderPlan(track: DayTrack(day: original.timestamp, points: [original]),
                                          correctionEnabled: true)
            let rendered = try XCTUnwrap(plan.renderedPoints.first, name)
            XCTAssertFalse(rendered.isDisplayCorrected, name)
            XCTAssertEqual(rendered.displayCoordinate.latitude.bitPattern, latitude.bitPattern, name)
            XCTAssertEqual(rendered.displayCoordinate.longitude.bitPattern, longitude.bitPattern, name)
        }
    }

    func testRouteStrokesBreakWhenDisplayCoordinateSystemsChange() throws {
        let originals = [
            point(0, latitude: 39.907359, longitude: 116.391263),
            point(1, latitude: 39.908, longitude: 116.392),
            point(2, latitude: 37.5512692, longitude: 126.9882959),
            point(3, latitude: 37.552, longitude: 126.989)
        ]
        let plan = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp, points: originals),
                                      correctionEnabled: true)
        XCTAssertEqual(plan.displayPolylines.count, 2)
        XCTAssertEqual(plan.displayPolylines.map(\.count), [2, 2])
        XCTAssertEqual(plan.renderedPoints.map(\.isDisplayCorrected), [true, true, false, false])
        for segment in plan.timedSegments {
            let states = segment.coordinates.map { coordinate in
                plan.renderedPoints.first {
                    $0.displayCoordinate.latitude == coordinate.latitude &&
                    $0.displayCoordinate.longitude == coordinate.longitude
                }!.isDisplayCorrected
            }
            XCTAssertEqual(Set(states).count, 1)
        }
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
    }

    func testManyDisplayBoundariesKeepTheGradientSegmentBudget() {
        let originals = (0..<1200).map { index in
            index % 4 < 2
                ? point(index, latitude: 39.907359, longitude: 116.391263)
                : point(index, latitude: 37.5512692, longitude: 126.9882959)
        }
        let plan = DayTrackRenderPlan(track: DayTrack(day: originals[0].timestamp, points: originals),
                                      correctionEnabled: true)
        XCTAssertLessThanOrEqual(plan.timedSegments.count, DayTrackRenderPlan.maximumGradientSegmentCount)
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
        XCTAssertTrue(plan.displayPolylines.allSatisfy { $0.count == 2 })
    }

    func testDenseSamplingDoesNotReconnectRunsAcrossAnOmittedBoundaryPoint() throws {
        // The global 1,200-point sampler omits index 1,199 in this input.
        // Both retained sides are corrected, but the intervening original
        // point is outside coverage and must keep those route runs separate.
        let boundaryIndex = 1_199
        var originals: [LocationPoint] = []
        for index in 0..<2_401 {
            let latitude: Double = index == boundaryIndex ? 37.5512692 : 39.907359
            let longitude: Double = index == boundaryIndex
                ? 126.9882959 : 116.391263 + Double(index) * 0.0000001
            originals.append(point(index, latitude: latitude, longitude: longitude))
        }
        let plan = DayTrackRenderPlan(
            track: DayTrack(day: originals[0].timestamp, chronologicalPoints: originals),
            correctionEnabled: true
        )
        XCTAssertFalse(plan.renderedPoints[boundaryIndex].isDisplayCorrected)
        XCTAssertEqual(plan.displayCoordinates.count, DayTrackRenderPlan.maximumDisplayPointCount)
        XCTAssertFalse(plan.displayCoordinates.contains {
            $0.longitude == originals[boundaryIndex].longitude
        }, "This fixture must exercise a boundary point omitted by sampling")
        XCTAssertEqual(plan.displayPolylines.count, 2)
        let indexByLongitude = Dictionary(uniqueKeysWithValues: plan.renderedPoints.map {
            ($0.displayCoordinate.longitude, $0.sequenceIndex)
        })
        for path in plan.displayPolylines + plan.timedSegments.map(\.coordinates) {
            let indices = try path.map { coordinate in
                try XCTUnwrap(indexByLongitude[coordinate.longitude])
            }
            XCTAssertFalse(indices.contains { $0 < boundaryIndex }
                && indices.contains { $0 > boundaryIndex },
                "Neither the backing nor gradient may bridge an omitted display boundary")
        }
        XCTAssertLessThanOrEqual(plan.timedSegments.count,
                                 DayTrackRenderPlan.maximumGradientSegmentCount)
        XCTAssertEqual(plan.renderedPoints.map(\.point), originals)
    }

    func testMissingOrCorruptDisplayCoverageKeepsOriginalCoordinates() throws {
        let rawLatitude = 39.907359, rawLongitude = 116.391263
        let missing = MapDisplayCoordinatePolicy.project(
            latitude: rawLatitude, longitude: rawLongitude,
            correctionEnabled: true, coverage: nil)
        XCTAssertEqual(missing.status, .assetUnavailable)
        XCTAssertEqual(missing.latitude, rawLatitude)
        XCTAssertEqual(missing.longitude, rawLongitude)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "MapDisplayRegions", withExtension: "json"))
        let data = try Data(contentsOf: url)
        XCTAssertNoThrow(try MapDisplayCoordinatePolicy.Coverage(data: data))
        XCTAssertThrowsError(try MapDisplayCoordinatePolicy.Coverage(data: data + Data([32])))
        XCTAssertThrowsError(try MapDisplayCoordinatePolicy.Coverage(data: Data("{}".utf8)))
        let signedZero = MapDisplayCoordinatePolicy.project(
            latitude: -0.0, longitude: -180.0, correctionEnabled: false, coverage: nil)
        XCTAssertEqual(signedZero.latitude.bitPattern, (-0.0).bitPattern)
        XCTAssertEqual(signedZero.longitude.bitPattern, (-180.0).bitPattern)
    }

    func testLandBorderUncertaintyDoesNotApplyARegionalOffset() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "MapDisplayRegions", withExtension: "json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let regions = try XCTUnwrap(object["regions"] as? [[String: Any]])
        let china = try XCTUnwrap(regions.first { $0["id"] as? String == "CHN" })
        let rings = try XCTUnwrap(china["rings"] as? [[String: Any]])
        var tested = 0
        for ring in rings {
            let vertices = try XCTUnwrap(ring["vertices"] as? [[Double]])
            let edges = try XCTUnwrap(ring["landEdges"] as? [Int])
            for edge in edges.enumerated().filter({ $0.offset % 500 == 0 }).map(\.element) {
                let latitude = (vertices[edge][1] + vertices[edge + 1][1]) / 2
                let longitude = (vertices[edge][0] + vertices[edge + 1][0]) / 2
                for delta in [-0.0001, 0.0, 0.0001] {
                    let projection = MapDisplayCoordinatePolicy.project(
                        latitude: latitude + delta, longitude: longitude, correctionEnabled: true)
                    XCTAssertFalse(projection.corrected)
                    XCTAssertEqual(projection.latitude, latitude + delta)
                    XCTAssertEqual(projection.longitude, longitude)
                    tested += 1
                }
            }
        }
        XCTAssertGreaterThan(tested, 10)
    }

    func testEveryDisplayRunReceivesVisibleColorCoverageBeyondGradientBudget() {
        func coordKey(_ coordinate: CLLocationCoordinate2D) -> String {
            "\(coordinate.latitude.bitPattern),\(coordinate.longitude.bitPattern)"
        }

        // 1. 129 independent 2-point runs (258 points alternating inside/outside coverage):
        // timedSegments stays within the 128-segment cap, and fallbackColoredSegments covers the omitted run
        // with its true time-of-day progress (not hardcoded 0.5).
        let alternating = (0..<258).map { index in
            index % 4 < 2
                ? point(index, latitude: 39.907359, longitude: 116.391263 + Double(index) * 0.00001)
                : point(index, latitude: 37.5512692, longitude: 126.9882959 + Double(index) * 0.00001)
        }
        let overBudgetPlan = DayTrackRenderPlan(
            track: DayTrack(day: alternating[0].timestamp, points: alternating),
            correctionEnabled: true
        )
        XCTAssertEqual(overBudgetPlan.displayPolylines.count, 129)
        XCTAssertLessThanOrEqual(overBudgetPlan.timedSegments.count, DayTrackRenderPlan.maximumGradientSegmentCount)
        XCTAssertEqual(overBudgetPlan.timedSegments.count + overBudgetPlan.fallbackColoredSegments.count, 129)
        let expectedRuns = Set(overBudgetPlan.displayPolylines.map { $0.map(coordKey) })
        let coloredRuns = Set((overBudgetPlan.timedSegments + overBudgetPlan.fallbackColoredSegments).map {
            $0.coordinates.map(coordKey)
        })
        XCTAssertEqual(coloredRuns, expectedRuns,
                       "Every display polyline run must receive visible color coverage without bridging boundaries.")
        let omittedSegment = try! XCTUnwrap(overBudgetPlan.fallbackColoredSegments.first)
        // Run index 127 consists of points 254 and 255; verify its progress matches point 255's timestamp.
        let expectedOmittedProgress = TrackTimeGradient.progress(for: alternating[255].timestamp)
        XCTAssertEqual(omittedSegment.progress, expectedOmittedProgress, accuracy: 1e-9,
                       "Fallback segments must retain each run's true time progress rather than a fixed midday color.")

        // 2. <= 128 runs with skewed sizes (1 large run + 100 small runs):
        // all 101 runs fit inside timedSegments with empty fallbackColoredSegments,
        // and every run's edges are actually covered by timedSegments.
        var skewed: [LocationPoint] = (0..<500).map { index in
            point(index, latitude: 39.907359, longitude: 116.391263 + Double(index) * 0.00001)
        }
        for pair in 0..<50 {
            let base = 500 + pair * 4
            skewed.append(point(base, latitude: 37.5512692, longitude: 126.9882959 + Double(pair) * 0.0001))
            skewed.append(point(base + 1, latitude: 37.5513692, longitude: 126.9882959 + Double(pair) * 0.0001))
            skewed.append(point(base + 2, latitude: 39.907359, longitude: 116.391263 + Double(pair) * 0.0001))
            skewed.append(point(base + 3, latitude: 39.907459, longitude: 116.391263 + Double(pair) * 0.0001))
        }
        let withinBudgetPlan = DayTrackRenderPlan(
            track: DayTrack(day: skewed[0].timestamp, points: skewed),
            correctionEnabled: true
        )
        XCTAssertEqual(withinBudgetPlan.displayPolylines.count, 101)
        XCTAssertLessThanOrEqual(withinBudgetPlan.timedSegments.count, DayTrackRenderPlan.maximumGradientSegmentCount)
        XCTAssertTrue(withinBudgetPlan.fallbackColoredSegments.isEmpty,
                      "When runs <= 128, every run must be covered directly by timedSegments.")
        let expectedEdges = Set(withinBudgetPlan.displayPolylines.flatMap { polyline in
            zip(polyline, polyline.dropFirst()).map { "\(coordKey($0.0))->\(coordKey($0.1))" }
        })
        let coveredEdges = Set(withinBudgetPlan.timedSegments.flatMap { segment in
            zip(segment.coordinates, segment.coordinates.dropFirst()).map { "\(coordKey($0.0))->\(coordKey($0.1))" }
        })
        XCTAssertEqual(coveredEdges, expectedEdges,
                       "Every edge of every display run (including all 100 small runs) must be covered by timedSegments.")
    }
}
