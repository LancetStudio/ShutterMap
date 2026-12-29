import Foundation
import XCTest
@testable import ShutterMap

final class CoordinateImportIntegrationTests: XCTestCase {
    private func xml(_ coordinates: [GeographicCoordinate], metadata: String = "") -> Data {
        let body = coordinates.enumerated().map { index, coordinate in
            """
            <trkpt lat="\(coordinate.latitude)" lon="\(coordinate.longitude)">
              <ele>37.25</ele><time>2026-09-08T01:00:\(String(format: "%02d", index * 5))Z</time>
              <extensions><shuttermap:accuracy>8</shuttermap:accuracy></extensions>
            </trkpt>
            """
        }.joined()
        return Data("""
        <gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" xmlns:shuttermap="https://lancet.studio/shuttermap/1">
          \(metadata)<trk><trkseg>\(body)</trkseg></trk>
        </gpx>
        """.utf8)
    }

    @MainActor
    func testDeclaredSourceIsNormalizedBeforeStorageAndAllConsumers() throws {
        let originals = [GeographicCoordinate(latitude: 45.68819, longitude: 126.587676),
                         GeographicCoordinate(latitude: 39.9042, longitude: 116.4074)]
        for source in CoordinateReferenceSystem.allCases {
            // Synthetic supplier packets exercise the actual import and durable
            // downstream chain. Converter calibration is tested independently.
            let encoded = try originals.map {
                try GeographicCoordinateConverter.fromWGS84($0, target: source)
            }
            let input = xml(encoded)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suite = "CoordinateImportIntegrationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let sourceURL = directory.appendingPathComponent("supplier.gpx")
            try input.write(to: sourceURL)
            let parsed = try GPXImporter.points(from: sourceURL, coordinateSystem: source)
            let store = TrackStore(storageDirectory: directory.appendingPathComponent("store"), defaults: defaults)
            XCTAssertEqual(try store.importNewPoints(parsed).count, 2)
            let reopened = TrackStore(storageDirectory: directory.appendingPathComponent("store"), defaults: defaults)
            XCTAssertEqual(reopened.points.count, 2)
            let saved = reopened.points.sorted { $0.timestamp < $1.timestamp }
            let output = GPXExporter.string(points: saved, name: "Normalized")
            XCTAssertTrue(output.contains("<shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem>"))
            let exported = try GPXImporter.points(from: Data(output.utf8))
            XCTAssertEqual(exported.count, 2)
            for index in originals.indices {
                let actual = saved[index]
                let original = originals[index]
                XCTAssertEqual(actual.latitude, original.latitude, accuracy: 0.000001)
                XCTAssertEqual(actual.longitude, original.longitude, accuracy: 0.000001)
                XCTAssertEqual(actual.timestamp, parsed[index].timestamp)
                XCTAssertEqual(actual.altitude, 37.25)
                XCTAssertEqual(actual.source, .importedGPX)
                let photo = PhotoLibraryLocationFactory.location(for: actual)
                XCTAssertEqual(photo.coordinate.latitude, actual.latitude)
                XCTAssertEqual(photo.coordinate.longitude, actual.longitude)
                XCTAssertEqual(actual.cloudPayloadVersion.latitude, actual.latitude)
                XCTAssertEqual(actual.cloudPayloadVersion.longitude, actual.longitude)
                XCTAssertEqual(exported[index].latitude, actual.latitude, accuracy: 0.00000001)
                XCTAssertEqual(exported[index].longitude, actual.longitude, accuracy: 0.00000001)
                let render = DayTrackRenderPlan(track: DayTrack(day: actual.timestamp, points: [actual]))
                XCTAssertEqual(render.displayCoordinates.first?.latitude, actual.latitude)
                XCTAssertEqual(render.displayCoordinates.first?.longitude, actual.longitude)
            }
            XCTAssertEqual(try Data(contentsOf: sourceURL), input)
            // Export/reimport cannot silently apply the supplier transform again.
            for wrongSource in [CoordinateReferenceSystem.gcj02, .bd09] {
                XCTAssertThrowsError(try GPXImporter.points(from: Data(output.utf8), coordinateSystem: wrongSource))
            }
        }
    }

