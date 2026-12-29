import Foundation
import XCTest
@testable import ShutterMap

final class CoordinateConversionRegressionTests: XCTestCase {
    private typealias Coordinate = GeographicCoordinate
    private typealias Converter = GeographicCoordinateConverter

    func testGeneratedArchiveOwnershipRecognizesPreWGS84LancetWithoutMixingLegacyPointNamespaces() throws {
        let name = "ShutterMap-2026-09-07"
        let time = "<time>2026-09-07T10:00:00.000Z</time>"
        let source = "<sm:source>timedGPS</sm:source>"
        let accuracy = "<sm:accuracy>5.00000000</sm:accuracy>"
        let point = "<trkpt lat=\"31.00000000\" lon=\"121.00000000\"><ele>4.00000000</ele>\(time)<extensions>\(source)\(accuracy)</extensions></trkpt>"
        func archive(secondPoint: String) throws -> GPXImporter.ParsedDocument {
            let xml = """
            <gpx version="1.1" creator="ShutterMap" xmlns="http://www.topografix.com/GPX/1/1" xmlns:sm="https://lancet.studio/shuttermap/1" xmlns:old="https://bbtech.studio/shuttermap/1">
              <metadata><name>\(name)</name>\(time)</metadata>
              <trk><name>\(name)</name><trkseg>\(point)\(secondPoint)</trkseg></trk>
            </gpx>
            """
            return try GPXImporter.document(from: Data(xml.utf8))
        }
        XCTAssertTrue(try archive(secondPoint: point).isGeneratedArchive(named: name + ".gpx"))
        for changedPoint in [
            point.replacingOccurrences(of: "sm:", with: "old:"),
            point.replacingOccurrences(of: accuracy, with: accuracy.replacingOccurrences(of: "sm:", with: "old:")),
            point.replacingOccurrences(of: source, with: ""),
            point.replacingOccurrences(of: accuracy, with: ""),
            point.replacingOccurrences(of: "<ele>4.00000000</ele>", with: ""),
            point.replacingOccurrences(of: "</extensions>", with: "<sm:id>\(UUID().uuidString)</sm:id></extensions>")
        ] {
            let document = try archive(secondPoint: changedPoint)
            XCTAssertEqual(document.points.count, 2)
            XCTAssertFalse(document.isGeneratedArchive(named: name + ".gpx"))
        }
    }

    func testGeneratedArchiveOwnershipRecognizesPublishedBBTechAndRejectsUnrepresentableMetadata() throws {
        let filename = "ShutterMap-2026-08-07.gpx"
        let name = "ShutterMap-2026-08-07"
        let timestamp = "2026-08-07T10:00:00.000Z"
        let legacy = """
        <gpx version="1.1" creator="ShutterMap" xmlns="http://www.topografix.com/GPX/1/1" xmlns:shuttermap="https://bbtech.studio/shuttermap/1">
          <metadata><name>\(name)</name><time>\(timestamp)</time></metadata>
          <trk><name>\(name)</name><trkseg>
            <trkpt lat="31" lon="121"><ele>10</ele><time>\(timestamp)</time>
              <extensions><shuttermap:source>timedGPS</shuttermap:source><shuttermap:accuracy>6</shuttermap:accuracy></extensions>
            </trkpt>
          </trkseg></trk>
        </gpx>
        """
        let parsed = try GPXImporter.document(from: Data(legacy.utf8))
        XCTAssertTrue(parsed.isGeneratedArchive(named: filename))
        XCTAssertFalse(parsed.isGeneratedArchive(named: "ShutterMap.gpx"))
        let modern = GPXExporter.string(points: parsed.points, name: filename, preservingPointIdentifiers: true)
        XCTAssertTrue(try GPXImporter.document(from: Data(modern.utf8)).isGeneratedArchive(named: filename))
        let note = "<desc>Keep this route description</desc>"
        for edited in [
            legacy.replacingOccurrences(of: "creator=\"ShutterMap\"", with: "creator=\"RoutePlanner\""),
            legacy.replacingOccurrences(of: "<shuttermap:accuracy>6</shuttermap:accuracy>", with: ""),
            legacy.replacingOccurrences(of: "<trk><name>\(name)</name>", with: "<trk><name>My route</name>"),
            legacy.replacingOccurrences(of: "</metadata>", with: "\(note)</metadata>"),
            modern.replacingOccurrences(of: "</trkpt>", with: "\(note)</trkpt>"),
            modern.replacingOccurrences(of: "</trkpt>", with: "<name>Hilltop</name></trkpt>"),
            modern.replacingOccurrences(of: "</shuttermap:source>", with: "</shuttermap:source><custom xmlns=\"urn:example\">keep</custom>"),
            modern.replacingOccurrences(of: "</trkseg>", with: "</trkseg><trkseg></trkseg>")
        ] {
            let document = try GPXImporter.document(from: Data(edited.utf8))
            XCTAssertEqual(document.points.count, 1, "Ownership checks must preserve normal imports")
            XCTAssertFalse(document.isGeneratedArchive(named: filename))
        }
    }