    func testDefaultStandardGPXDoesNotGuessCountryOrCreator() throws {
        let originals = [GeographicCoordinate(latitude: 45.68819, longitude: 126.587676),
                         GeographicCoordinate(latitude: 33.4533577, longitude: 126.5774068),
                         GeographicCoordinate(latitude: -33.87, longitude: 151.21),
                         GeographicCoordinate(latitude: 51.5074, longitude: -0.1278)]
        let data = xml(originals)
        for creator in ["AMap", "Baidu", "NAD27", "ShutterMap"] {
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
                .replacingOccurrences(of: "creator=\"test\"", with: "creator=\"\(creator)\"")
            let points = try GPXImporter.points(from: Data(text.utf8))
            XCTAssertEqual(points.map(\.latitude), originals.map(\.latitude))
            XCTAssertEqual(points.map(\.longitude), originals.map(\.longitude))
        }
    }

    func testUnrelatedNamespaceCannotDeclareOrOverrideCoordinateSystem() throws {
        let point = GeographicCoordinate(latitude: 39.91, longitude: 116.4)
        let input = xml([point], metadata: """
        <metadata><extensions><other:coordinateSystem xmlns:other="https://example.invalid/">WGS84</other:coordinateSystem></extensions></metadata>
        """)
        let normalized = try XCTUnwrap(GPXImporter.points(from: input, coordinateSystem: .gcj02).first)
        XCTAssertGreaterThan(abs(normalized.longitude - point.longitude), 0.001)
    }

    func testContradictoryOrMalformedOwnMarkerIsRejected() {
        let point = GeographicCoordinate(latitude: 39.91, longitude: 116.4)
        for body in ["<shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem><shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem>",
                     "<shuttermap:coordinateSystem>NAD27</shuttermap:coordinateSystem>",
                     "<shuttermap:coordinateSystem><value>WGS84</value></shuttermap:coordinateSystem>"] {
            XCTAssertThrowsError(try GPXImporter.points(from: xml([point], metadata:
                "<metadata><extensions>\(body)</extensions></metadata>")))
        }
    }

    func testFailedConversionDoesNotReturnPartiallyNormalizedFile() {
        let points = [GeographicCoordinate(latitude: 39.91, longitude: 116.4),
                      GeographicCoordinate(latitude: 51.5074, longitude: -0.1278)]
        for source in [CoordinateReferenceSystem.gcj02, .bd09] {
            XCTAssertThrowsError(try GPXImporter.points(from: xml(points), coordinateSystem: source))
        }
    }

    @MainActor
    func testReparsedGCJAndBDFilesDeduplicateAcrossStoreReopen() throws {
        let originals = [GeographicCoordinate(latitude: 45.68819, longitude: 126.587676),
                         GeographicCoordinate(latitude: 39.9042, longitude: 116.4074)]
        for source in [CoordinateReferenceSystem.gcj02, .bd09] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suite = "CoordinateReparsedImportTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let input = xml(try originals.map {
                try GeographicCoordinateConverter.fromWGS84($0, target: source)
            })
            let supplierURL = directory.appendingPathComponent("supplier.gpx")
            try input.write(to: supplierURL)
            let storageDirectory = directory.appendingPathComponent("store")
            let store = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            let first = try GPXImporter.points(from: supplierURL, coordinateSystem: source)
            XCTAssertEqual(first.count, 2)
            let originalIDs = Set(first.map(\.id))
            XCTAssertEqual(Set(try store.importNewPoints(first).map(\.id)), originalIDs)

            // Read the unchanged file again: UUID-based filtering cannot make
            // this pass, so the normalized time/coordinate deduplication runs.
            let second = try GPXImporter.points(from: supplierURL, coordinateSystem: source)
            XCTAssertEqual(second.count, 2)
            XCTAssertTrue(Set(second.map(\.id)).isDisjoint(with: originalIDs))
            XCTAssertTrue(try store.importNewPoints(second).isEmpty)
            XCTAssertEqual(store.points.count, 2)

            let reopened = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            XCTAssertEqual(reopened.points.count, 2)
            let third = try GPXImporter.points(from: supplierURL, coordinateSystem: source)
            XCTAssertEqual(third.count, 2)
            XCTAssertTrue(Set(third.map(\.id)).isDisjoint(with: originalIDs.union(second.map(\.id))))
            XCTAssertTrue(try reopened.importNewPoints(third).isEmpty)
            let persisted = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            let saved = persisted.points.sorted { $0.timestamp < $1.timestamp }
            XCTAssertEqual(saved.count, 2)
            XCTAssertEqual(Set(saved.map(\.id)), originalIDs)
            for (actual, expected) in zip(saved, originals) {
                XCTAssertEqual(actual.latitude, expected.latitude, accuracy: 0.000001)
                XCTAssertEqual(actual.longitude, expected.longitude, accuracy: 0.000001)
            }
            XCTAssertEqual(try Data(contentsOf: supplierURL), input)
        }
    }

    @MainActor
    func testExportedWGS84ReimportsWithoutDuplicatesAfterSourceConversion() throws {
        let originals = [GeographicCoordinate(latitude: 45.68819, longitude: 126.587676),
                         GeographicCoordinate(latitude: 39.9042, longitude: 116.4074)]
        for source in [CoordinateReferenceSystem.gcj02, .bd09] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suite = "CoordinateExportReimportTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let supplierBytes = xml(try originals.map {
                try GeographicCoordinateConverter.fromWGS84($0, target: source)
            })
            let supplierURL = directory.appendingPathComponent("supplier.gpx")
            try supplierBytes.write(to: supplierURL)
            let storageDirectory = directory.appendingPathComponent("store")
            let store = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            let normalized = try GPXImporter.points(from: supplierURL, coordinateSystem: source)
            XCTAssertEqual(try store.importNewPoints(normalized).count, 2)
            let originalIDs = Set(store.points.map(\.id))
            let exportedBytes = Data(GPXExporter.string(points: store.points, name: "Normalized").utf8)
            let exportedURL = directory.appendingPathComponent("normalized.gpx")
            try exportedBytes.write(to: exportedURL)
            XCTAssertTrue(String(decoding: exportedBytes, as: UTF8.self).contains(
                "<shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem>"
            ))

            let reopened = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            // Omit coordinateSystem intentionally: the exported file must use
            // the ordinary WGS84 import path, independent of its supplier.
            let reparsed = try GPXImporter.points(from: exportedURL)
            XCTAssertEqual(reparsed.count, 2)
            XCTAssertTrue(Set(reparsed.map(\.id)).isDisjoint(with: originalIDs))
            for (actual, expected) in zip(reparsed.sorted { $0.timestamp < $1.timestamp }, originals) {
                XCTAssertEqual(actual.latitude, expected.latitude, accuracy: 0.000001)
                XCTAssertEqual(actual.longitude, expected.longitude, accuracy: 0.000001)
            }
            XCTAssertTrue(try reopened.importNewPoints(reparsed).isEmpty)
            let persisted = TrackStore(storageDirectory: storageDirectory, defaults: defaults)
            XCTAssertEqual(persisted.points.count, 2)
            XCTAssertEqual(Set(persisted.points.map(\.id)), originalIDs)
            for point in persisted.points {
                let original = try XCTUnwrap(normalized.first { $0.id == point.id })
                XCTAssertEqual(point.latitude, original.latitude)
                XCTAssertEqual(point.longitude, original.longitude)
                XCTAssertEqual(point.timestamp, original.timestamp)
            }
            XCTAssertEqual(try Data(contentsOf: supplierURL), supplierBytes)
            XCTAssertEqual(try Data(contentsOf: exportedURL), exportedBytes)
        }
    }
}