    func testReferenceSystemsHaveStableDistinctIdentifiers() {
        XCTAssertEqual(CoordinateReferenceSystem.allCases.map(\.id), ["wgs84", "gcj02", "bd09"])
    }

    func testWGS84GlobalFortyTwoSamplesRemainBitForBitUnchanged() throws {
        // Synthetic geographic coverage, not surveyed physical control points.
        let points: [Coordinate] = [
            .init(latitude: 39.9042, longitude: 116.4074),
            .init(latitude: 31.2304, longitude: 121.4737),
            .init(latitude: 22.3193, longitude: 114.1694),
            .init(latitude: 22.1987, longitude: 113.5439),
            .init(latitude: 25.0330, longitude: 121.5654),
            .init(latitude: 35.6762, longitude: 139.6503),
            .init(latitude: 37.5665, longitude: 126.9780),
            .init(latitude: 28.6139, longitude: 77.2090),
            .init(latitude: 1.3521, longitude: 103.8198),
            .init(latitude: 13.7563, longitude: 100.5018),
            .init(latitude: 21.0278, longitude: 105.8342),
            .init(latitude: 3.1390, longitude: 101.6869),
            .init(latitude: -6.2088, longitude: 106.8456),
            .init(latitude: 14.5995, longitude: 120.9842),
            .init(latitude: 47.9212, longitude: 106.9186),
            .init(latitude: 27.7172, longitude: 85.3240),
            .init(latitude: 27.4728, longitude: 89.6390),
            .init(latitude: 55.7558, longitude: 37.6173),
            .init(latitude: 43.1155, longitude: 131.8855),
            .init(latitude: -33.8688, longitude: 151.2093),
            .init(latitude: -41.2865, longitude: 174.7762),
            .init(latitude: -17.7134, longitude: 178.0650),
            .init(latitude: 51.5074, longitude: -0.1278),
            .init(latitude: 48.8566, longitude: 2.3522),
            .init(latitude: 52.5200, longitude: 13.4050),
            .init(latitude: 59.9139, longitude: 10.7522),
            .init(latitude: 30.0444, longitude: 31.2357),
            .init(latitude: -1.2921, longitude: 36.8219),
            .init(latitude: -33.9249, longitude: 18.4241),
            .init(latitude: 6.5244, longitude: 3.3792),
            .init(latitude: 40.7128, longitude: -74.0060),
            .init(latitude: 49.2827, longitude: -123.1207),
            .init(latitude: 19.4326, longitude: -99.1332),
            .init(latitude: -23.5505, longitude: -46.6333),
            .init(latitude: -34.6037, longitude: -58.3816),
            .init(latitude: -33.4489, longitude: -70.6693),
            .init(latitude: 0, longitude: 0),
            .init(latitude: 90, longitude: 180),
            .init(latitude: -90, longitude: -180),
            .init(latitude: -0.0, longitude: -0.0),
            .init(latitude: 45, longitude: 179.9999999),
            .init(latitude: -45, longitude: -179.9999999)
        ]
        XCTAssertEqual(points.count, 42)
        for point in points {
            for result in [
                try Converter.toWGS84(point, source: .wgs84),
                try Converter.fromWGS84(point, target: .wgs84)
            ] {
                XCTAssertEqual(result.latitude.bitPattern, point.latitude.bitPattern)
                XCTAssertEqual(result.longitude.bitPattern, point.longitude.bitPattern)
            }
        }
    }