extension CoordinateImportIntegrationTests {
    @MainActor
    private func withImportBoundaryStore(
        mode: LocationStorageMode = .localOnly,
        _ body: @MainActor (TrackStore) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CoordinateImportBoundary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(mode.rawValue, forKey: LocationStorageMode.defaultsKey)
        var store: TrackStore? = TrackStore(storageDirectory: directory, defaults: defaults)
        defer {
            store = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(XCTUnwrap(store))
    }

    @MainActor
    func testGPXImportContextRejectsAccountChangeBeforeCommit() async throws {
        try await withImportBoundaryStore(mode: .localAndICloud) { store in
            let accountA = String(repeating: "a", count: 64)
            let accountB = String(repeating: "b", count: 64)
            _ = try store.bind(toCloudAccountScope: accountA)
            let context = store.pointImportContext
            let parsed = try GPXImporter.points(from: self.xml([
                GeographicCoordinate(latitude: 31, longitude: 121)
            ]))
            _ = try store.bind(toCloudAccountScope: accountB)

            XCTAssertThrowsError(try store.importNewPoints(parsed, context: context))
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertFalse(store.hasPendingUpload)
            XCTAssertTrue(try store.pendingGPXMutationJournal()?.entries.isEmpty == true)
            XCTAssertTrue(try store.migrationPoints(fromCloudAccountScope: accountA).isEmpty)
            XCTAssertTrue(try store.migrationPoints(fromCloudAccountScope: accountB).isEmpty)
        }
    }

    @MainActor
    func testGPXImportContextRejectsAccountRoundTrip() async throws {
        try await withImportBoundaryStore(mode: .localAndICloud) { store in
            let accountA = String(repeating: "a", count: 64)
            let accountB = String(repeating: "b", count: 64)
            _ = try store.bind(toCloudAccountScope: accountA)
            let context = store.pointImportContext
            let parsed = try GPXImporter.points(from: self.xml([
                GeographicCoordinate(latitude: 31, longitude: 121)
            ]))
            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountB)
            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountA)

            XCTAssertThrowsError(try store.importNewPoints(parsed, context: context))
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertFalse(store.hasPendingUpload)
            XCTAssertTrue(try store.pendingGPXMutationJournal()?.entries.isEmpty == true)
        }
    }

    @MainActor
    func testGPXImportContextRejectsClearedHistory() async throws {
        try await withImportBoundaryStore { store in
            let parsed = try GPXImporter.points(from: self.xml([
                GeographicCoordinate(latitude: 31, longitude: 121)
            ]))
            XCTAssertEqual(try store.importNewPoints(parsed).count, 1)
            let context = store.pointImportContext
            XCTAssertTrue(store.removeAll())

            XCTAssertThrowsError(try store.importNewPoints(parsed, context: context))
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(try store.pendingGPXMutationJournal()?.entries.isEmpty == true)
        }
    }

    @MainActor
    func testGPXImportContextRejectsStorageModeRoundTrip() async throws {
        try await withImportBoundaryStore { store in
            let context = store.pointImportContext
            let parsed = try GPXImporter.points(from: self.xml([
                GeographicCoordinate(latitude: 31, longitude: 121)
            ]))
            try store.setStorageMode(.localAndICloud)
            try store.setStorageMode(.localOnly)

            XCTAssertThrowsError(try store.importNewPoints(parsed, context: context))
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertFalse(store.hasPendingUpload)
            XCTAssertTrue(try store.pendingGPXMutationJournal()?.entries.isEmpty == true)
        }
    }

    @MainActor
    func testGPXImportContextRejectsCancelledParsingTask() async throws {
        try await withImportBoundaryStore(mode: .localAndICloud) { store in
            _ = try store.bind(toCloudAccountScope: String(repeating: "a", count: 64))
            let context = store.pointImportContext
            let input = self.xml([
                GeographicCoordinate(latitude: 31, longitude: 121)
            ])
            let parserRelease = AsyncStream<Void>.makeStream()
            let parser = Task.detached {
                for await _ in parserRelease.stream { break }
                return try GPXImporter.points(from: input)
            }
            let operation = Task { @MainActor in
                let parsed = try await parser.value
                return try store.importNewPoints(parsed, context: context)
            }
            await Task.yield()
            operation.cancel()
            parserRelease.continuation.yield(())
            parserRelease.continuation.finish()
            do {
                _ = try await operation.value
                XCTFail("A cancelled import must not commit parsed points")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            let parsed = try await parser.value
            XCTAssertEqual(parsed.count, 1, "Detached parsing can finish after its caller was cancelled")
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertFalse(store.hasPendingUpload)
            XCTAssertTrue(try store.pendingGPXMutationJournal()?.entries.isEmpty == true)
        }
    }

    @MainActor
    func testGPXImportContextKeepsOrdinaryImportAndDeduplicationAfterRecording() async throws {
        try await withImportBoundaryStore { store in
            let context = store.pointImportContext
            let input = self.xml([GeographicCoordinate(latitude: 31, longitude: 121)])
            let parsed = try GPXImporter.points(from: input)
            let recorded = LocationPoint(timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                latitude: 51.5, longitude: -0.1, horizontalAccuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(recorded))

            XCTAssertEqual(try store.importNewPoints(parsed, context: context).count, 1)
            XCTAssertTrue(try store.importNewPoints(GPXImporter.points(from: input), context: context).isEmpty)
            XCTAssertEqual(store.points.count, 2)
            XCTAssertFalse(store.hasPendingUpload)
        }
    }
}