    func testMITReferenceForwardVector() throws {
        // Author's published vector, not an Amap official calibration sample.
        // wandergis/coordtransform @ 606c6f3b57b6f1d60458793fea39928d2b11b637, README.md.
        let result = try Converter.fromWGS84(
            .init(latitude: 39.915, longitude: 116.404), target: .gcj02
        )
        assertCoordinate(result, latitude: 39.91640428150164, longitude: 116.41024449916938)
    }

    func testMITReferenceGCJInverseRecoversForwardSample() throws {
        let result = try Converter.toWGS84(
            .init(latitude: 39.91640428150164, longitude: 116.41024449916938), source: .gcj02
        )
        assertCoordinate(result, latitude: 39.915, longitude: 116.404)
    }

    func testMITReferenceBDVectorUsesAngularScaleRatherThanPlainPi() throws {
        // Author's GCJ(116.404,39.915) -> BD09(116.41036949371029,39.92133699351021).
        // Convert GCJ to internal WGS84 first to exercise the public API only.
        let wgs = try Converter.toWGS84(.init(latitude: 39.915, longitude: 116.404), source: .gcj02)
        let bd = try Converter.fromWGS84(wgs, target: .bd09)
        assertCoordinate(bd, latitude: 39.92133699351021, longitude: 116.41036949371029)
        let restoredWGS = try Converter.toWGS84(bd, source: .bd09)
        let restoredGCJ = try Converter.fromWGS84(restoredWGS, target: .gcj02)
        assertCoordinate(restoredGCJ, latitude: 39.915, longitude: 116.404)
    }

    func testExplicitSourceProducesDifferentInterpretationsOfSameNumbers() throws {
        let input = Coordinate(latitude: 39.915, longitude: 116.404)
        let wgs = try Converter.toWGS84(input, source: .wgs84)
        let gcj = try Converter.toWGS84(input, source: .gcj02)
        let bd = try Converter.toWGS84(input, source: .bd09)
        XCTAssertEqual(wgs, input)
        XCTAssertNotEqual(wgs, gcj)
        XCTAssertNotEqual(gcj, bd)
    }

    func testGCJAndBDRoundTripsAcrossSyntheticModelGrid() throws {
        var count = 0
        for longitude in stride(from: 74.0, through: 134.0, by: 4) {
            for latitude in stride(from: 5.0, through: 53.0, by: 4) {
                let original = Coordinate(latitude: latitude, longitude: longitude)
                for system in [CoordinateReferenceSystem.gcj02, .bd09] {
                    let converted = try Converter.fromWGS84(original, target: system)
                    let restored = try Converter.toWGS84(converted, source: system)
                    assertCoordinate(restored, latitude: latitude, longitude: longitude)
                }
                count += 1
            }
        }
        XCTAssertEqual(count, 208)
    }

    func testNearModelEdgesRoundTripEvenWhenForwardOutputCrossesRange() throws {
        for latitude in [3.860001, 53.549999] {
            for longitude in [73.660001, 135.049999] {
                let original = Coordinate(latitude: latitude, longitude: longitude)
                for system in [CoordinateReferenceSystem.gcj02, .bd09] {
                    let shifted = try Converter.fromWGS84(original, target: system)
                    let restored = try Converter.toWGS84(shifted, source: system)
                    assertCoordinate(restored, latitude: latitude, longitude: longitude)
                }
            }
        }
    }

    func testSubToleranceCornerStillRoundTrips() throws {
        let original = Coordinate(latitude: 3.8600000000001, longitude: 73.6600000000001)
        for system in [CoordinateReferenceSystem.gcj02, .bd09] {
            let shifted = try Converter.fromWGS84(original, target: system)
            let restored = try Converter.toWGS84(shifted, source: system)
            let roundingTolerance = 512 * max(original.latitude.ulp, original.longitude.ulp)
            XCTAssertEqual(restored.latitude, original.latitude, accuracy: roundingTolerance)
            XCTAssertEqual(restored.longitude, original.longitude, accuracy: roundingTolerance)
        }
    }

    func testNearestRepresentableInteriorCornersAndEdgesRoundTrip() throws {
        let lowerLatitude = Double(3.86).nextUp
        let upperLatitude = Double(53.55).nextDown
        let lowerLongitude = Double(73.66).nextUp
        let upperLongitude = Double(135.05).nextDown
        let points = [
            Coordinate(latitude: lowerLatitude, longitude: lowerLongitude),
            Coordinate(latitude: lowerLatitude, longitude: upperLongitude),
            Coordinate(latitude: upperLatitude, longitude: lowerLongitude),
            Coordinate(latitude: upperLatitude, longitude: upperLongitude),
            Coordinate(latitude: lowerLatitude, longitude: 105),
            Coordinate(latitude: upperLatitude, longitude: 105),
            Coordinate(latitude: 35, longitude: lowerLongitude),
            Coordinate(latitude: 35, longitude: upperLongitude)
        ]
        for original in points {
            for system in [CoordinateReferenceSystem.gcj02, .bd09] {
                let shifted = try Converter.fromWGS84(original, target: system)
                let restored = try Converter.toWGS84(shifted, source: system)
                XCTAssertGreaterThan(restored.latitude, 3.86)
                XCTAssertLessThan(restored.latitude, 53.55)
                XCTAssertGreaterThan(restored.longitude, 73.66)
                XCTAssertLessThan(restored.longitude, 135.05)
                // The formula couples axes; longitude rounding also affects latitude.
                let roundingTolerance = 512 * max(original.latitude.ulp, original.longitude.ulp)
                XCTAssertEqual(restored.latitude, original.latitude, accuracy: roundingTolerance)
                XCTAssertEqual(restored.longitude, original.longitude, accuracy: roundingTolerance)
            }
        }
    }

    func testNearestRepresentableOutsideValuesRemainUnsupportedForwardInputs() {
        let outside = [
            Coordinate(latitude: Double(3.86).nextDown, longitude: 105),
            Coordinate(latitude: Double(53.55).nextUp, longitude: 105),
            Coordinate(latitude: 35, longitude: Double(73.66).nextDown),
            Coordinate(latitude: 35, longitude: Double(135.05).nextUp)
        ]
        for point in outside {
            for system in [CoordinateReferenceSystem.gcj02, .bd09] {
                XCTAssertThrowsError(try Converter.fromWGS84(point, target: system)) {
                    XCTAssertEqual($0 as? CoordinateConversionError, .unsupportedModelRange)
                }
            }
        }
    }

    func testBoundaryRoundingCannotAdmitOutsideModelReferenceVectors() {
        // Independent MIT reference formula evaluated at WGS84 corners 1e-8°
        // outside the supported bounds, without its identity fallback. These
        // are invalid model inputs, not samples generated by this converter.
        let gcj = [
            Coordinate(latitude: 3.8593485476124165, longitude: 73.66278450576408),
            Coordinate(latitude: 53.5524906781862, longitude: 135.05952104775145)
        ]
        let bd = [
            Coordinate(latitude: 3.865486561359663, longitude: 73.66929426747834),
            Coordinate(latitude: 53.55809293597912, longitude: 135.06620008807053)
        ]
        for (system, points) in [(CoordinateReferenceSystem.gcj02, gcj), (.bd09, bd)] {
            for point in points {
                XCTAssertThrowsError(try Converter.toWGS84(point, source: system)) {
                    XCTAssertEqual($0 as? CoordinateConversionError, .unsupportedModelRange)
                }
            }
        }
    }

    func testCriticalMeridianAndAdjacentFloatingPointValuesRemainConvertible() throws {
        // The reference formula has sqrt(abs(longitude - 105)); convergence
        // must handle its cusp both inside the model and beside both edges.
        for latitude in [Double(3.86).nextUp, 35, Double(53.55).nextDown] {
            for longitude in [105.0, Double(105).nextUp, Double(105).nextDown, 105 - 1e-10, 105 + 1e-10] {
                let original = Coordinate(latitude: latitude, longitude: longitude)
                for system in [CoordinateReferenceSystem.gcj02, .bd09] {
                    let shifted = try Converter.fromWGS84(original, target: system)
                    let restored = try Converter.toWGS84(shifted, source: system)
                    assertCoordinate(restored, latitude: latitude, longitude: longitude)
                    XCTAssertGreaterThan(restored.latitude, 3.86)
                    XCTAssertLessThan(restored.latitude, 53.55)
                }
            }
        }
    }

    func testModelLimitsRejectConversionWithoutRejectingValidWGS84() throws {
        let limits: [Coordinate] = [
            .init(latitude: 3.86, longitude: 105),
            .init(latitude: 53.55, longitude: 105),
            .init(latitude: 35, longitude: 73.66),
            .init(latitude: 35, longitude: 135.05),
            .init(latitude: 51.5074, longitude: -0.1278),
            .init(latitude: -33.8688, longitude: 151.2093)
        ]
        for point in limits {
            XCTAssertEqual(try Converter.toWGS84(point, source: .wgs84), point)
            for target in [CoordinateReferenceSystem.gcj02, .bd09] {
                XCTAssertThrowsError(try Converter.fromWGS84(point, target: target)) {
                    XCTAssertEqual($0 as? CoordinateConversionError, .unsupportedModelRange)
                }
            }
        }
    }

    func testUnsupportedSourceIsNotReturnedAsSuccessfulIdentity() {
        let london = Coordinate(latitude: 51.5074, longitude: -0.1278)
        for source in [CoordinateReferenceSystem.gcj02, .bd09] {
            XCTAssertThrowsError(try Converter.toWGS84(london, source: source)) {
                XCTAssertEqual($0 as? CoordinateConversionError, .unsupportedModelRange)
            }
        }
    }

    func testInverseEnvelopeDoesNotMakeUnsupportedRecoveredPointValid() {
        // In the solver's small input envelope, but well beyond model support.
        let point = Coordinate(latitude: 35, longitude: 73.63)
        for source in [CoordinateReferenceSystem.gcj02, .bd09] {
            XCTAssertThrowsError(try Converter.toWGS84(point, source: source)) {
                XCTAssertEqual($0 as? CoordinateConversionError, .unsupportedModelRange)
            }
        }
    }

    func testNonfiniteAndOutOfRangeCoordinatesFailForEverySourceAndTarget() {
        let invalid: [Coordinate] = [
            .init(latitude: .nan, longitude: 116),
            .init(latitude: 39, longitude: .nan),
            .init(latitude: .infinity, longitude: 116),
            .init(latitude: 39, longitude: -.infinity),
            .init(latitude: 90.000001, longitude: 0),
            .init(latitude: -90.000001, longitude: 0),
            .init(latitude: 0, longitude: 180.000001),
            .init(latitude: 0, longitude: -180.000001)
        ]
        for point in invalid {
            for system in CoordinateReferenceSystem.allCases {
                XCTAssertThrowsError(try Converter.toWGS84(point, source: system)) {
                    XCTAssertEqual($0 as? CoordinateConversionError, .invalidCoordinate)
                }
                XCTAssertThrowsError(try Converter.fromWGS84(point, target: system)) {
                    XCTAssertEqual($0 as? CoordinateConversionError, .invalidCoordinate)
                }
            }
        }
    }

    func testInverseRejectsNonfiniteForwardResult() {
        let point = Coordinate(latitude: 35, longitude: 105)
        XCTAssertThrowsError(try Converter.solveInverse(target: point, initial: point) { _ in
            .init(latitude: .nan, longitude: 105)
        }) {
            XCTAssertEqual($0 as? CoordinateConversionError, .invalidCoordinate)
        }
    }

    func testNonconvergingInverseStopsAtFixedLimitAndThrows() {
        let point = Coordinate(latitude: 35, longitude: 105)
        var calls = 0
        XCTAssertThrowsError(try Converter.solveInverse(target: point, initial: point) { _ in
            calls += 1
            return .init(latitude: 35.01, longitude: 105.01)
        }) {
            XCTAssertEqual($0 as? CoordinateConversionError, .didNotConverge)
        }
        XCTAssertEqual(calls, 12)
        XCTAssertEqual(calls, Converter.maximumInverseIterations)
    }

    func testInverseRequiresResidualSuccessBeforeReturning() throws {
        let target = Coordinate(latitude: 35, longitude: 105)
        var calls = 0
        let result = try Converter.solveInverse(target: target, initial: target) { point in
            calls += 1
            return .init(latitude: point.latitude + 0.002, longitude: point.longitude + 0.003)
        }
        XCTAssertEqual(calls, 2)
        assertCoordinate(result, latitude: 34.998, longitude: 104.997)
    }

    private func assertCoordinate(
        _ coordinate: Coordinate, latitude: Double, longitude: Double,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // A numerical-model tolerance, not a claim about official map accuracy.
        XCTAssertEqual(coordinate.latitude, latitude, accuracy: 1e-8, file: file, line: line)
        XCTAssertEqual(coordinate.longitude, longitude, accuracy: 1e-8, file: file, line: line)
    }
}
