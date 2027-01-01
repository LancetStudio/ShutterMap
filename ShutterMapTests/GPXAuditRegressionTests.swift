import CloudKit
import Combine
import Foundation
import SQLite3
import XCTest
@testable import ShutterMap

@MainActor
final class GPXAuditRegressionTests: XCTestCase {
    func testManualGPXUpdateFromSavedLocationsExportsWithoutAddingAPoint() async throws {
        try await withModeJournalDefaultsFixture { directory, _, _, store, service in
            let point = self.point(at: Date().addingTimeInterval(-60).timeIntervalSince1970,
                                   source: .importedGPX, needsUpload: false)
            XCTAssertTrue(store.append(point))
            let url = self.archiveURL(in: directory, for: point)
            var syncRequests = 0
            let updated = await service.updateGPXFromSavedLocations {
                syncRequests += 1
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }
            XCTAssertTrue(updated)
            XCTAssertEqual(syncRequests, 1)
            XCTAssertEqual(store.points.map(\.id), [point.id])
            let exported = try GPXImporter.points(from: Data(contentsOf: url), preservingPointIdentifiers: true)
            XCTAssertEqual(exported.map(\.id), [point.id])
            let repeated = await service.updateGPXFromSavedLocations { syncRequests += 1 }
            XCTAssertTrue(repeated)
            XCTAssertEqual(service.status, .upToDate)
            XCTAssertEqual(syncRequests, 2)
        }
    }

    func testManualGPXUpdateWithEmptyHistoryDoesNotClaimItSavedALocation() async throws {
        try await withModeJournalDefaultsFixture { _, _, _, store, service in
            let updated = await service.updateGPXFromSavedLocations(requestSync: {})
            XCTAssertFalse(updated)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertEqual(service.status, .unavailable(L10n.text("暂无可导出的地点")))
        }
    }

    func testSavedLocationUpdateRecognizesUnchangedPastArchiveAndRestoresMissingFile() async throws {
        try await withModeJournalDefaultsFixture { directory, _, _, store, service in
            let date = Calendar.autoupdatingCurrent.startOfDay(for: Date()).addingTimeInterval(-60)
            // Construct the existing v2 wire format independently of today's encoder.
            let id = UUID()
            let zone = CKRecordZone.ID(zoneName: AppIdentity.cloudLocationZoneName,
                                       ownerName: CKCurrentUserDefaultName)
            let recordID = CKRecord.ID(recordName: id.uuidString, zoneID: zone)
            let record = CKRecord(recordType: "LocationPoint", recordID: recordID)
            record["timestamp"] = date as CKRecordValue
            record["latitude"] = 31.25 as CKRecordValue
            record["longitude"] = 121.125 as CKRecordValue
            record["accuracy"] = 8 as CKRecordValue
            record["source"] = "timedGPS" as CKRecordValue
            let decoded = CloudSyncService.decodingSummary(for: [(recordID, .success(record))])
            let point = try XCTUnwrap(decoded.points.first)
            XCTAssertEqual(point.id, id)
            XCTAssertEqual(point.source, .timedGPS)
            XCTAssertNil(point.measuredAltitude)
            XCTAssertTrue(store.append(point))
            let url = self.archiveURL(in: directory, for: point)
            var syncRequests = 0
            let first = await service.updateGPXFromSavedLocations { syncRequests += 1 }
            XCTAssertTrue(first)
            let archive = try Data(contentsOf: url)
            let priorWrite = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

            let repeated = await service.updateGPXFromSavedLocations { syncRequests += 1 }
            XCTAssertTrue(repeated)
            XCTAssertEqual(service.status.label, L10n.text("没有待更新的 GPX 文件"))
            XCTAssertEqual(try Data(contentsOf: url), archive)
            XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, priorWrite)

            try FileManager.default.removeItem(at: url)
            let restored = await service.updateGPXFromSavedLocations { syncRequests += 1 }
            XCTAssertTrue(restored)
            let restoredPoints = try GPXImporter.points(from: Data(contentsOf: url), preservingPointIdentifiers: true)
            XCTAssertEqual(restoredPoints.map(\.id), [id])
            XCTAssertEqual(restoredPoints.first?.timestamp, date)
            XCTAssertEqual(restoredPoints.first?.latitude, point.latitude)
            XCTAssertEqual(restoredPoints.first?.longitude, point.longitude)
            XCTAssertEqual(store.points.map(\.id), [point.id])
            XCTAssertEqual(syncRequests, 3)
        }
    }

    func testSavedLocationUpdateWithoutEligibleDatesDoesNotWriteFuturePoints() async throws {
        try await withModeJournalDefaultsFixture { directory, _, _, store, service in
            let future = self.point(at: Date().addingTimeInterval(86_400).timeIntervalSince1970,
                                    source: .importedGPX, needsUpload: false)
            XCTAssertTrue(store.append(future))
            let updated = await service.updateGPXFromSavedLocations(requestSync: {})
            XCTAssertFalse(updated)
            XCTAssertEqual(service.status, .unavailable(L10n.text("暂无可导出的地点")))
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.archiveURL(in: directory, for: future).path))
            XCTAssertEqual(store.points.map(\.id), [future.id])
        }
    }

    func testLegacyMillisecondDailyArchiveRegroupsOnceAfterReadingAnOldDatabase() async throws {
        let original = try XCTUnwrap(GPXDateFormatter.parse("2026-11-21T00:00:02.123900Z"))
        for (sameID, archiveFraction, expectedCount) in [
            (true, "124", 1), (false, "124", 2), (true, "12388", 2)
        ] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let dbURL = directory.appendingPathComponent("locations.sqlite")
            let id = UUID()
            _ = try sqliteValue(at: dbURL, query: """
                CREATE TABLE location_points(
                  id TEXT PRIMARY KEY, timestamp REAL, latitude REAL, longitude REAL, altitude REAL,
                  accuracy REAL, source TEXT, needs_upload INTEGER, has_remote_record INTEGER)
                """)
            _ = try sqliteValue(at: dbURL, query: """
                INSERT INTO location_points VALUES ('\(id.uuidString)', \(original.timeIntervalSince1970),
                    31, 121, 5, 8, 'importedGPX', 1, 0)
                """)
            let point = try XCTUnwrap(LocationPointDatabase(url: dbURL).loadAll().first)
            XCTAssertEqual(point.id, id)
            let old = directory.appendingPathComponent(DailyGPXPlan.filename(for: original, grouping: .daily))
            let monthly = directory.appendingPathComponent(DailyGPXPlan.filename(for: original, grouping: .monthly))
            func fixture(at url: URL, id fileID: UUID, fraction: String) throws {
                let date = try XCTUnwrap(GPXDateFormatter.parse("2026-11-21T00:00:02.\(fraction)Z"))
                let archived = LocationPoint(id: fileID, timestamp: date, latitude: 31, longitude: 121,
                                             altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
                try Data(GPXExporter.string(points: [archived], name: url.lastPathComponent,
                                            preservingPointIdentifiers: true).utf8).write(to: url)
            }
            let archiveID = sameID ? id : UUID()
            try fixture(at: old, id: archiveID, fraction: archiveFraction)
            if expectedCount == 1 {
                // The selected monthly archive can also predate the upgrade.
                try fixture(at: monthly, id: id, fraction: "124")
            }
            let tracks = [DayTrack(day: point.timestamp, points: [point])]
            let cancellation = GPXFileInspectionCancellation()
            for _ in 0..<2 {
                try DailyGPXExportService.completeCleanupLayout(
                    tracks: tracks, directory: directory, grouping: .monthly,
                    candidateFilenames: [old.lastPathComponent], cancellation: cancellation
                )
                let kept = try GPXImporter.points(from: Data(contentsOf: monthly), preservingPointIdentifiers: true)
                XCTAssertEqual(kept.count, expectedCount)
                XCTAssertTrue(kept.contains { $0.id == id && $0.timestamp == point.timestamp })
                if !sameID { XCTAssertTrue(kept.contains { $0.id == archiveID }) }
                if archiveFraction == "12388" {
                    let edited = try XCTUnwrap(GPXDateFormatter.parse("2026-11-21T00:00:02.12388Z"))
                    XCTAssertTrue(kept.contains { $0.timestamp == edited })
                }
            }
            let digests = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
                tracks: tracks, directory: directory, grouping: .monthly,
                candidateFilenames: [old.lastPathComponent], cancellation: cancellation
            ))
            let digest = try XCTUnwrap(digests[old.lastPathComponent])
            let removed = try await DailyGPXExportService.coordinatedDeleteCoveredCandidate(
                at: old, expectedDigest: digest, directory: directory, grouping: .monthly, cancellation: cancellation
            )
            XCTAssertTrue(removed)
            XCTAssertEqual(try GPXImporter.points(from: Data(contentsOf: monthly)).count, expectedCount)
        }
    }

    func testMixedLegacyAndPreciseArchiveCoverageReservesEachDistinctPointOnce() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func sample(_ fraction: String, id: UUID) throws -> LocationPoint {
            let date = try XCTUnwrap(GPXDateFormatter.parse("2026-11-21T00:00:02.\(fraction)Z"))
            return LocationPoint(id: id, timestamp: date, latitude: 31, longitude: 121,
                                 horizontalAccuracy: 8, source: .importedGPX)
        }
        let precise = try sample("1239", id: UUID()), coarse = try sample("124", id: UUID())
        let old = try sample("124", id: precise.id)
        let daily = DailyGPXPlan.filename(for: old.timestamp, grouping: .daily)
        let monthly = DailyGPXPlan.filename(for: old.timestamp, grouping: .monthly)
        func write(_ points: [LocationPoint], name: String) throws {
            try Data(GPXExporter.string(points: points, name: name, preservingPointIdentifiers: true).utf8)
                .write(to: directory.appendingPathComponent(name))
        }
        let cancellation = GPXFileInspectionCancellation()
        for source in [[old, coarse], [coarse, old]] {
            try write(source, name: daily)
            try write([precise], name: monthly)
            XCTAssertNil(try DailyGPXExportService.cleanupCoverageDigests(tracks: [], directory: directory,
                grouping: .monthly, candidateFilenames: [daily], cancellation: cancellation))
            try write([precise, coarse], name: monthly)
            XCTAssertNotNil(try DailyGPXExportService.cleanupCoverageDigests(tracks: [], directory: directory,
                grouping: .monthly, candidateFilenames: [daily], cancellation: cancellation))
        }
    }

    func testOptionalGPXMeasurementsSurviveImportConversionExportAndJSON() throws {
        let measurements: [(Double?, Double?)] = [(nil, nil), (0, nil), (nil, 0), (-4, 8)]
        for (elevation, precision) in measurements {
            let altitudeXML = elevation.map { "<ele>\($0)</ele>" } ?? ""
            let accuracyXML = precision.map { "<extensions><accuracy>\($0)</accuracy></extensions>" } ?? ""
            let data = Data("""
                <gpx version="1.1" creator="camera">
                  <trk><trkseg><trkpt lat="45" lon="126">
                    \(altitudeXML)<time>2026-11-20T10:00:00Z</time>\(accuracyXML)
                  </trkpt></trkseg></trk>
                </gpx>
                """.utf8)
            for system in [CoordinateReferenceSystem.wgs84, .gcj02] {
                let point = try XCTUnwrap(GPXImporter.points(from: data, coordinateSystem: system).first)
                XCTAssertEqual(point.measuredAltitude, elevation)
                XCTAssertEqual(point.measuredHorizontalAccuracy, precision)
                XCTAssertEqual(try JSONDecoder().decode(LocationPoint.self, from: JSONEncoder().encode(point)), point)
                let xml = GPXExporter.string(points: [point], name: "Trip")
                XCTAssertEqual(xml.contains("<ele>"), elevation != nil)
                XCTAssertEqual(xml.contains("<shuttermap:accuracy>"), precision != nil)
                let roundTrip = try XCTUnwrap(GPXImporter.points(from: Data(xml.utf8)).first)
                XCTAssertEqual(roundTrip.measuredAltitude, elevation)
                XCTAssertEqual(roundTrip.measuredHorizontalAccuracy, precision)
            }
        }
    }

    func testLegacyJSONKeepsRecordedZeroMeasurements() throws {
        let legacy = Data("""
            {"id":"6AD47E98-5D94-4533-A000-000000000001","timestamp":0,
             "latitude":45,"longitude":126,"altitude":0,"horizontalAccuracy":0,
             "source":"importedGPX","needsUpload":false}
            """.utf8)
        let point = try JSONDecoder().decode(LocationPoint.self, from: legacy)
        XCTAssertEqual(point.measuredAltitude, 0)
        XCTAssertEqual(point.measuredHorizontalAccuracy, 0)
        XCTAssertTrue(point.missingMeasurements.isEmpty)
        var damaged = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        for invalidMask in [-1, 4, Int.max] {
            damaged["omittedMeasurements"] = invalidMask
            let data = try JSONSerialization.data(withJSONObject: damaged)
            XCTAssertThrowsError(try JSONDecoder().decode(LocationPoint.self, from: data))
        }
    }

    func testMeasurementPresenceSurvivesLegacySQLiteMigrationReopenAndConditionalUpdate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("locations.sqlite")
        let id = UUID()
        _ = try sqliteValue(at: url, query: """
            CREATE TABLE location_points(
                id TEXT PRIMARY KEY NOT NULL, timestamp REAL NOT NULL, latitude REAL NOT NULL,
                longitude REAL NOT NULL, altitude REAL NOT NULL, accuracy REAL NOT NULL,
                source TEXT NOT NULL, needs_upload INTEGER NOT NULL, has_remote_record INTEGER NOT NULL)
            """)
        _ = try sqliteValue(at: url, query: """
            INSERT INTO location_points VALUES ('\(id.uuidString)', 1700000000, 40, 10, 0, 0, 'importedGPX', 1, 0)
            """)
        _ = try sqliteValue(at: url, query: "PRAGMA user_version=2")
        let missing = LocationPoint(id: id, timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                                    latitude: 40, longitude: 10, altitude: nil,
                                    horizontalAccuracy: nil, source: .importedGPX)
        let legacy: LocationPoint
        do {
            let database = try LocationPointDatabase(url: url)
            legacy = try XCTUnwrap(database.loadAll().first)
            XCTAssertEqual(legacy.measuredAltitude, 0)
            XCTAssertEqual(legacy.measuredHorizontalAccuracy, 0)
            try database.upsert([missing])
        }
        let reopened = try LocationPointDatabase(url: url)
        XCTAssertEqual(try reopened.loadPending(limit: 1), [missing])
        func apply(expected: LocationPoint, deleting: Bool) throws -> Bool {
            try reopened.applyRemoteInBatches(
                upserting: deleting ? [] : [legacy], deleting: deleting ? [id] : [],
                expectations: [id: .present(expected)], stateUpdate: nil,
                expectedStateValue: nil, generationStateKey: "test", expectedGenerationValue: nil
            )
        }
        XCTAssertFalse(try apply(expected: legacy, deleting: true))
        XCTAssertFalse(try apply(expected: legacy, deleting: false))
        XCTAssertEqual(try reopened.load(recordIDs: [id]), [missing])
        XCTAssertTrue(try apply(expected: missing, deleting: false))
        XCTAssertEqual(try reopened.loadAll(), [legacy])
    }

    func testCloudKitRecordRoundTripPreservesMissingMeasurementsAndRecordedZero() throws {
        let values: [(Double?, Double?)] = [(nil, nil), (nil, 8), (0, nil), (0, 0), (-12.5, 8)]
        let id = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        var previousRecord: CKRecord?
        for (altitude, accuracy) in values.reversed() {
            let point = LocationPoint(id: id, timestamp: timestamp, latitude: 40, longitude: 10,
                                      altitude: altitude, horizontalAccuracy: accuracy,
                                      source: .importedGPX, needsUpload: false)
            let record = CloudSyncService.makeRecord(point, zoneID: CKRecordZone.default().zoneID,
                                                     existingRecord: previousRecord)
            previousRecord = record
            XCTAssertEqual(record["altitude"] as? Double, altitude)
            // The legacy reader requires a numeric accuracy to retain the record.
            XCTAssertEqual(record["accuracy"] as? Double, accuracy ?? 0)
            let decoded = CloudSyncService.decodingSummary(for: [(record.recordID, .success(record))])
            XCTAssertEqual(decoded.invalidRecordCount, 0)
            XCTAssertEqual(decoded.points, [point])
        }
    }

    func testNextGPXUpdateUsesTheEarlierIntervalOrLocalDayBoundary() throws {
        let formatter = ISO8601DateFormatter()
        let cases: [(String, String, Int, String)] = [
            ("UTC", "2026-10-30T23:50:00Z", 3600, "2026-10-31T00:00:00Z"),
            ("Asia/Kathmandu", "2026-10-30T18:05:00Z", 3600, "2026-10-30T18:15:00Z"),
            ("America/New_York", "2026-03-08T05:00:00Z", 86400, "2026-03-09T04:00:00Z"),
            ("America/New_York", "2026-11-01T04:00:00Z", 86400, "2026-11-02T04:00:00Z"),
            ("America/New_York", "2026-11-02T04:50:00Z", 3600, "2026-11-02T05:00:00Z"),
            ("Australia/Lord_Howe", "2026-10-03T13:30:00Z", 86400, "2026-10-04T13:00:00Z"),
            ("Pacific/Apia", "2011-12-30T09:50:00Z", 3600, "2011-12-30T10:00:00Z"),
            ("UTC", "2026-10-30T12:00:00Z", 14400, "2026-10-30T16:00:00Z")
        ]
        for (zone, lastText, interval, expectedText) in cases {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let last = try XCTUnwrap(formatter.date(from: lastText))
            let expected = try XCTUnwrap(formatter.date(from: expectedText))
            let next = DailyGPXPlan.nextUpdateDate(
                lastSuccessfulUpdate: last, now: last, intervalSeconds: interval, calendar: calendar)
            XCTAssertEqual(next, expected, zone)
            XCTAssertFalse(DailyGPXPlan.updateIsDue(
                lastSuccessfulUpdate: last, now: expected.addingTimeInterval(-1),
                intervalSeconds: interval, calendar: calendar), zone)
            XCTAssertTrue(DailyGPXPlan.updateIsDue(
                lastSuccessfulUpdate: last, now: expected,
                intervalSeconds: interval, calendar: calendar), zone)
            XCTAssertEqual(DailyGPXPlan.nextScheduledRefreshDate(
                automaticExportEnabled: true, lastSuccessfulExport: last,
                lastCompletedRefresh: last, retryAfter: nil, hasPointsToExport: true,
                now: last, intervalSeconds: interval, calendar: calendar), expected, zone)
        }
    }

    func testNextGPXRefreshKeepsExplicitRetryDeadlineAcrossLocalMidnight() throws {
        let formatter = ISO8601DateFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let last = try XCTUnwrap(formatter.date(from: "2026-10-30T18:05:00Z"))
        let midnight = try XCTUnwrap(formatter.date(from: "2026-10-30T18:15:00Z"))
        for retry in [midnight.addingTimeInterval(-60), midnight.addingTimeInterval(1800)] {
            XCTAssertEqual(DailyGPXPlan.nextScheduledRefreshDate(
                automaticExportEnabled: true, lastSuccessfulExport: last,
                lastCompletedRefresh: last, retryAfter: retry,
                now: last, intervalSeconds: 3600, calendar: calendar), retry)
            XCTAssertFalse(DailyGPXPlan.scheduledRefreshIsDue(
                automaticExportEnabled: true, lastSuccessfulExport: last,
                lastCompletedRefresh: last, retryAfter: retry,
                now: retry.addingTimeInterval(-1), intervalSeconds: 3600, calendar: calendar))
            XCTAssertTrue(DailyGPXPlan.scheduledRefreshIsDue(
                automaticExportEnabled: true, lastSuccessfulExport: last,
                lastCompletedRefresh: last, retryAfter: retry,
                now: retry, intervalSeconds: 3600, calendar: calendar))
        }
    }

    func testScheduledCaptureContinuesAfterRealGPXWriteFailureAndRelaunch() async throws {
        try await withScheduledCaptureFixture { directory, defaults, settings, store, service in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            let captured = self.point(at: now.timeIntervalSince1970, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            service.recordScheduledLocationCaptureSucceeded(at: now)
            let destination = directory.appendingPathComponent("GPX")
            try Data("unavailable directory".utf8).write(to: destination)

            let exported = await service.exportPendingDatesAndCurrentDayInBackground(now: now)
            XCTAssertFalse(exported, "A regular file at the destination must cause a real write failure.")
            XCTAssertEqual(defaults.object(forKey: "nextGPXExportRetryDate") as? Date,
                           now.addingTimeInterval(900))
            XCTAssertEqual(store.points.map(\.id), [captured.id], "The captured point remains durable.")
            XCTAssertFalse(service.timedLocationUpdateIsDue(now: now.addingTimeInterval(1)))
            XCTAssertFalse(service.timedLocationUpdateIsDue(now: now.addingTimeInterval(900)))
            XCTAssertEqual(service.nextScheduledLocationCaptureDate(now: now),
                           now.addingTimeInterval(3600))
            XCTAssertEqual(ScheduledLocationWakePolicy.delay(
                until: try XCTUnwrap(service.nextScheduledLocationCaptureDate(now: now)), now: now), 3600)

            let reloadedStore = TrackStore(storageDirectory: directory, defaults: defaults)
            let reloaded = DailyGPXExportService(
                defaults: defaults, settings: settings, store: reloadedStore,
                localDirectoryOverride: destination, hasFullAccess: { true })
            XCTAssertEqual(reloadedStore.points.map(\.id), [captured.id])
            XCTAssertFalse(reloaded.timedLocationUpdateIsDue(now: now.addingTimeInterval(3599)))
            XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: now.addingTimeInterval(3600)))
            XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: now.addingTimeInterval(86400)),
                          "A persisted file failure cannot block later normal GPS intervals.")

            try FileManager.default.removeItem(at: destination)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let recovered = await reloaded.exportPendingDatesAndCurrentDayInBackground(
                now: now.addingTimeInterval(900))
            XCTAssertTrue(recovered)
            XCTAssertNil(defaults.object(forKey: "nextGPXExportRetryDate"))
            let parsed = try GPXImporter.points(from: Data(contentsOf:
                self.archiveURL(in: directory, for: captured)), preservingPointIdentifiers: true)
            XCTAssertEqual(parsed.map(\.id), [captured.id])
            XCTAssertEqual(defaults.object(forKey: "lastSuccessfulGPXUpdateDate") as? Date,
                           now.addingTimeInterval(900))
            XCTAssertEqual(reloaded.nextScheduledLocationCaptureDate(now: now.addingTimeInterval(900)),
                           now.addingTimeInterval(3600), "A later file recovery must not move the GPS deadline.")
        }
    }

    func testOneMinuteScheduledCapturesDoNotBypassFileBackoffOrRepeatEverySecond() async throws {
        try await withScheduledCaptureFixture(intervalSeconds: 60) { _, defaults, _, _, service in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            service.recordScheduledLocationCaptureSucceeded(at: now)
            service.recordScheduledRefreshFailed(at: now)
            for minute in 1...3 {
                let due = now.addingTimeInterval(Double(minute * 60))
                #if os(iOS)
                XCTAssertEqual(service.nextScheduledExportDate(now: due.addingTimeInterval(-1)), due)
                #else
                XCTAssertEqual(service.nextScheduledExportDate(now: due.addingTimeInterval(-1)),
                               now.addingTimeInterval(900), "macOS must keep file-only retry scheduling.")
                #endif
                let plan = service.scheduledRefreshPlan(now: due, canCaptureLocation: true)
                XCTAssertTrue(plan.isDue)
                XCTAssertTrue(plan.capturesLocation, "The entry point must allow due GPS during file backoff.")
                XCTAssertFalse(plan.refreshesFiles, "The same opportunity must not retry the deferred file or Cloud work.")
                XCTAssertFalse(service.updateIsDue(now: due), "The ordinary file gate keeps its existing backoff.")
                XCTAssertFalse(service.scheduledRefreshPlan(now: due, canCaptureLocation: false).isDue,
                               "A file-only callback cannot acquire GPS permission.")
                service.recordScheduledLocationCaptureSucceeded(at: due)
                XCTAssertFalse(service.scheduledRefreshPlan(
                    now: due.addingTimeInterval(1), canCaptureLocation: true).isDue)
                XCTAssertFalse(service.timedLocationUpdateIsDue(
                    now: due.addingTimeInterval(1), ignoringRetryAfter: true))
                XCTAssertEqual(service.nextScheduledLocationCaptureDate(now: due),
                               due.addingTimeInterval(60))
            }
            XCTAssertEqual(defaults.object(forKey: "nextGPXExportRetryDate") as? Date,
                           now.addingTimeInterval(900), "Successful GPS must neither clear nor extend the file retry.")
        }
    }

    func testScheduledGPSRetrySurvivesSuccessfulFileCheckAndRelaunch() async throws {
        try await withScheduledCaptureFixture { directory, defaults, settings, store, service in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            service.recordScheduledLocationCaptureSucceeded(at: now)
            let failedAt = now.addingTimeInterval(3600)
            let retry = failedAt.addingTimeInterval(900)
            service.recordScheduledLocationCaptureFailed(at: failedAt)
            service.recordScheduledRefreshCompleted(at: failedAt.addingTimeInterval(1))
            XCTAssertNil(defaults.object(forKey: "nextGPXExportRetryDate"))
            let reloaded = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
            XCTAssertEqual(reloaded.nextScheduledLocationCaptureDate(now: failedAt), retry)
            XCTAssertFalse(reloaded.timedLocationUpdateIsDue(now: retry.addingTimeInterval(-1)))
            XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: retry))
            XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: failedAt, ignoringRetryAfter: true))
            reloaded.recordScheduledLocationCaptureSucceeded(at: retry)
            XCTAssertNil(defaults.object(forKey: "nextScheduledLocationCaptureRetryDate"))
            XCTAssertFalse(defaults.bool(forKey: "scheduledLocationCaptureRetryPending"))
            XCTAssertEqual(reloaded.nextScheduledLocationCaptureDate(now: retry),
                           retry.addingTimeInterval(3600))
        }
    }

    func testLegacyFileOnlyRetryCannotBlockScheduledGPS() async throws {
        try await withScheduledCaptureFixture { directory, defaults, settings, store, _ in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            defaults.set(now.addingTimeInterval(-7200), forKey: "lastSuccessfulGPXUpdateDate")
            defaults.set(now.addingTimeInterval(-7200), forKey: "lastCompletedGPXRefreshDate")
            defaults.set(now.addingTimeInterval(900), forKey: "nextGPXExportRetryDate")
            for pending in [nil, false] as [Bool?] {
                if let pending { defaults.set(pending, forKey: "scheduledLocationCaptureRetryPending") }
                else { defaults.removeObject(forKey: "scheduledLocationCaptureRetryPending") }
                let reloaded = DailyGPXExportService(
                    defaults: defaults, settings: settings, store: store,
                    localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
                XCTAssertNil(defaults.object(forKey: "nextScheduledLocationCaptureRetryDate"))
                XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: now))
                XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: now.addingTimeInterval(86400)))
                XCTAssertEqual(reloaded.nextScheduledLocationCaptureDate(now: now), now)
                let plan = reloaded.scheduledRefreshPlan(now: now, canCaptureLocation: true)
                XCTAssertTrue(plan.capturesLocation)
                XCTAssertFalse(plan.refreshesFiles)
            }
        }
    }

    func testLegacyGPSRetryMigratesBeforeFileStateIsCleared() async throws {
        try await withScheduledCaptureFixture { directory, defaults, settings, store, _ in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            let retry = now.addingTimeInterval(900)
            defaults.set(true, forKey: "scheduledLocationCaptureRetryPending")
            defaults.set(retry, forKey: "nextGPXExportRetryDate")
            let migrated = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
            XCTAssertEqual(defaults.object(forKey: "nextScheduledLocationCaptureRetryDate") as? Date, retry)
            migrated.recordScheduledRefreshCompleted(at: now)
            XCTAssertNil(defaults.object(forKey: "nextGPXExportRetryDate"))
            let reloaded = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
            XCTAssertEqual(reloaded.nextScheduledLocationCaptureDate(now: now), retry)
            XCTAssertFalse(reloaded.timedLocationUpdateIsDue(now: retry.addingTimeInterval(-1)))
            XCTAssertTrue(reloaded.timedLocationUpdateIsDue(now: retry))
            // A later file deadline cannot replace an already migrated GPS retry.
            defaults.set(retry.addingTimeInterval(900), forKey: "nextGPXExportRetryDate")
            let reopened = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
            XCTAssertEqual(reopened.nextScheduledLocationCaptureDate(now: now), retry)
        }
    }

    func testScheduledCaptureKeepsAutomaticAndPurchaseGatesAfterFileFailure() async throws {
        try await withScheduledCaptureFixture { directory, defaults, settings, store, service in
            let now = Date(timeIntervalSince1970: 1_788_177_600)
            service.recordScheduledRefreshFailed(at: now)
            settings.automaticGPXExportEnabled = false
            XCTAssertNil(service.nextScheduledLocationCaptureDate(now: now))
            XCTAssertFalse(service.timedLocationUpdateIsDue(now: now.addingTimeInterval(86400)))
            XCTAssertFalse(service.scheduledRefreshPlan(now: now, canCaptureLocation: true).capturesLocation)
            settings.automaticGPXExportEnabled = true
            let locked = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { false })
            XCTAssertNil(locked.nextScheduledLocationCaptureDate(now: now))
            XCTAssertNil(locked.nextScheduledExportDate(now: now))
            XCTAssertFalse(locked.scheduledRefreshPlan(now: now.addingTimeInterval(86400),
                                                      canCaptureLocation: true).isDue)
        }
    }

    func testScheduledWorkerCancellationDuringCaptureDoesNotWriteOrAdvanceClocks() async throws {
        try await withScheduledWorkerFixture { directory, defaults, _, store, dailyGPX, cloud, now in
            let originalIDs = store.points.map(\.id)
            let originalJournal = try XCTUnwrap(store.pendingGPXMutationJournal()).entries.map(\.sequence)
            var captureContinuation: CheckedContinuation<Bool, Never>?
            let task = Task { @MainActor in
                await cloud.performScheduledGPXRefreshIfDue(
                    dailyGPX: dailyGPX, captureContext: .foreground, now: { now },
                    captureLocation: { _ in
                        await withCheckedContinuation { captureContinuation = $0 }
                    }
                )
            }
            for _ in 0..<100 where captureContinuation == nil { await Task.yield() }
            guard let continuation = captureContinuation else {
                task.cancel()
                _ = await task.value
                return XCTFail("The due scheduled pass must reach its injected real-capture dependency.")
            }
            task.cancel()
            continuation.resume(returning: false)
            _ = await task.value
            XCTAssertFalse(cloud.scheduledGPXRefreshIsInProgress)
            XCTAssertEqual(store.points.map(\.id), originalIDs)
            XCTAssertEqual(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.map(\.sequence), originalJournal)
            for key in ["lastSuccessfulScheduledLocationCaptureDate", "lastSuccessfulGPXUpdateDate",
                        "lastCompletedGPXRefreshDate", "nextGPXExportRetryDate", "nextScheduledLocationCaptureRetryDate"] {
                XCTAssertNil(defaults.object(forKey: key), key)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("GPX").path))
        }
    }

    func testScheduledWorkerDoesNotAdvanceClocksWhenHistoryChangesDuringCapture() async throws {
        for restoresTheSamePoints in [false, true] {
            try await withScheduledWorkerFixture { directory, defaults, _, store, dailyGPX, cloud, now in
                let oldPoints = store.points
                let previousGeneration = store.locationCaptureHistoryGeneration
                let attempted = await cloud.performScheduledGPXRefreshIfDue(
                    dailyGPX: dailyGPX, captureContext: .foreground, now: { now },
                    captureLocation: { _ in
                        XCTAssertTrue(store.removeAll())
                        if restoresTheSamePoints {
                            for point in oldPoints { XCTAssertTrue(store.append(point)) }
                        }
                        return true
                    }
                )
                XCTAssertTrue(attempted)
                XCTAssertNotEqual(store.locationCaptureHistoryGeneration, previousGeneration)
                XCTAssertEqual(store.points.map(\.id), restoresTheSamePoints ? oldPoints.map(\.id) : [])
                for key in ["lastSuccessfulScheduledLocationCaptureDate", "lastSuccessfulGPXUpdateDate",
                            "lastCompletedGPXRefreshDate", "nextGPXExportRetryDate", "nextScheduledLocationCaptureRetryDate"] {
                    XCTAssertNil(defaults.object(forKey: key), key)
                }
                XCTAssertFalse(cloud.scheduledGPXRefreshIsInProgress)
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("GPX").path))
            }
        }
    }

    func testScheduledWorkerToggleOffAndBackOnRetiresTheOriginalCaptureWithoutRetry() async throws {
        for reenables in [false, true] {
            for reportsCaptureSuccess in [false, true] {
                try await withScheduledWorkerFixture { directory, defaults, settings, store, dailyGPX, cloud, now in
                    let original = store.points.map(\.cloudPayloadVersion)
                    let generation = settings.automaticGPXActivationGeneration
                    let attempted = await cloud.performScheduledGPXRefreshIfDue(
                        dailyGPX: dailyGPX, captureContext: .foreground, now: { now },
                        captureLocation: { _ in
                            settings.automaticGPXExportEnabled = false
                            if reenables { settings.automaticGPXExportEnabled = true }
                            return reportsCaptureSuccess
                        }
                    )
                    XCTAssertTrue(attempted)
                    XCTAssertNotEqual(settings.automaticGPXActivationGeneration, generation)
                    XCTAssertEqual(store.points.map(\.cloudPayloadVersion), original)
                    for key in ["lastSuccessfulScheduledLocationCaptureDate", "lastSuccessfulGPXUpdateDate",
                                "lastCompletedGPXRefreshDate", "nextGPXExportRetryDate", "nextScheduledLocationCaptureRetryDate"] {
                        XCTAssertNil(defaults.object(forKey: key), key)
                    }
                    XCTAssertFalse(cloud.scheduledGPXRefreshIsInProgress)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("GPX").path))
                }
            }
        }
    }

    func testScheduledWorkerFailedCaptureStillExportsDistinctStationaryHistoryAndKeepsGPSRetry() async throws {
        try await withScheduledWorkerFixture { directory, defaults, _, store, dailyGPX, cloud, now in
            let anchor = try XCTUnwrap(store.points.first)
            var captureCalls = 0
            let attempted = await cloud.performScheduledGPXRefreshIfDue(
                dailyGPX: dailyGPX, captureContext: .foreground, now: { now },
                captureLocation: { _ in captureCalls += 1; return false }
            )
            XCTAssertTrue(attempted)
            XCTAssertEqual(captureCalls, 1)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.map(\.timestamp),
                           [now.addingTimeInterval(-3_600), now])
            XCTAssertNil(defaults.object(forKey: "lastSuccessfulScheduledLocationCaptureDate"))
            XCTAssertNil(defaults.object(forKey: "lastSuccessfulGPXUpdateDate"),
                         "Exporting inferred history cannot certify a failed real capture.")
            XCTAssertEqual(defaults.object(forKey: "nextScheduledLocationCaptureRetryDate") as? Date,
                           now.addingTimeInterval(900))
            XCTAssertEqual(defaults.object(forKey: "nextGPXExportRetryDate") as? Date,
                           now.addingTimeInterval(900))
            let exported = try GPXImporter.points(from: Data(contentsOf: archiveURL(in: directory, for: anchor)))
            XCTAssertEqual(exported.count, 3)
            XCTAssertFalse(cloud.scheduledGPXRefreshIsInProgress)
        }
    }

    func testScheduledWorkerStationaryWriteFailureKeepsBackoffInsteadOfExportingOldHistoryAsSuccess() async throws {
        try await withScheduledWorkerFixture(automaticLocation: false) {
            directory, defaults, _, store, dailyGPX, cloud, now in
            let anchor = try XCTUnwrap(store.points.first)
            let journalBefore = try XCTUnwrap(store.pendingGPXMutationJournal()).entries.map(\.sequence)
            let databaseURL = directory.appendingPathComponent("locations-local.sqlite")
            _ = try sqliteValue(at: databaseURL, query: """
                CREATE TRIGGER fail_scheduled_stationary BEFORE INSERT ON location_points
                WHEN NEW.source = 'stationaryInterval'
                BEGIN SELECT RAISE(ABORT, 'isolated stationary write failure'); END;
                """)
            let attempted = await cloud.performScheduledGPXRefreshIfDue(dailyGPX: dailyGPX, now: { now })
            XCTAssertTrue(attempted)
            XCTAssertEqual(store.points.map(\.id), [anchor.id])
            XCTAssertEqual(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.map(\.sequence), journalBefore)
            XCTAssertNotNil(store.persistenceError)
            XCTAssertEqual(defaults.object(forKey: "nextGPXExportRetryDate") as? Date,
                           now.addingTimeInterval(900))
            XCTAssertEqual(dailyGPX.nextScheduledExportDate(now: now), now.addingTimeInterval(900))
            XCTAssertNil(defaults.object(forKey: "lastSuccessfulGPXUpdateDate"))
            XCTAssertNil(defaults.object(forKey: "lastCompletedGPXRefreshDate"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("GPX").path),
                           "An unchanged old file must not hide failed stationary persistence.")
            guard case .unavailable = dailyGPX.status else {
                return XCTFail("The stationary write failure must remain visible.")
            }
            let repeated = await cloud.performScheduledGPXRefreshIfDue(
                dailyGPX: dailyGPX, now: { now.addingTimeInterval(1) }
            )
            XCTAssertFalse(repeated, "A failed stationary write must respect its retry deadline.")
            _ = try sqliteValue(at: databaseURL, query: "DROP TRIGGER fail_scheduled_stationary")
            let retryTime = now.addingTimeInterval(900)
            let recovered = await cloud.performScheduledGPXRefreshIfDue(dailyGPX: dailyGPX, now: { retryTime })
            XCTAssertTrue(recovered)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 2)
            XCTAssertNil(defaults.object(forKey: "nextGPXExportRetryDate"))
            XCTAssertEqual(defaults.object(forKey: "lastSuccessfulGPXUpdateDate") as? Date, retryTime)
            let exported = try GPXImporter.points(from: Data(contentsOf: archiveURL(in: directory, for: anchor)))
            XCTAssertEqual(exported.count, 3)
        }
    }

    func testClearingHistoryDuringActualGPXWriteCannotConfirmTheRetiredSnapshot() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let now = Date()
            let original = point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                 accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(original))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now.addingTimeInterval(-60)))
            let previousSuccess = defaults.object(forKey: "lastSuccessfulGPXUpdateDate") as? Date
            let url = archiveURL(in: directory, for: original)
            let originalData = try Data(contentsOf: url)
            let fresh = point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                              latitude: 32, accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(fresh))
            _ = service.noteLocationMutations([fresh], exportImmediately: false)
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer { presenter.releaseWriter(); NSFileCoordinator.removeFilePresenter(presenter) }
            let update = Task { @MainActor in
                await service.exportPendingDatesAndCurrentDayInBackground(now: now)
            }
            defer { update.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                _ = await update.value
                return XCTFail("History clearing must reach an actual frozen GPX writer.")
            }
            XCTAssertTrue(store.removeAll())
            presenter.releaseWriter()
            let succeeded = await update.value
            XCTAssertFalse(succeeded)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), originalData)
            XCTAssertEqual(defaults.object(forKey: "lastSuccessfulGPXUpdateDate") as? Date, previousSuccess,
                           "An old history generation must not advance the new history's completion clock.")
            XCTAssertNil(defaults.object(forKey: "nextGPXExportRetryDate"),
                         "Retiring an old history is a context change, not a new file failure.")
        }
    }

    func testStationaryOnlyScheduleDoesNotReviveAnOlderPointBehindAnUnusableLatestAnchor() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let start = now.addingTimeInterval(-10_800)
            settings.automaticGPXExportEnabled = false
            let good = point(at: start.timeIntervalSince1970, accuracy: 8, source: .importedGPX)
            let coarse = point(at: now.addingTimeInterval(-7_200).timeIntervalSince1970,
                               latitude: 32,
                               accuracy: LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters + 1,
                               source: .importedGPX)
            XCTAssertTrue(coarse.canBeWrittenToGPX)
            XCTAssertTrue(store.append(good))
            XCTAssertTrue(store.append(coarse))
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                lowPowerRecordingState: { (true, start) }, hasFullAccess: { true }
            )
            XCTAssertNil(service.stationaryCarryForwardAnchor(through: now))
            XCTAssertNil(service.nextScheduledExportDate(now: now))
            XCTAssertFalse(service.updateIsDue(now: now))
            guard case .notDue = service.attemptStationaryCarryForwardIfDue(now: now) else {
                return XCTFail("An uncarryable latest observation must not create an overdue stationary retry loop.")
            }
            XCTAssertEqual(store.points.map(\.id), [good.id, coarse.id])
        }
    }

    private func withScheduledWorkerFixture(
        automaticLocation: Bool = true,
        _ body: (URL, UserDefaults, AppSettings, TrackStore, DailyGPXExportService, CloudSyncService, Date) async throws -> Void
    ) async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let start = now.addingTimeInterval(-7_200)
            settings.automaticGPXExportEnabled = automaticLocation
            settings.gpxUpdateIntervalSeconds = 3_600
            settings.lowPowerStationaryUpdateIntervalSeconds = 3_600
            XCTAssertTrue(store.append(self.point(at: start.timeIntervalSince1970)))
            let dailyGPX = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                lowPowerRecordingState: { (true, start) }, hasFullAccess: { true }
            )
            let cloud = CloudSyncService(
                backend: nil, store: store, settings: settings, defaults: defaults,
                operationArbiter: ICloudOperationArbiter()
            )
            try await body(directory, defaults, settings, store, dailyGPX, cloud, now)
        }
    }

    private func withScheduledCaptureFixture(
        intervalSeconds: Int = 3600,
        _ body: (URL, UserDefaults, AppSettings, TrackStore, DailyGPXExportService) async throws -> Void
    ) async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = true
            settings.gpxUpdateIntervalSeconds = intervalSeconds
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true })
            try await body(directory, defaults, settings, store, service)
        }
    }

    func testManualCaptureFailurePreservesItsReasonWithoutWritingOrStartingSync() async throws {
        try await withModeJournalDefaultsFixture { _, _, _, store, service in
            let originalPoints = store.points
            for reason in ["请在系统设置中允许 ShutterMap 访问位置。", "位置未能保存", "本次定位超时"] {
                var exportCalls = 0
                var syncCalls = 0
                let succeeded = await service.performManualUpdate(
                    didCaptureCurrentLocation: false,
                    captureFailureMessage: "  \(reason)\n"
                ) {
                    exportCalls += 1
                    return true
                } requestSync: {
                    syncCalls += 1
                }
                XCTAssertFalse(succeeded)
                guard case .unavailable(let message) = service.status else {
                    return XCTFail("A failed capture must remain a visible failure.")
                }
                XCTAssertEqual(message, reason)
                XCTAssertEqual(exportCalls, 0)
                XCTAssertEqual(syncCalls, 0)
                XCTAssertEqual(store.points, originalPoints)
            }
        }
    }

    func testManualCaptureFailureWithBlankReasonKeepsTheFallbackMessage() async throws {
        try await withModeJournalDefaultsFixture { _, _, _, _, service in
            let succeeded = await service.performManualUpdate(
                didCaptureCurrentLocation: false,
                captureFailureMessage: " \n "
            ) {
                XCTFail("A failed capture must not export a file.")
                return true
            } requestSync: {
                XCTFail("A failed capture must not start synchronization.")
            }
            XCTAssertFalse(succeeded)
            guard case .unavailable(let message) = service.status else {
                return XCTFail("A failed capture must remain a visible failure.")
            }
            XCTAssertEqual(message, L10n.text("未取得新位置，请稍后重试"))
        }
    }

    func testStableGPXRevisionReturningToPriorPayloadExportsFreshManualPoint() async throws {
        try await withCloudStore { store, defaults, directory, account in
            let settings = AppSettings(defaults: defaults, cloud: nil,
                                       notificationCenter: NotificationCenter())
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"))
            let old = self.point(at: 1_800_000_000, needsUpload: false)
            let intermediate = self.point(at: old.timestamp.timeIntervalSince1970,
                latitude: 31.01, id: old.id, needsUpload: false)
            let fresh = self.point(at: old.timestamp.timeIntervalSince1970 + 120,
                latitude: 32, accuracy: 5, source: .refinedGPS)
            try store.mergeRemote([old], accountScope: account)
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: old.timestamp))
            try store.mergeRemote([intermediate], accountScope: account)
            try store.mergeRemote([old], accountScope: account)
            XCTAssertEqual(store.points, [old])
            XCTAssertTrue(store.append(fresh))
            let before = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertEqual(Set(before.entries.compactMap(\.supersededPayload)),
                           Set(GPXExporter.semanticPointPayloads([old, intermediate])))

            let succeeded = await service.performManualUpdate(
                didCaptureCurrentLocation: true,
                export: { await service.exportManualUpdateInBackground(
                    now: fresh.timestamp.addingTimeInterval(1)) }, requestSync: {})
            XCTAssertTrue(succeeded, "The current point deliberately returned to a prior payload; its journal must not block a fresh GPX point.")
            let parsed = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: old)),
                preservingPointIdentifiers: true)
            XCTAssertEqual(Set(parsed.map(\.id)), [old.id, fresh.id])
            XCTAssertEqual(GPXExporter.semanticPointPayloads(parsed),
                           GPXExporter.semanticPointPayloads([old, fresh]))
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testStableGPXSupersessionPreservesAnotherIdentityWithEqualPayload() async throws {
        try await withCloudStore { store, defaults, directory, account in
            let settings = AppSettings(defaults: defaults, cloud: nil,
                                       notificationCenter: NotificationCenter())
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"))
            let old = self.point(at: 1_800_000_000, needsUpload: false)
            let other = self.point(at: old.timestamp.timeIntervalSince1970,
                                  needsUpload: false)
            let revised = self.point(at: old.timestamp.timeIntervalSince1970,
                latitude: 31.01, id: old.id, needsUpload: false)
            let fresh = self.point(at: old.timestamp.timeIntervalSince1970 + 120,
                latitude: 32, accuracy: 5, source: .refinedGPS)
            try store.mergeRemote([old, other], accountScope: account)
            XCTAssertEqual(Set(store.points.map(\.id)), [old.id, other.id])
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: old.timestamp))
            try store.mergeRemote([revised], accountScope: account)
            XCTAssertTrue(store.append(fresh))
            let before = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertEqual(before.entries.compactMap(\.supersededID), [old.id])

            let succeeded = await service.performManualUpdate(
                didCaptureCurrentLocation: true,
                export: { await service.exportManualUpdateInBackground(
                    now: fresh.timestamp.addingTimeInterval(1)) }, requestSync: {})
            XCTAssertTrue(succeeded, "An equal payload belonging to another known current UUID must remain in the GPX without blocking the update.")
            let parsed = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: old)),
                preservingPointIdentifiers: true)
            XCTAssertEqual(Set(parsed.map(\.id)), [old.id, other.id, fresh.id])
            XCTAssertEqual(GPXExporter.semanticPointPayloads(parsed),
                           GPXExporter.semanticPointPayloads([revised, other, fresh]))
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testAmbiguousLegacyGPXSupersessionStillPreservesArchiveAndJournal() async throws {
        try await withCloudStore { store, defaults, directory, account in
            let settings = AppSettings(defaults: defaults, cloud: nil,
                                       notificationCenter: NotificationCenter())
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"))
            let old = self.point(at: 1_800_000_000, needsUpload: false)
            let revised = self.point(at: old.timestamp.timeIntervalSince1970,
                latitude: 31.01, id: old.id, needsUpload: false)
            let fresh = self.point(at: old.timestamp.timeIntervalSince1970 + 120,
                latitude: 32, accuracy: 5, source: .refinedGPS)
            try store.mergeRemote([old], accountScope: account)
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: old.timestamp))
            let url = self.archiveURL(in: directory, for: old)
            let original = Data(GPXExporter.string(
                points: [old, old], name: url.deletingPathExtension().lastPathComponent
            ).utf8)
            try original.write(to: url)
            try store.mergeRemote([revised], accountScope: account)
            XCTAssertTrue(store.append(fresh))

            let succeeded = await service.performManualUpdate(
                didCaptureCurrentLocation: true,
                export: { await service.exportManualUpdateInBackground(
                    now: fresh.timestamp.addingTimeInterval(1)) }, requestSync: {})
            XCTAssertFalse(succeeded, "Unknown duplicate legacy rows must not be mistaken for a known current identity.")
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try GPXImporter.points(from: original).count, 2)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.supersededID == old.id
            })
            XCTAssertTrue(store.points.contains { $0.id == fresh.id },
                          "The current observation remains durable after a protected archive conflict.")
        }
    }

    private func point(
        at time: TimeInterval,
        latitude: Double = 31,
        longitude: Double = 121,
        altitude: Double = 4,
        accuracy: Double = 30,
        source: LocationPoint.Source = .significantChange,
        id: UUID = UUID(),
        needsUpload: Bool = true
    ) -> LocationPoint {
        LocationPoint(
            id: id, timestamp: Date(timeIntervalSince1970: time),
            latitude: latitude, longitude: longitude, altitude: altitude,
            horizontalAccuracy: accuracy, source: source, needsUpload: needsUpload
        )
    }

    private var thirdPartyRoute: Data {
        Data("""
            <gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" creator="RoutePlanner">
              <rte><name>Ridge Route</name><desc>Keep this route description</desc>
                <rtept lat="31.1" lon="121.2"><time>2026-08-07T10:00:00Z</time><name>Turn here</name></rtept>
              </rte>
            </gpx>
            """.utf8)
    }

    private func withCleanupArchiveFixture(
        grouping: GPXFileGrouping = .daily,
        _ body: (URL, DailyGPXExportService, LocationPoint) async throws -> Void
    ) async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.gpxFileGrouping = grouping
            let archive = directory.appendingPathComponent("GPX")
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: archive, hasFullAccess: { true }
            )
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-07T10:00:00Z"))
            let saved = self.point(at: date.timeIntervalSince1970 + 30)
            XCTAssertTrue(store.append(saved))
            try await body(archive, service, saved)
        }
    }

    func testGPXCleanupSkipsForeignOldNameAndCanDeleteOwnedOldGroupingBesideIt() async throws {
        try await withCleanupArchiveFixture { archive, service, saved in
            let foreign = archive.appendingPathComponent("ShutterMap.gpx")
            let original = self.thirdPartyRoute
            try original.write(to: foreign)
            let annotated = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .weekly))
            let annotatedXML = GPXExporter.string(points: [saved], name: annotated.lastPathComponent)
                .replacingOccurrences(of: "<trkseg>", with: "<desc>Personal trail notes</desc><trkseg>")
            let annotatedBytes = Data(annotatedXML.utf8)
            try annotatedBytes.write(to: annotated)
            let empty = try await service.prepareUnusedGeneratedGPXFiles()
            XCTAssertNil(empty)
            XCTAssertEqual(try Data(contentsOf: foreign), original)

            let owned = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .monthly))
            try Data(GPXExporter.string(points: [saved], name: owned.lastPathComponent).utf8).write(to: owned)
            let prepared = try await service.prepareUnusedGeneratedGPXFiles()
            let plan = try XCTUnwrap(prepared)
            XCTAssertEqual(plan.filenames, [owned.lastPathComponent])
            let removed = try await service.deleteUnusedGeneratedGPXFiles(plan)
            XCTAssertEqual(removed, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
            XCTAssertEqual(try Data(contentsOf: foreign), original)
            XCTAssertEqual(try Data(contentsOf: annotated), annotatedBytes, "Retain user annotations even when the original creator and filename still match.")
            let current = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily))
            let remaining = try GPXImporter.points(from: Data(contentsOf: current))
            XCTAssertEqual(remaining.map(\.timestamp), [saved.timestamp], "Foreign route points must not be merged into the archive.")
        }
    }

    func testGPXCleanupPreviewAndRegularExportPreserveForeignCurrentGroupingBytes() async throws {
        try await withCleanupArchiveFixture { archive, service, saved in
            let current = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily))
            let foreign = self.thirdPartyRoute
            try foreign.write(to: current)
            let old = archive.appendingPathComponent("ShutterMap.gpx")
            let owned = Data(GPXExporter.string(points: [saved], name: old.lastPathComponent).utf8)
            try owned.write(to: old)

            do {
                let plan = try await service.prepareUnusedGeneratedGPXFiles()
                XCTAssertNil(plan, "A third-party file cannot certify a safe destination for cleanup.")
            } catch { }
            XCTAssertEqual(try Data(contentsOf: current), foreign, "Even opening the confirmation must keep third-party routes intact.")
            XCTAssertEqual(try Data(contentsOf: old), owned)
            XCTAssertFalse(service.exportPendingDatesAndCurrentDay(now: saved.timestamp.addingTimeInterval(1)))
            XCTAssertEqual(try Data(contentsOf: current), foreign)
            XCTAssertEqual(try Data(contentsOf: old), owned)
        }
    }

    func testGPXCleanupSkipsUntimedThirdPartyRouteButSurfacesDamagedArchive() async throws {
        try await withCleanupArchiveFixture { archive, service, saved in
            let foreign = archive.appendingPathComponent("ShutterMap.gpx")
            let untimed = String(decoding: self.thirdPartyRoute, as: UTF8.self)
                .replacingOccurrences(of: "<time>2026-08-07T10:00:00Z</time>", with: "")
            let route = Data(untimed.utf8)
            try route.write(to: foreign)
            XCTAssertThrowsError(try GPXImporter.points(from: route))
            let monthly = DailyGPXPlan.filename(for: saved.timestamp, grouping: .monthly)
            let old = archive.appendingPathComponent(monthly)
            let intact = Data(GPXExporter.string(points: [saved], name: monthly).utf8)
            let damaged = Data(String(decoding: intact, as: UTF8.self)
                .replacingOccurrences(of: "<time>[^<]*</time>", with: "", options: .regularExpression).utf8)
            try damaged.write(to: old)
            do {
                _ = try await service.prepareUnusedGeneratedGPXFiles()
                XCTFail("A damaged ShutterMap archive must surface an error.")
            } catch { }
            XCTAssertEqual(try Data(contentsOf: old), damaged)

            try intact.write(to: old)
            let ready = try await service.prepareUnusedGeneratedGPXFiles()
            let plan = try XCTUnwrap(ready)
            XCTAssertEqual(plan.filenames, [monthly])
            let count = try await service.deleteUnusedGeneratedGPXFiles(plan)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(try Data(contentsOf: foreign), route)
        }
    }

    func testGPXDailyUpdateKeepsArchiveOnlyCopiedPointsThroughRetryAndRegrouping() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let archive = directory.appendingPathComponent("GPX")
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            let service = DailyGPXExportService(defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: archive, hasFullAccess: { true })
            let saved = self.point(at: 1_786_096_800) // 2026-08-07 10:00 UTC
            let now = saved.timestamp.addingTimeInterval(1)
            let first = self.point(at: now.timeIntervalSince1970 - 600, latitude: 32)
            let second = self.point(at: now.timeIntervalSince1970 - 300, latitude: 33, id: first.id)
            let filename = DailyGPXPlan.filename(for: now, grouping: .daily)
            let daily = archive.appendingPathComponent(filename)
            try Data(GPXExporter.string(points: [first, second], name: filename,
                preservingPointIdentifiers: true).utf8).write(to: daily)
            XCTAssertTrue(store.append(saved))
            XCTAssertTrue(service.exportCurrentDay(now: now))
            let bytes = try Data(contentsOf: daily)
            let points = try GPXImporter.points(from: bytes, preservingPointIdentifiers: true)
            XCTAssertEqual(points.map(\.id), [first.id, first.id, saved.id])
            let expected = GPXExporter.semanticPointPayloads([first, second, saved])
            XCTAssertEqual(GPXExporter.semanticPointPayloads(points), expected)
            XCTAssertTrue(service.exportCurrentDay(now: now))
            XCTAssertEqual(try Data(contentsOf: daily), bytes)

            settings.gpxFileGrouping = .monthly
            let prepared = try await service.prepareUnusedGeneratedGPXFiles(now: now)
            let plan = try XCTUnwrap(prepared)
            XCTAssertEqual(plan.filenames, [filename])
            let count = try await service.deleteUnusedGeneratedGPXFiles(plan)
            XCTAssertEqual(count, 1)
            let monthly = archive.appendingPathComponent(DailyGPXPlan.filename(for: now, grouping: .monthly))
            XCTAssertTrue(service.exportCurrentDay(now: now))
            let retained = try GPXImporter.points(from: Data(contentsOf: monthly), preservingPointIdentifiers: true)
            XCTAssertEqual(GPXExporter.semanticPointPayloads(retained), expected)
            XCTAssertEqual(Set(retained.map(\.id)).count, 3)
        }
    }

    func testGPXDailyUpdateRejectsAmbiguousCopiedPointsAndAcceptsDistinctIDs() async throws {
        try await withCleanupArchiveFixture { archive, service, saved in
            let filename = DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily)
            let target = archive.appendingPathComponent(filename)
            let now = saved.timestamp.addingTimeInterval(1)
            let first = self.point(at: now.timeIntervalSince1970 - 600, latitude: 32)
            let crossPeriod = self.point(at: now.timeIntervalSince1970 - 86_400, latitude: 33, id: first.id)
            let overlapsSaved = self.point(at: saved.timestamp.timeIntervalSince1970, latitude: saved.latitude, id: first.id)
            let usesSavedID = self.point(at: now.timeIntervalSince1970 - 300, latitude: 33, id: saved.id)
            for pair in [[first, crossPeriod], [first, overlapsSaved], [usesSavedID, saved]] {
                let bytes = Data(GPXExporter.string(points: pair, name: filename,
                    preservingPointIdentifiers: true).utf8)
                try bytes.write(to: target)
                XCTAssertFalse(service.exportCurrentDay(now: now))
                XCTAssertEqual(try Data(contentsOf: target), bytes)
            }
            let distinct = self.point(at: now.timeIntervalSince1970 - 300, latitude: 33)
            try Data(GPXExporter.string(points: [first, distinct], name: filename,
                preservingPointIdentifiers: true).utf8).write(to: target)
            XCTAssertTrue(service.exportCurrentDay(now: now))
            let updated = try GPXImporter.points(from: Data(contentsOf: target), preservingPointIdentifiers: true)
            XCTAssertEqual(updated.map(\.id), [first.id, distinct.id, saved.id])
        }
    }

    func testGPXCrossDayPrimingChecksCopiedIDsWithoutPruningArchiveOnlyRows() async throws {
        for background in [false, true] {
            for overlapsRevision in [false, true] {
                try await withModeJournalFixture { directory, settings, store, service in
                    let sample = try await self.prepareRemoteModeJournalCorrection(
                        settings: settings, store: store, service: service, account: self.modeJournalAccount("prime-copied-points")
                    )
                    try store.setStorageMode(.localOnly)
                    settings.locationStorageMode = .localOnly
                    let previous = self.archiveURL(in: directory, for: sample.old)
                    let previousBytes = try Data(contentsOf: previous)
                    let journal = try XCTUnwrap(store.pendingGPXMutationJournal())
                    XCTAssertTrue(journal.entries.contains { $0.supersededID == sample.old.id })

                    let target = self.archiveURL(in: directory, for: sample.refined)
                    let copiedID = overlapsRevision ? sample.refined.id : UUID()
                    let first = self.point(at: sample.refined.timestamp.timeIntervalSince1970 + 5, latitude: 32, id: copiedID)
                    let second = self.point(at: sample.refined.timestamp.timeIntervalSince1970 + 10, latitude: 33, id: copiedID)
                    let bytes = Data(GPXExporter.string(points: [first, second], name: target.lastPathComponent,
                        preservingPointIdentifiers: true).utf8)
                    try bytes.write(to: target)
                    let succeeded: Bool
                    if background {
                        succeeded = await service.exportPendingDatesAndCurrentDayInBackground(now: sample.now)
                    } else {
                        succeeded = service.exportPendingDatesAndCurrentDay(now: sample.now)
                    }
                    if overlapsRevision {
                        XCTAssertFalse(succeeded)
                        XCTAssertEqual(try Data(contentsOf: target), bytes)
                        XCTAssertEqual(try Data(contentsOf: previous), previousBytes)
                    } else {
                        XCTAssertTrue(succeeded)
                        let retained = try GPXImporter.points(from: Data(contentsOf: target), preservingPointIdentifiers: true)
                        XCTAssertEqual(retained.map(\.id), [sample.refined.id, copiedID, copiedID])
                        XCTAssertEqual(GPXExporter.semanticPointPayloads(retained),
                                       GPXExporter.semanticPointPayloads([sample.refined, first, second]))
                        XCTAssertTrue(try GPXImporter.points(from: Data(contentsOf: previous)).isEmpty)
                    }
                }
            }
        }
    }

    func testGPXCleanupPlansFromTwoWindowsCannotConfirmDifferentBytesWithSameName() async throws {
        try await withCleanupArchiveFixture { archive, service, saved in
            let old = archive.appendingPathComponent("ShutterMap.gpx")
            try Data(GPXExporter.string(points: [saved], name: old.lastPathComponent).utf8).write(to: old)
            let firstPreview = try await service.prepareUnusedGeneratedGPXFiles()
            let firstPlan = try XCTUnwrap(firstPreview)
            let added = self.point(at: saved.timestamp.timeIntervalSince1970 + 60, latitude: 32)
            let replacement = Data(GPXExporter.string(points: [saved, added], name: old.lastPathComponent).utf8)
            try replacement.write(to: old, options: .atomic)
            let secondPreview = try await service.prepareUnusedGeneratedGPXFiles()
            let secondPlan = try XCTUnwrap(secondPreview)
            XCTAssertEqual(firstPlan.filenames, [old.lastPathComponent])
            XCTAssertEqual(secondPlan.filenames, firstPlan.filenames)

            do {
                _ = try await service.deleteUnusedGeneratedGPXFiles(firstPlan)
                XCTFail("The first window must retain its original file digest.")
            } catch { }
            XCTAssertEqual(try Data(contentsOf: old), replacement)
            let removed = try await service.deleteUnusedGeneratedGPXFiles(secondPlan)
            XCTAssertEqual(removed, 1)
            let current = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily))
            let remaining = try GPXImporter.points(from: Data(contentsOf: current))
            XCTAssertEqual(Set(remaining.map(\.timestamp)), [saved.timestamp, added.timestamp])
        }
    }

    func testGPXCleanupFinalDeleteRequiresOwnedCurrentFileEvenWithIdenticalPoints() async throws {
        try await withCleanupArchiveFixture { archive, _, saved in
            let current = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily))
            let selectedXML = GPXExporter.string(points: [saved], name: current.lastPathComponent)
            try Data(selectedXML.utf8).write(to: current)
            let foreign = Data(selectedXML.replacingOccurrences(of: "creator=\"ShutterMap\"", with: "creator=\"RoutePlanner\"").utf8)
            XCTAssertNotEqual(foreign, Data(selectedXML.utf8))
            let old = archive.appendingPathComponent("ShutterMap.gpx")
            let original = Data(GPXExporter.string(points: [saved], name: old.lastPathComponent).utf8)
            try original.write(to: old)
            let cancellation = GPXFileInspectionCancellation()
            let coverage = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
                tracks: [DayTrack(day: saved.timestamp, points: [saved])], directory: archive, grouping: .daily,
                candidateFilenames: [old.lastPathComponent], cancellation: cancellation
            ))
            let digest = try XCTUnwrap(coverage[old.lastPathComponent])
            do {
                _ = try await DailyGPXExportService.coordinatedDeleteCoveredCandidate(
                    at: old, expectedDigest: digest, directory: archive, grouping: .daily,
                    cancellation: cancellation, validateDestination: {},
                    afterPreflight: { try foreign.write(to: current, options: .atomic) }
                )
                XCTFail("Matching coordinates in another application's file cannot justify deleting the archive.")
            } catch { }
            XCTAssertEqual(try Data(contentsOf: old), original)
            XCTAssertEqual(try Data(contentsOf: current), foreign)
        }
    }

    func testGPXCleanupPreservesDataFromLegacyDailyArchiveWithoutCoordinateDeclaration() async throws {
        try await withCleanupArchiveFixture(grouping: .weekly) { archive, service, saved in
            let old = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .daily))
            let name = old.deletingPathExtension().lastPathComponent
            // The original daily exporter used the bbtech.studio namespace and no coordinate declaration.
            let legacy = Data("""
                <gpx version="1.1" creator="ShutterMap" xmlns="http://www.topografix.com/GPX/1/1" xmlns:shuttermap="https://bbtech.studio/shuttermap/1">
                  <metadata><name>\(name)</name><time>2026-08-07T10:00:00.000Z</time></metadata>
                  <trk><name>\(name)</name><trkseg><trkpt lat="31.1" lon="121.2">
                    <ele>4.0</ele><time>2026-08-07T10:00:00.000Z</time>
                    <extensions><shuttermap:source>timedGPS</shuttermap:source><shuttermap:accuracy>8.0</shuttermap:accuracy></extensions>
                  </trkpt></trkseg></trk>
                </gpx>
                """.utf8)
            try legacy.write(to: old)
            let prepared = try await service.prepareUnusedGeneratedGPXFiles()
            let plan = try XCTUnwrap(prepared)
            XCTAssertEqual(plan.filenames, [old.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: old), legacy)
            let removed = try await service.deleteUnusedGeneratedGPXFiles(plan)
            XCTAssertEqual(removed, 1)
            let current = archive.appendingPathComponent(DailyGPXPlan.filename(for: saved.timestamp, grouping: .weekly))
            let result = try GPXImporter.points(from: Data(contentsOf: current))
            let copied = try XCTUnwrap(result.first { $0.source == .timedGPS })
            XCTAssertEqual(copied.latitude, 31.1)
            XCTAssertEqual(copied.longitude, 121.2)
            XCTAssertEqual(copied.measuredHorizontalAccuracy, 8)
            XCTAssertEqual(copied.measuredAltitude, 4)
            XCTAssertEqual(copied.timestamp, saved.timestamp.addingTimeInterval(-30))
        }
    }

    func testJapaneseErasExportIntoDistinctGregorianDailyAndMonthlyArchives() throws {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = gregorian.timeZone
        let dates = try [1989, 2019].map { year in
            try XCTUnwrap(gregorian.date(from: DateComponents(
                year: year, month: 6, day: 1, hour: 12
            )))
        }
        XCTAssertEqual(dates.map { japanese.component(.year, from: $0) }, [1, 1])
        XCTAssertNotEqual(japanese.component(.era, from: dates[0]),
                          japanese.component(.era, from: dates[1]))
        let points = dates.map { point(at: $0.timeIntervalSince1970) }

        for grouping in [GPXFileGrouping.daily, .monthly] {
            let archives = Dictionary(grouping: points) {
                DailyGPXPlan.filename(for: $0.timestamp, grouping: grouping, calendar: japanese)
            }
            XCTAssertEqual(archives.count, 2)
            XCTAssertFalse(DailyGPXPlan.datesShareFile(
                dates[0], dates[1], grouping: grouping, calendar: japanese
            ))
            for source in points {
                let filename = DailyGPXPlan.filename(
                    for: source.timestamp, grouping: grouping, calendar: japanese
                )
                XCTAssertEqual(filename, DailyGPXPlan.filename(
                    for: source.timestamp, grouping: grouping, calendar: gregorian
                ))
                let contents = try XCTUnwrap(archives[filename])
                let parsed = try GPXImporter.points(from: Data(GPXExporter.string(
                    points: contents, name: filename, preservingPointIdentifiers: true
                ).utf8), preservingPointIdentifiers: true)
                XCTAssertEqual(parsed, [source])
                XCTAssertEqual(DailyGPXPlan.grouping(forGeneratedGPXFilename: filename), grouping)
            }
        }
    }

    func testGregorianArchiveNamesKeepLocalDayAndMonthBoundariesForJapaneseDisplayCalendar() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2019-05-31T16:30:00Z"))
        for (offset, expectedDaily, expectedMonthly) in [
            (8 * 3_600, "ShutterMap-2019-06-01.gpx", "ShutterMap-2019-06.gpx"),
            (-8 * 3_600, "ShutterMap-2019-05-31.gpx", "ShutterMap-2019-05.gpx")
        ] {
            for identifier in [Calendar.Identifier.gregorian, .japanese] {
                var calendar = Calendar(identifier: identifier)
                calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: offset))
                XCTAssertEqual(DailyGPXPlan.filename(for: instant, grouping: .daily,
                                                    calendar: calendar), expectedDaily)
                XCTAssertEqual(DailyGPXPlan.filename(for: instant, grouping: .monthly,
                                                    calendar: calendar), expectedMonthly)
                XCTAssertEqual(DailyGPXPlan.filename(for: instant, grouping: .single,
                                                    calendar: calendar), "ShutterMap.gpx")
            }
        }
    }

    func testGregorianWeeklyArchiveNamesKeepCallerWeekRulesAndLocalWeekBoundary() throws {
        let newYear = try XCTUnwrap(ISO8601DateFormatter().date(from: "2016-01-01T12:00:00Z"))
        for (firstWeekday, minimumDays, expected) in [
            (2, 4, "ShutterMap-2015-W53.gpx"),
            (1, 1, "ShutterMap-2016-W01.gpx")
        ] {
            for identifier in [Calendar.Identifier.gregorian, .japanese] {
                var calendar = Calendar(identifier: identifier)
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                calendar.firstWeekday = firstWeekday
                calendar.minimumDaysInFirstWeek = minimumDays
                XCTAssertEqual(DailyGPXPlan.filename(for: newYear, grouping: .weekly,
                                                    calendar: calendar), expected)
            }
        }

        let boundary = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-06T16:30:00Z"))
        for (offset, expected) in [(8 * 3_600, "ShutterMap-2026-W37.gpx"),
                                   (-8 * 3_600, "ShutterMap-2026-W36.gpx")] {
            var calendar = Calendar(identifier: .japanese)
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: offset))
            calendar.firstWeekday = 2
            calendar.minimumDaysInFirstWeek = 4
            XCTAssertEqual(DailyGPXPlan.filename(for: boundary, grouping: .weekly,
                                                calendar: calendar), expected)
        }
    }

    func testLegacyJapaneseFilenameDoesNotHideMissingArchivesOrBroadenCleanupRecognition() throws {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = gregorian.timeZone
        let dates = try [1989, 2019].map { year in
            try XCTUnwrap(gregorian.date(from: DateComponents(
                year: year, month: 6, day: 1, hour: 12
            )))
        }
        let tracks = dates.map {
            DayTrack(day: japanese.startOfDay(for: $0), points: [point(at: $0.timeIntervalSince1970)])
        }
        for (grouping, legacyName) in [(GPXFileGrouping.daily, "ShutterMap-0001-06-01.gpx"),
                                      (.monthly, "ShutterMap-0001-06.gpx")] {
            XCTAssertEqual(DailyGPXPlan.missingGPXDays(
                tracks: tracks, existingFilenames: [legacyName], grouping: grouping,
                calendar: japanese
            ), Set(tracks.map(\.day)))
            XCTAssertEqual(DailyGPXPlan.grouping(forGeneratedGPXFilename: legacyName), grouping)
            XCTAssertFalse(DailyGPXPlan.unusedGeneratedGPXFilenames(
                in: [legacyName], keeping: grouping
            ).contains(legacyName), "The naming fix must not offer same-layout legacy archives for deletion")
        }
        XCTAssertEqual(DailyGPXPlan.unusedGeneratedGPXFilenames(in: [
            "ShutterMap-2019-06-01.gpx", "ShutterMap-2019-06.gpx", "ShutterMap-2019-W22.gpx",
            "ShutterMap.gpx", "trip.gpx", "ShutterMap-2019-06-01.gpx.bak"
        ], keeping: .daily), ["ShutterMap-2019-06.gpx", "ShutterMap-2019-W22.gpx", "ShutterMap.gpx"])
    }

    func testLegacyJapaneseArchiveConversionPreservesOriginalAndSeparatesEverySerializedYear() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPXEra-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Calendar.autoupdatingCurrent.timeZone
        let points = try [1989, 2019].map { year in
            let date = try XCTUnwrap(calendar.date(from: DateComponents(
                year: year, month: 6, day: 1, hour: 12
            )))
            return point(at: date.timeIntervalSince1970)
        }
        let legacyName = "ShutterMap-0001-06.gpx"
        let legacyURL = directory.appendingPathComponent(legacyName)
        let original = Data(GPXExporter.string(
            points: points, name: legacyName, preservingPointIdentifiers: true
        ).utf8)
        try original.write(to: legacyURL)
        let cancellation = GPXFileInspectionCancellation()
        for _ in 0..<2 {
            try DailyGPXExportService.completeCleanupLayout(
                tracks: [], directory: directory, grouping: .daily,
                candidateFilenames: [legacyName], cancellation: cancellation
            )
            XCTAssertEqual(try Data(contentsOf: legacyURL), original)
            for source in points {
                let filename = DailyGPXPlan.filename(for: source.timestamp, grouping: .daily)
                let data = try Data(contentsOf: directory.appendingPathComponent(filename))
                let parsed = try GPXImporter.points(from: data, preservingPointIdentifiers: true)
                XCTAssertEqual(parsed, [source])
            }
            XCTAssertNotNil(try DailyGPXExportService.cleanupCoverageDigests(
                tracks: [], directory: directory, grouping: .daily,
                candidateFilenames: [legacyName], cancellation: cancellation
            ))
        }
    }

    private func withStore(_ body: (TrackStore) throws -> Void) throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPXAudit-\(identifier)", isDirectory: true)
        let suiteName = "ShutterMap.GPXAudit.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try body(TrackStore(storageDirectory: directory, defaults: defaults))
    }

    func testGPXImportPreservesSubmillisecondSeparationThroughDuplicateFiltering() throws {
        // The same physical location can have two distinct observations just outside
        // the duplicate window. Parsing must not collapse 2.0005 seconds to 2.
        let xml = """
        <gpx>
          <wpt lat="31" lon="121"><time>2026-01-01T08:00:00.123400+08:00</time></wpt>
          <wpt lat="31" lon="121"><time>2026-01-01T00:00:02.123900Z</time></wpt>
        </gpx>
        """
        let points = try GPXImporter.points(from: Data(xml.utf8))
        XCTAssertEqual(points.count, 2)
        let start = try XCTUnwrap(points.first).timestamp
        let end = try XCTUnwrap(points.last).timestamp
        XCTAssertEqual(end.timeIntervalSince(start), 2.0005, accuracy: 0.000001)
        try withStore { store in
            XCTAssertEqual(try store.importNewPoints(points).count, 2)
            XCTAssertEqual(try store.importNewPoints(points).count, 0)
        }
        let exported = GPXExporter.string(points: points, name: "Sample")
        let roundTrip = try GPXImporter.points(from: Data(exported.utf8))
        try withStore { store in
            XCTAssertEqual(try store.importNewPoints(roundTrip).count, 2)
        }
    }

    func testShareAndDailyArchiveRestoreBothSidesOfSubmillisecondDuplicateBoundary() throws {
        for (end, count) in [("02.123400", 2), ("02.123100", 1), ("02.123000", 1)] {
            let source = Data("""
            <gpx><trk><trkseg>
              <trkpt lat="31" lon="121"><time>2026-11-21T00:00:00.123100Z</time></trkpt>
              <trkpt lat="31.00005" lon="121"><time>2026-11-21T00:00:\(end)Z</time></trkpt>
            </trkseg></trk></gpx>
            """.utf8)
            let first = try GPXImporter.points(from: source)
            try withStore { sourceStore in
                let accepted = try sourceStore.importNewPoints(first)
                XCTAssertEqual(accepted.count, count)
                // Exercise the share document and the identifier-preserving
                // writer used by daily, weekly and monthly automatic exports.
                let share = GPXDocument(points: accepted, name: "trip").data
                let archive = Data(GPXExporter.string(points: accepted, name: "ShutterMap-2026-11-21",
                                                      preservingPointIdentifiers: true).utf8)
                for data in [share, archive] {
                    let parsed = try GPXImporter.points(from: data)
                    XCTAssertEqual(parsed.map(\.timestamp), accepted.map(\.timestamp))
                    try withStore { destination in
                        XCTAssertEqual(try destination.importNewPoints(parsed).count, count)
                        XCTAssertEqual(try destination.importNewPoints(parsed).count, 0)
                    }
                }
            }
        }
    }

    func testReopenedStoreKeepsPreciseGPXPointsWhenRegroupingDailyArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        let storage = root.appendingPathComponent("store", isDirectory: true)
        let suite = "ShutterMap.GPXReopen." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
        settings.gpxFileGrouping = .daily
        let source = Data("""
            <gpx><wpt lat="31" lon="121"><time>2026-11-21T00:00:00.123400Z</time></wpt>
            <wpt lat="31.00005" lon="121"><time>2026-11-21T00:00:02.123900Z</time></wpt></gpx>
            """.utf8)
        let original = try GPXImporter.points(from: source)
        let date = try XCTUnwrap(original.last?.timestamp)
        XCTAssertNotEqual(Date(timeIntervalSince1970: date.timeIntervalSince1970), date)
        do {
            let store = TrackStore(storageDirectory: storage, defaults: defaults)
            XCTAssertEqual(try store.importNewPoints(original).count, 2)
            let exporter = DailyGPXExportService(defaults: defaults, settings: settings,
                store: store, localDirectoryOverride: archive, hasFullAccess: { true })
            XCTAssertTrue(exporter.exportCurrentDay(now: date))
        }
        let reopened = TrackStore(storageDirectory: storage, defaults: defaults)
        XCTAssertEqual(reopened.points.map(\.timestamp), original.map(\.timestamp))
        XCTAssertEqual(reopened.points.map(\.id), original.map(\.id))
        settings.gpxFileGrouping = .monthly
        let service = DailyGPXExportService(defaults: defaults, settings: settings,
            store: reopened, localDirectoryOverride: archive, hasFullAccess: { true })
        let preview = try await service.prepareUnusedGeneratedGPXFiles()
        let plan = try XCTUnwrap(preview)
        let removed = try await service.deleteUnusedGeneratedGPXFiles(plan)
        XCTAssertEqual(removed, 1)
        let monthly = archive.appendingPathComponent(DailyGPXPlan.filename(for: date, grouping: .monthly))
        let parsed = try GPXImporter.points(from: Data(contentsOf: monthly), preservingPointIdentifiers: true)
        XCTAssertEqual(parsed.map(\.id), original.map(\.id))
        XCTAssertEqual(parsed.map(\.timestamp), original.map(\.timestamp))
    }

    func testGPXTimestampPrecisionChecksRespectConcurrentAndLegacySQLiteWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("locations.sqlite")
        let database = try LocationPointDatabase(url: url)
        let date = try XCTUnwrap(GPXDateFormatter.parse("2026-11-21T00:00:02.123900Z"))
        let sameUnix = Date(timeIntervalSince1970: date.timeIntervalSince1970)
        XCTAssertNotEqual(date, sameUnix)
        let id = UUID()
        func row(_ time: Date) -> LocationPoint {
            LocationPoint(id: id, timestamp: time, latitude: 31, longitude: 121,
                          horizontalAccuracy: 2, source: .importedGPX)
        }
        func delete(_ expected: LocationPoint) throws -> Bool {
            try database.applyRemoteInBatches(upserting: [], deleting: [id], expectations: [id: .present(expected)],
                stateUpdate: nil, expectedStateValue: nil, generationStateKey: "test", expectedGenerationValue: nil)
        }
        try database.upsert([row(date)])
        XCTAssertFalse(try delete(row(sameUnix)))
        // A previous build knows only the Unix column and leaves the optional
        // precision value behind when it writes a new timestamp.
        _ = try sqliteValue(at: url, query: "UPDATE location_points SET timestamp = 1700000000 WHERE id = '\(id.uuidString)'")
        let legacy = row(Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(try database.loadAll(), [legacy])
        XCTAssertFalse(try delete(row(date)))
        XCTAssertTrue(try delete(legacy))
    }

    func testPreciseCleanupCoverageAndLegacyRevisionMatchingRequireDistinctRecords() throws {
        func imported(_ fraction: String) throws -> LocationPoint {
            let xml = "<gpx><wpt lat=\"31\" lon=\"121\"><time>2026-11-21T00:00:00.\(fraction)Z</time></wpt></gpx>"
            return try XCTUnwrap(GPXImporter.points(from: Data(xml.utf8)).first)
        }
        let precise = try imported("123100"), edited = try imported("123400"), old = try imported("123")
        XCTAssertFalse(DailyGPXPlan.currentLayoutFileContains(expected: [precise], existing: [edited]))
        XCTAssertFalse(DailyGPXPlan.currentLayoutFileContains(expected: [precise], existing: [old]))
        let exact = try XCTUnwrap(GPXExporter.semanticPointPayloads([precise]).first)
        let coarse = try XCTUnwrap(GPXExporter.semanticPointPayloads([old]).first)
        for stored in [exact, coarse] {
            let revision = try XCTUnwrap(GPXSupersededPoint(entry: .init(sequence: 1,
                timestamp: precise.timestamp, supersededID: precise.id, supersededPayload: stored)))
            XCTAssertEqual(try DailyGPXExportService.onDiskRevisions([revision], existing: [precise]).first?.payload, exact)
            XCTAssertEqual(try DailyGPXExportService.onDiskRevisions([revision], existing: [old]).first?.payload, coarse)
            XCTAssertNotEqual(try DailyGPXExportService.onDiskRevisions([revision], existing: [edited]).first?.payload,
                              GPXExporter.semanticPointPayloads([edited]).first)
            XCTAssertThrowsError(try DailyGPXExportService.onDiskRevisions([revision], existing: [old, precise]))
        }
    }

    func testHighPrecisionGPXTimestampsAtReferenceEpochRoundTripWithoutChangingArchiveSignatures() throws {
        let intervals = [-0.1, -0.0005, -0.0001, -4e-9, Double.zero.nextDown,
                         0, Double.zero.nextUp, 0.001, 2.00000000003]
        for interval in intervals {
            let original = LocationPoint(timestamp: Date(timeIntervalSinceReferenceDate: interval),
                latitude: 31, longitude: 121, horizontalAccuracy: nil, source: .importedGPX)
            let xml = GPXDocument(points: [original], name: "trip").data
            let parsed = try XCTUnwrap(GPXImporter.points(from: xml).first)
            XCTAssertEqual(parsed.timestamp, original.timestamp)
            XCTAssertEqual(GPXExporter.semanticPointPayloads([original]), GPXExporter.semanticPointPayloads([parsed]))
        }
        let nearlyMidnight = "2000-12-31T23:59:59." + String(repeating: "9", count: 400) + "Z"
        XCTAssertEqual(GPXDateFormatter.parse(nearlyMidnight)?.timeIntervalSinceReferenceDate,
                       Double.zero.nextDown)
    }

    func testPaddedGPXMillisecondsPreserveExactLegacyDuplicateBoundary() throws {
        let xml = """
        <gpx>
          <wpt lat="31" lon="121"><time>2026-01-01T00:00:00.001Z</time></wpt>
          <wpt lat="31" lon="121"><time>2026-01-01T00:00:00.001000Z</time></wpt>
          <wpt lat="31" lon="121"><time>2026-01-01T00:00:02.001000Z</time></wpt>
        </gpx>
        """
        let points = try GPXImporter.points(from: Data(xml.utf8))
        guard points.count == 3 else { return XCTFail("Expected three parsed observations") }
        XCTAssertEqual(points[0].timestamp, points[1].timestamp)
        XCTAssertEqual(points[2].timestamp.timeIntervalSince(points[0].timestamp), 2)
        try withStore { store in
            XCTAssertEqual(try store.importNewPoints(points).count, 1)
        }
    }

    func testLongGPXFractionDoesNotAdvanceAcrossMidnight() throws {
        let xml = """
        <gpx><wpt lat="31" lon="121">
          <time>2026-01-01T23:59:59.99999999999999999999Z</time>
        </wpt></gpx>
        """
        let date = try XCTUnwrap(GPXImporter.points(from: Data(xml.utf8)).first?.timestamp)
        let midnight = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-02T00:00:00Z"))
        XCTAssertLessThan(date, midnight)
        XCTAssertLessThan(midnight.timeIntervalSince(date), 0.000001)
    }

    func testGPXImportDuplicateWindowIsIndependentOfFractionalSecondsAndBatching() throws {
        var cases: [(start: TimeInterval, separation: TimeInterval)] = []
        for fraction in [0.0, 0.49, 0.51, 0.99] {
            for separation in [2.0, 2.01, 2.98, 3.01] {
                cases.append((1_800_000_000 + fraction, separation))
            }
        }
        cases += [(-0.5, 2.0), (-0.5, 2.01)]

        for sample in cases {
            for startsWithExistingPoint in [false, true] {
                try withStore { store in
                    let first = point(at: sample.start, accuracy: 8, source: .importedGPX)
                    let second = point(at: sample.start + sample.separation,
                                       latitude: 31.0001, accuracy: 8, source: .importedGPX)
                    if startsWithExistingPoint { XCTAssertTrue(store.append(first)) }
                    let expectedCount = sample.separation <= 2 ? 1 : 2
                    let incoming = startsWithExistingPoint ? [second] : [second, first]
                    let committed = try store.importNewPoints(incoming)
                    let context = "start=\(sample.start), separation=\(sample.separation), existing=\(startsWithExistingPoint)"

                    XCTAssertEqual(store.points.count, expectedCount, context)
                    XCTAssertEqual(committed.count,
                                   expectedCount - (startsWithExistingPoint ? 1 : 0), context)
                    XCTAssertEqual(store.points.map(\.timestamp),
                                   store.points.map(\.timestamp).sorted(), context)
                    XCTAssertTrue(store.points.contains(where: { $0.id == first.id }), context)
                    XCTAssertEqual(store.points.contains(where: { $0.id == second.id }),
                                   expectedCount == 2, context)
                }
            }
        }
    }

    func testGPXImportFractionalBoundarySurvivesReloadAndRepeatedGPXImport() throws {
        for separation in [2.0, 2.01, 2.98] {
            for startsWithExistingPoint in [false, true] {
                let identifier = UUID().uuidString
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ShutterMap-GPXImportReload-\(identifier)", isDirectory: true)
                let suiteName = "ShutterMap.GPXImportReload.\(identifier)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    try? FileManager.default.removeItem(at: directory)
                }
                let first = point(at: 1_800_000_000.51, accuracy: 8, source: .importedGPX)
                let second = point(at: first.timestamp.timeIntervalSince1970 + separation,
                                   latitude: 31.0001, accuracy: 8, source: .importedGPX)
                let document = Data(GPXExporter.string(points: [first, second], name: "Import boundary").utf8)
                let parsed = try GPXImporter.points(from: document)
                let expectedCount = separation <= 2 ? 1 : 2
                var committedIDs: Set<UUID> = []
                do {
                    let store = TrackStore(storageDirectory: directory, defaults: defaults)
                    if startsWithExistingPoint { XCTAssertTrue(store.append(parsed[0])) }
                    let incoming = try GPXImporter.points(from: document)
                    XCTAssertEqual(try store.importNewPoints(incoming).count,
                                   expectedCount - (startsWithExistingPoint ? 1 : 0))
                    committedIDs = Set(store.points.map(\.id))
                }

                let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertEqual(reloaded.points.count, expectedCount)
                XCTAssertEqual(Set(reloaded.points.map(\.id)), committedIDs)
                XCTAssertTrue(try reloaded.importNewPoints(GPXImporter.points(from: document)).isEmpty)
                XCTAssertEqual(Set(reloaded.points.map(\.id)), committedIDs)
                XCTAssertNil(reloaded.persistenceError)
            }
        }
    }

    func testGPXImportFiltersInvalidPointsBeforeIndexingAndPreservesUUIDAndDistanceRules() throws {
        try withStore { store in
            let first = point(at: 1_800_000_000, accuracy: 8, source: .importedGPX)
            let distinct = point(at: 1_800_000_001, latitude: 32, accuracy: 8, source: .importedGPX)
            let reusedID = point(at: 1_800_000_060, latitude: 33, accuracy: 8,
                                 source: .importedGPX, id: first.id)
            let invalid = [
                point(at: .nan), point(at: .infinity), point(at: -.infinity),
                point(at: 1_800_000_002, latitude: .nan),
                point(at: 1_800_000_002, accuracy: LocationPoint.maximumGPXHorizontalAccuracyMeters + 1)
            ]
            XCTAssertTrue(try store.importNewPoints(invalid).isEmpty)
            XCTAssertEqual(try store.importNewPoints(invalid + [reusedID, distinct, first]).map(\.id),
                           [first.id, distinct.id])
            XCTAssertEqual(store.points.map(\.id), [first.id, distinct.id])
            XCTAssertTrue(try store.importNewPoints([reusedID, first, distinct]).isEmpty)
            XCTAssertNil(store.persistenceError)
        }
    }

    func testGPXImportFiniteExtremeDatesDoNotRequireIntegerSecondConversion() throws {
        try withStore { store in
            let times = [-TimeInterval(Int.max) * 2, TimeInterval(Int.max) * 2]
            let incoming = times.map { point(at: $0, accuracy: 8, source: .importedGPX) }
            XCTAssertTrue(incoming.allSatisfy(\.canBeWrittenToGPX))
            XCTAssertEqual(try store.importNewPoints(Array(incoming.reversed())).count, 2)
            XCTAssertEqual(store.points.map(\.timestamp), incoming.map(\.timestamp))
            XCTAssertTrue(try store.importNewPoints(times.map {
                point(at: $0, accuracy: 8, source: .importedGPX)
            }).isEmpty)
            XCTAssertNil(store.persistenceError)
        }
    }

    private func sqliteValue(at url: URL, query: String) throws -> String {
        var connection: OpaquePointer?
        let openResult = sqlite3_open(url.path, &connection)
        defer { sqlite3_close(connection) }
        guard openResult == SQLITE_OK else {
            throw NSError(domain: "GPXAuditRegressionTests.SQLite", code: Int(openResult))
        }
        sqlite3_busy_timeout(connection, 5_000)
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(connection, query, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepareResult == SQLITE_OK else {
            throw NSError(domain: "GPXAuditRegressionTests.SQLite", code: Int(prepareResult))
        }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw NSError(domain: "GPXAuditRegressionTests.SQLite", code: Int(result))
        }
        guard result == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            return ""
        }
        return String(cString: text)
    }

    private func withSemanticallyCorruptLocalStore(
        _ body: (TrackStore, URL, LocationPoint, UserDefaults) throws -> Void
    ) throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-BlockedMode-\(identifier)", isDirectory: true)
        let suiteName = "ShutterMap.BlockedMode.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("locations-local.sqlite")
        let valid = point(at: 1_725_000_000, accuracy: 8, source: .timedGPS, needsUpload: false)
        let damaged = point(at: 1_725_001_000, latitude: 32, accuracy: 8,
                            source: .timedGPS, needsUpload: false)
        do {
            let database = try LocationPointDatabase(url: url)
            try database.apply(upserting: [valid, damaged], deleting: [], markingUploaded: [])
        }
        // SQLite remains structurally sound, while decoding one location must
        // fail. Recovery must preserve the other, still-readable location.
        _ = try sqliteValue(at: url, query:
            "UPDATE location_points SET latitude = 91 WHERE id = '\(damaged.id.uuidString)'")
        XCTAssertEqual(try sqliteValue(at: url, query: "PRAGMA integrity_check"), "ok")
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.points.isEmpty)
        XCTAssertNotNil(store.persistenceError)
        XCTAssertFalse(store.append(valid))
        try body(store, url, valid, defaults)
    }

    func testUnreadableLocalHistoryRejectsEveryStorageModeChangeWithoutLosingRows() throws {
        try withSemanticallyCorruptLocalStore { store, url, valid, defaults in
            let originalError = try XCTUnwrap(store.persistenceError)
            for target in [LocationStorageMode.localAndICloud, .iCloudOnly] {
                XCTAssertThrowsError(try store.setStorageMode(target)) { error in
                    guard let storageError = error as? TrackStore.AccountScopeError,
                          case .localCacheUnavailable(let reason) = storageError else {
                        return XCTFail("Expected the existing local-history failure, got \(error)")
                    }
                    XCTAssertEqual(reason, originalError)
                }
                XCTAssertEqual(store.storageMode, .localOnly)
                XCTAssertEqual(defaults.string(forKey: LocationStorageMode.defaultsKey),
                               LocationStorageMode.localOnly.rawValue)
                XCTAssertEqual(store.persistenceError, originalError)
                XCTAssertFalse(store.append(valid), "A failed switch must not unblock persistence")
                XCTAssertFalse(store.removeAll(), "A failed switch must not unblock history deletion")
                XCTAssertTrue(store.points.isEmpty)
                XCTAssertEqual(try sqliteValue(at: url, query: "SELECT COUNT(*) FROM location_points"), "2")
                XCTAssertEqual(try sqliteValue(at: url, query:
                    "SELECT COUNT(*) FROM location_points WHERE latitude = 91"), "1")
                let database = try LocationPointDatabase(url: url)
                XCTAssertEqual(try database.load(recordIDs: [valid.id]), [valid])
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            XCTAssertFalse(entries.contains { $0.hasPrefix("locations-staging-") },
                           "Reject the transition before creating any new storage generation")
            XCTAssertFalse(entries.contains(TrackStore.storageModeTransitionMarkerFileName))
        }
    }

    func testSameStorageModeIsANoOpWhileUnreadableHistoryRemainsBlocked() throws {
        try withSemanticallyCorruptLocalStore { store, url, valid, defaults in
            let originalError = try XCTUnwrap(store.persistenceError)
            XCTAssertNoThrow(try store.setStorageMode(.localOnly))
            XCTAssertEqual(store.storageMode, .localOnly)
            XCTAssertEqual(defaults.string(forKey: LocationStorageMode.defaultsKey),
                           LocationStorageMode.localOnly.rawValue)
            XCTAssertEqual(store.persistenceError, originalError)
            XCTAssertFalse(store.append(valid))
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertEqual(try sqliteValue(at: url, query: "SELECT COUNT(*) FROM location_points"), "2")
            let database = try LocationPointDatabase(url: url)
            XCTAssertEqual(try database.load(recordIDs: [valid.id]), [valid])
        }
    }

    private func withCloudStore(
        _ body: (TrackStore, UserDefaults, URL, String) async throws -> Void
    ) async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-RemoteIdentity-\(identifier)", isDirectory: true)
        let suiteName = "ShutterMap.RemoteIdentity.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue,
                     forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        let scope = TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.com.example.RemoteIdentity",
            userRecordName: identifier
        )
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        _ = try store.bind(toCloudAccountScope: scope)
        try await body(store, defaults, directory, scope)
    }

    private func preparePendingCloudRefinement(
        in store: TrackStore, accountScope: String
    ) throws -> LocationPoint {
        let original = point(at: 1_725_000_000, accuracy: 50, needsUpload: false)
        try store.mergeRemote([original], accountScope: accountScope)
        XCTAssertTrue(store.append(point(
            at: 1_725_000_010, latitude: 31.00001, longitude: 121.00001,
            accuracy: 5, source: .refinedGPS
        )))
        let entry = try XCTUnwrap(store.pendingUploadEntries(
            limit: 10, accountScope: accountScope
        ).first)
        XCTAssertEqual(entry.point.id, original.id)
        XCTAssertTrue(entry.hasRemoteRecord)
        return entry.point
    }

    func testCloudCompactionPreservesRemoteDeletionProtectionComparedWithUnchangedMode() async throws {
        for target in [LocationStorageMode.localAndICloud, .iCloudOnly] {
            try await withCloudStore { store, _, _, scope in
                _ = try preparePendingCloudRefinement(in: store, accountScope: scope)
                try store.setStorageMode(target)
                try store.setStorageMode(target)
                let pending = try store.pendingUploadEntries(limit: 10, accountScope: scope)
                XCTAssertEqual(pending.count, 1)
                XCTAssertTrue(try XCTUnwrap(pending.first).hasRemoteRecord)

                // An initial/expired-token snapshot omits the deleted UUID.
                // Switching storage must not turn that deletion into a new upload.
                _ = try await store.mergeRemoteInBackground(
                    [], isFullSnapshot: true, accountScope: scope
                )
                XCTAssertTrue(store.points.isEmpty)
                XCTAssertTrue(try store.pendingUploadEntries(
                    limit: 10, accountScope: scope
                ).isEmpty)
            }
        }
    }

    func testCloudCompactionIdentitySurvivesRelaunchStagingMergeWithoutMarkingNewPoints() async throws {
        try await withCloudStore { store, defaults, directory, scope in
            let refinement = try preparePendingCloudRefinement(in: store, accountScope: scope)
            let fresh = point(at: 1_725_001_000, latitude: 32, source: .timedGPS)
            XCTAssertTrue(store.append(fresh))
            try store.setStorageMode(.iCloudOnly)

            let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
            let staged = point(at: 1_725_002_000, latitude: 33, source: .timedGPS)
            XCTAssertTrue(relaunched.append(staged))
            _ = try relaunched.bind(toCloudAccountScope: scope)
            let entries = try relaunched.pendingUploadEntries(limit: 10, accountScope: scope)
            let flags = Dictionary(uniqueKeysWithValues: entries.map {
                ($0.point.id, $0.hasRemoteRecord)
            })
            XCTAssertEqual(flags[refinement.id], true)
            XCTAssertEqual(flags[fresh.id], false)
            XCTAssertEqual(flags[staged.id], false)

            _ = try await relaunched.mergeRemoteInBackground(
                [], isFullSnapshot: true, accountScope: scope
            )
            XCTAssertEqual(Set(relaunched.points.map(\.id)), [fresh.id, staged.id])
            XCTAssertEqual(Set(try relaunched.pendingUploadEntries(
                limit: 10, accountScope: scope
            ).map { $0.point.id }), [fresh.id, staged.id])
        }
    }

    func testCloudCompactionDoesNotTransferRemoteIdentityToAnotherAccount() async throws {
        try await withCloudStore { store, _, _, scope in
            let refinement = try preparePendingCloudRefinement(in: store, accountScope: scope)
            let otherScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.RemoteIdentity",
                userRecordName: "other-\(UUID().uuidString)"
            )
            _ = try store.bind(toCloudAccountScope: otherScope)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(store.append(refinement))
            try store.setStorageMode(.iCloudOnly)
            XCTAssertFalse(try XCTUnwrap(store.pendingUploadEntries(
                limit: 10, accountScope: otherScope
            ).first).hasRemoteRecord)
            _ = try await store.mergeRemoteInBackground(
                [], isFullSnapshot: true, accountScope: otherScope
            )
            XCTAssertEqual(store.points.map(\.id), [refinement.id])

            _ = try store.bind(toCloudAccountScope: scope)
            XCTAssertTrue(try XCTUnwrap(store.pendingUploadEntries(
                limit: 10, accountScope: scope
            ).first).hasRemoteRecord)
        }
    }

    func testCloudCompactionCannotRestoreRemoteIdentityAfterLocalClear() async throws {
        try await withCloudStore { store, _, _, scope in
            let refinement = try preparePendingCloudRefinement(in: store, accountScope: scope)
            XCTAssertTrue(store.removeAll())
            XCTAssertTrue(store.append(refinement))
            try store.setStorageMode(.iCloudOnly)
            XCTAssertFalse(try XCTUnwrap(store.pendingUploadEntries(
                limit: 10, accountScope: scope
            ).first).hasRemoteRecord)
            _ = try await store.mergeRemoteInBackground(
                [], isFullSnapshot: true, accountScope: scope
            )
            XCTAssertEqual(store.points.map(\.id), [refinement.id])
        }
    }

    func testFailedFullRewritePreservesRemoteIdentityAndOriginalRowsAtomically() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-RemoteIdentityRollback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LocationPointDatabase(url: directory.appendingPathComponent("locations.sqlite"))
        let original = point(at: 1_725_000_000, needsUpload: false)
        try database.upsert([original])
        let refinement = point(at: 1_725_000_010, accuracy: 5,
                               source: .refinedGPS, id: original.id)
        try database.upsert([refinement])
        let invalid = point(at: 1_725_001_000, latitude: 91, source: .timedGPS)
        XCTAssertThrowsError(try database.replaceAll(with: [refinement, invalid]))
        XCTAssertEqual(try database.loadAll(), [refinement])
        XCTAssertTrue(try XCTUnwrap(database.loadPendingEntries(limit: 10).first).hasRemoteRecord)
        XCTAssertEqual(try database.recordIDsKnownInCloud(), [original.id])
    }

    func testGPXExportCanonicalizesAntimeridianLongitudes() throws {
        let original = [
            point(at: 20_000, longitude: 180),
            point(at: 20_001, longitude: -180)
        ]
        let xml = GPXExporter.string(points: original, name: "Antimeridian")
        let parsed = try GPXImporter.points(from: Data(xml.utf8))

        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed.map(\.longitude), [-180, -180])
        XCTAssertFalse(xml.contains("lon=\"180.00000000\""))
        XCTAssertTrue(xml.contains("lon=\"-180.00000000\""))
    }

    func testGPXExportNormalizesLongitudeAfterRoundingToSerializationPrecision() throws {
        let cases: [(input: Double, expected: Double)] = [
            (Double(180).nextDown, -180),
            (179.999999999, -180),
            (179.999999994, 179.99999999),
            (-179.999999999, -180),
            (-179.999999994, -179.99999999)
        ]
        for testCase in cases {
            let original = point(at: 20_000, longitude: testCase.input)
            let xml = GPXExporter.string(points: [original], name: "Precision")
            let parsed = try XCTUnwrap(GPXImporter.points(from: Data(xml.utf8)).first)

            XCTAssertEqual(parsed.longitude, testCase.expected, accuracy: 0.0000000001)
            XCTAssertGreaterThanOrEqual(parsed.longitude, -180)
            XCTAssertLessThan(parsed.longitude, 180,
                              "GPX 1.1 excludes +180, including after decimal rounding")
        }
    }

    func testGPXExportPreservesOrdinaryLongitudesAndOtherNumericFields() throws {
        let longitudes = [-179.75, -73.985656, -0.00000001, 0, 0.00000001, 121.473701, 179.99]
        let original = longitudes.enumerated().map { index, longitude in
            point(at: 20_000 + Double(index), latitude: index.isMultiple(of: 2) ? 90 : -90,
                  longitude: longitude, altitude: 180, accuracy: 30)
        }
        let parsed = try GPXImporter.points(from: Data(
            GPXExporter.string(points: original, name: "Ordinary coordinates").utf8
        ))

        XCTAssertEqual(parsed.map(\.longitude), longitudes)
        XCTAssertEqual(parsed.map(\.latitude), original.map(\.latitude))
        XCTAssertEqual(parsed.map(\.altitude), original.map(\.altitude))
        XCTAssertEqual(parsed.map(\.horizontalAccuracy), original.map(\.horizontalAccuracy))
    }

    func testGPXAntimeridianExportKeepsOriginalPointsAndStableRoundTripPayloads() throws {
        let original = [
            point(at: 20_000, longitude: 180),
            point(at: 20_001, longitude: 179.999999999),
            point(at: 20_002, longitude: -180)
        ]
        let before = original
        let parsed = try GPXImporter.points(from: Data(
            GPXExporter.string(points: original, name: "Round trip").utf8
        ))

        XCTAssertEqual(original, before, "Export must not rewrite stored or synced coordinates")
        XCTAssertEqual(original.map(\.longitude), [180, 179.999999999, -180])
        XCTAssertEqual(parsed.count, original.count)
        XCTAssertEqual(GPXExporter.semanticPointPayloads(original),
                       GPXExporter.semanticPointPayloads(parsed))
        XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: parsed, mergedPoints: original
        ), "Equivalent antimeridian representations must not cause repeated rewrites")
    }

    func testGPXExportLastSubmillisecondNeverAdvancesSecondDayOrYear() throws {
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        for boundaryText in [
            "2026-10-11T12:34:57Z", "2026-10-12T00:00:00Z",
            "2027-01-01T00:00:00Z", "1970-01-01T00:00:00Z",
            "2001-01-01T00:00:00Z"
        ] {
            let boundary = try XCTUnwrap(whole.date(from: boundaryText))
            let expectedSecond = String(whole.string(from: boundary.addingTimeInterval(-1)).dropLast())
            let dates = [
                boundary.addingTimeInterval(-0.0005),
                boundary.addingTimeInterval(-0.0001),
                Date(timeIntervalSinceReferenceDate: boundary.timeIntervalSinceReferenceDate.nextDown)
            ]
            for date in dates {
                // Preserve the reference-date precision, including the nearest
                // representable instant before the boundary.
                let original = LocationPoint(
                    timestamp: date, latitude: 31, longitude: 121, altitude: 4,
                    horizontalAccuracy: 30, source: .timedGPS
                )
                XCTAssertLessThan(original.timestamp, boundary)
                let xml = GPXExporter.string(
                    points: [original], name: "Second boundary", preservingPointIdentifiers: true
                )
                let parsed = try XCTUnwrap(GPXImporter.points(
                    from: Data(xml.utf8), preservingPointIdentifiers: true
                ).first)
                let payload = try XCTUnwrap(GPXExporter.semanticPointPayloads([original]).first)

                XCTAssertTrue(payload.contains("<time>\(expectedSecond)."), boundaryText)
                XCTAssertEqual(parsed.id, original.id)
                XCTAssertLessThan(parsed.timestamp, boundary, boundaryText)
                XCTAssertLessThanOrEqual(abs(parsed.timestamp.timeIntervalSince(date)), 0.0011)
                XCTAssertEqual(GPXExporter.semanticPointPayloads([original]),
                               GPXExporter.semanticPointPayloads([parsed]))
                XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(
                    existingPoints: [parsed], mergedPoints: [original]
                ))
            }
        }
    }

    func testGPXExportKeepsLegacyMillisecondPayloadsAndRoundTripSemantics() throws {
        // This independent formatter is the previous serialization behavior.
        let legacy = ISO8601DateFormatter()
        legacy.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for secondText in [
            "1969-12-31T23:59:59", "2001-01-01T00:00:00", "2026-10-11T23:59:59"
        ] {
            for fraction in ["000", "001", "123", "500", "999", "0006", "1236", "9986"] {
                let timestamp = try XCTUnwrap(legacy.date(from: "\(secondText).\(fraction)Z"))
                let original = LocationPoint(
                    timestamp: timestamp, latitude: 31, longitude: 121, altitude: 4,
                    horizontalAccuracy: 30, source: .timedGPS
                )
                let expectedTime = legacy.string(from: timestamp)
                let payload = try XCTUnwrap(GPXExporter.semanticPointPayloads([original]).first)
                XCTAssertTrue(payload.contains("<time>\(expectedTime)</time>"),
                              "Existing exact milliseconds and rounding within a second must stay compatible")
                let xml = GPXExporter.string(
                    points: [original], name: "Millisecond compatibility", preservingPointIdentifiers: true
                )
                let parsed = try XCTUnwrap(GPXImporter.points(
                    from: Data(xml.utf8), preservingPointIdentifiers: true
                ).first)
                XCTAssertEqual(parsed.id, original.id)
                XCTAssertEqual(GPXExporter.semanticPointPayloads([original]),
                               GPXExporter.semanticPointPayloads([parsed]))
            }
        }
    }

    func testSameCountStationaryRepairRequiresGPXWrite() {
        let earlier = point(at: 20_000, latitude: 45, longitude: 126, accuracy: 80)
        let newest = point(at: 20_900, latitude: 45.5, longitude: 126.5,
                           accuracy: 60, source: .visitArrival)
        let stale = point(at: 24_500, latitude: 45, longitude: 126,
                          accuracy: 80, source: .stationaryInterval)
        let correct = point(at: 24_500, latitude: 45.5, longitude: 126.5,
                            accuracy: 60, source: .stationaryInterval)
        let existing = [earlier, newest, stale]
        let merged = DailyGPXPlan.mergedFilePoints(
            existing: existing, current: [correct], through: correct.timestamp
        )
        XCTAssertEqual(merged.count, existing.count)
        XCTAssertFalse(merged.contains(where: { $0.id == stale.id }))
        XCTAssertTrue(merged.contains(where: { $0.id == correct.id }))
        XCTAssertTrue(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: existing, mergedPoints: merged
        ))
    }

    func testRefinementAcrossMidnightMarksBothFilesAndRemovesOnlyMovedIdentity() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let oldDate = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 26, hour: 23, minute: 59, second: 55
        )))
        let newDate = oldDate.addingTimeInterval(15)
        let old = point(at: oldDate.timeIntervalSince1970, accuracy: 80)
        let refined = point(
            at: newDate.timeIntervalSince1970,
            latitude: 31.00001, longitude: 121.00001,
            accuracy: 5, source: .refinedGPS
        )

        try withStore { store in
            XCTAssertNotNil(store.appendMutation(old))
            let mutation = try XCTUnwrap(store.appendMutation(refined))
            XCTAssertEqual(mutation.replaced?.id, old.id)
            XCTAssertEqual(mutation.replaced?.timestamp, oldDate)
            XCTAssertEqual(mutation.committed.id, old.id)
            XCTAssertEqual(mutation.committed.timestamp, newDate)
            XCTAssertEqual(store.points, [mutation.committed])
            let journal = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertEqual(journal.scope, "local")
            let oldPayload = try XCTUnwrap(
                GPXExporter.semanticPointPayloads([old]).first
            )
            XCTAssertTrue(journal.entries.contains { entry in
                entry.timestamp == oldDate
                    && entry.supersededID == old.id
                    && entry.supersededPayload == oldPayload
            })
            XCTAssertTrue(journal.entries.contains { entry in
                entry.timestamp == newDate
            })

            let pendingDays = DailyGPXPlan.pendingDays(
                forMutationTimestamps: Set(
                    [mutation.replaced!.timestamp, mutation.committed.timestamp]
                ),
                calendar: calendar
            )
            XCTAssertEqual(pendingDays.count, 2)

            let oldFilename = DailyGPXPlan.filename(
                for: oldDate, grouping: .daily, calendar: calendar
            )
            let newFilename = DailyGPXPlan.filename(
                for: newDate, grouping: .daily, calendar: calendar
            )
            XCTAssertNotEqual(oldFilename, newFilename)
            let currentFilenameByID = [old.id: newFilename]

            // The prior generated GPX contains a stable ID; a manually added
            // point has no relationship to the moved database identity.
            let manual = point(
                at: oldDate.addingTimeInterval(-600).timeIntervalSince1970,
                latitude: 32, longitude: 122, accuracy: 10,
                source: .importedGPX
            )
            let oldFile = try GPXImporter.points(
                from: Data(GPXExporter.string(
                    points: [old, manual], name: "old", preservingPointIdentifiers: true
                ).utf8),
                preservingPointIdentifiers: true
            )
            let oldAfterRefresh = DailyGPXPlan.mergedFilePoints(
                existing: oldFile, current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID
            )
            XCTAssertEqual(oldAfterRefresh.map(\.id), [manual.id])
            let newAfterRefresh = DailyGPXPlan.mergedFilePoints(
                existing: [], current: [mutation.committed], through: newDate,
                filename: newFilename,
                currentFilenameByID: currentFilenameByID
            )
            XCTAssertEqual(newAfterRefresh.map(\.id), [old.id])
            XCTAssertEqual(newAfterRefresh[0].timestamp, newDate)

            let emptiedOldFile = DailyGPXPlan.mergedFilePoints(
                existing: [old], current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID
            )
            XCTAssertTrue(emptiedOldFile.isEmpty)

            let legacyOldFile = try GPXImporter.points(
                from: Data(GPXExporter.string(
                    points: [old, manual], name: "legacy old"
                ).utf8),
                preservingPointIdentifiers: true
            )
            XCTAssertFalse(legacyOldFile.contains(where: { $0.id == old.id }))
            let repairedLegacy = DailyGPXPlan.mergedFilePoints(
                existing: legacyOldFile, current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID,
                supersededPoints: [GPXSupersededPoint(id: old.id, payload: oldPayload)]
            )
            XCTAssertEqual(repairedLegacy.count, 1)
            XCTAssertEqual(repairedLegacy[0].latitude, manual.latitude)

            let editedStable = point(
                at: oldDate.timeIntervalSince1970,
                altitude: 99, accuracy: 80,
                id: old.id
            )
            XCTAssertEqual(DailyGPXPlan.mergedFilePoints(
                existing: [editedStable], current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID,
                supersededPoints: [GPXSupersededPoint(id: old.id, payload: oldPayload)]
            ), [editedStable], "A user-edited stable-ID point is not the journaled old payload")

            // Equal-payload duplicates, whether in the file or the journal,
            // are ambiguous and must not remove either user-visible point.
            let duplicateLegacy = try GPXImporter.points(
                from: Data(GPXExporter.string(
                    points: [old, old], name: "duplicates"
                ).utf8),
                preservingPointIdentifiers: true
            )
            XCTAssertEqual(DailyGPXPlan.mergedFilePoints(
                existing: duplicateLegacy, current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID,
                supersededPoints: [GPXSupersededPoint(id: old.id, payload: oldPayload)]
            ).count, 2)
            XCTAssertEqual(DailyGPXPlan.mergedFilePoints(
                existing: [legacyOldFile[0]], current: [], through: oldDate,
                filename: oldFilename,
                currentFilenameByID: currentFilenameByID,
                supersededPoints: [
                    GPXSupersededPoint(id: old.id, payload: oldPayload),
                    GPXSupersededPoint(id: UUID(), payload: oldPayload)
                ]
            ).count, 1)
        }
    }

    func testLegacyBBTechGeneratedGPXRetainsSourceAndAccuracyForExactRepair() throws {
        let xml = """
        <gpx version="1.1" creator="ShutterMap" xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:shuttermap="https://bbtech.studio/shuttermap/1">
          <trk><trkseg><trkpt lat="31.00000000" lon="121.00000000">
            <ele>4.00000000</ele><time>2026-09-26T23:59:55.000Z</time>
            <extensions><shuttermap:source>significantChange</shuttermap:source>
              <shuttermap:accuracy>80.00000000</shuttermap:accuracy></extensions>
          </trkpt></trkseg></trk>
        </gpx>
        """
        let parsed = try GPXImporter.points(from: Data(xml.utf8), preservingPointIdentifiers: true)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].source, .significantChange)
        XCTAssertEqual(parsed[0].horizontalAccuracy, 80)
        let expected = point(
            at: parsed[0].timestamp.timeIntervalSince1970,
            accuracy: 80, source: .significantChange
        )
        XCTAssertEqual(
            GPXExporter.semanticPointPayloads(parsed),
            GPXExporter.semanticPointPayloads([expected])
        )
    }

    func testPassiveRefinementAcrossMidnightReportsOldAndCommittedPoints() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 27
        )))
        let coarse = point(
            at: midnight.timeIntervalSince1970 - 5,
            accuracy: 80, source: .significantChange
        )
        let refined = point(
            at: midnight.timeIntervalSince1970 + 10,
            latitude: 31.00001, longitude: 121.00001,
            accuracy: 5, source: .refinedGPS
        )
        try withStore { store in
            XCTAssertNotNil(store.appendLowPowerEventMutation(coarse))
            let mutation = try XCTUnwrap(store.appendLowPowerEventMutation(refined))
            XCTAssertEqual(mutation.replaced?.id, coarse.id)
            XCTAssertEqual(mutation.replaced?.timestamp, coarse.timestamp)
            XCTAssertEqual(mutation.committed.id, coarse.id)
            XCTAssertEqual(mutation.committed.timestamp, refined.timestamp)
        }
    }

    func testSameFileRevisionUsesJournaledOldPayloadEvenWithoutAccuracyGain() throws {
        let old = point(at: 20_000, accuracy: 5, source: .timedGPS)
        let revised = point(
            at: 20_030, latitude: 31.001,
            accuracy: 5, source: .cloud, id: old.id
        )
        let filename = DailyGPXPlan.filename(
            for: old.timestamp, grouping: .daily
        )
        let payload = try XCTUnwrap(GPXExporter.semanticPointPayloads([old]).first)
        let merged = DailyGPXPlan.mergedFilePoints(
            existing: [old], current: [revised], through: revised.timestamp,
            filename: filename,
            currentFilenameByID: [old.id: filename],
            supersededPoints: [GPXSupersededPoint(id: old.id, payload: payload)]
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].id, old.id)
        XCTAssertEqual(merged[0].timestamp, revised.timestamp)
        XCTAssertEqual(merged[0].latitude, revised.latitude)
    }

    func testGPXWriteComparisonIgnoresUUIDUploadFlagAndPointOrdering() throws {
        let original = [point(at: 20_000.123456), point(at: 20_100, latitude: 32)]
        let reparsed = try GPXImporter.points(from: Data(
            GPXExporter.string(points: original, name: "Original").utf8
        ))
        XCTAssertNotEqual(reparsed[0].id, original[0].id)
        XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: reparsed, mergedPoints: Array(original.reversed())
        ))
        let samePayload = point(at: 20_000.123456, id: UUID(), needsUpload: false)
        XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: [original[0]], mergedPoints: [samePayload]
        ))
        XCTAssertTrue(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: nil, mergedPoints: original
        ))
    }

    func testGPXWriteComparisonDetectsEveryExportedFieldAndDuplicateMultiplicity() {
        let original = point(at: 20_000)
        let changes = [
            point(at: 20_001),
            point(at: 20_000, latitude: 31.001),
            point(at: 20_000, longitude: 121.001),
            point(at: 20_000, altitude: 5),
            point(at: 20_000, accuracy: 20),
            point(at: 20_000, source: .visitDeparture)
        ]
        for changed in changes {
            XCTAssertTrue(DailyGPXExportService.mergedGPXRequiresWrite(
                existingPoints: [original], mergedPoints: [changed]
            ))
        }
        XCTAssertTrue(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: [original, original], mergedPoints: [original]
        ))
        XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: [original],
            mergedPoints: [point(at: 20_000, latitude: 31.000000001)]
        ), "Changes below the actual export precision must not cause repeated rewrites")
    }

    func testGPXWriteComparisonDoesNotHideRemovalOfIneligibleExistingRows() {
        let valid = point(at: 20_000)
        let coarse = point(at: 20_060, accuracy: 3_001)
        XCTAssertTrue(DailyGPXExportService.mergedGPXRequiresWrite(
            existingPoints: [valid, coarse], mergedPoints: [valid]
        ), "A filtered legacy row must be removed from the existing file")
    }

    func testFutureImportedAndCloudPointsDoNotBlockCurrentPassiveSamples() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for source: LocationPoint.Source in [.importedGPX, .cloud] {
            try withStore { store in
                let past = point(at: now.timeIntervalSince1970 - 60, latitude: 30)
                let future = point(at: now.timeIntervalSince1970 + 86_400, source: source)
                XCTAssertTrue(store.append(past))
                XCTAssertEqual(try store.importNewPoints([future]).count, 1)
                XCTAssertEqual(store.lastPoint?.id, future.id)
                XCTAssertEqual(store.latestPoint(notAfter: now)?.id, past.id)

                let current = point(at: now.timeIntervalSince1970, source: .significantChange)
                XCTAssertTrue(PassiveLocationSamplePolicy.accepts(
                    timestamp: current.timestamp, now: now,
                    enabledAt: now.addingTimeInterval(-7_200),
                    lastPersistedAt: store.latestPoint(notAfter: now)?.timestamp
                ))
                XCTAssertTrue(store.appendLowPowerEvent(current))
                XCTAssertEqual(store.latestPoint(notAfter: now)?.id, current.id)
                XCTAssertEqual(store.lastPoint?.id, future.id, "Future history must not be deleted")
                XCTAssertFalse(PassiveLocationSamplePolicy.accepts(
                    timestamp: current.timestamp, now: now,
                    enabledAt: now.addingTimeInterval(-7_200),
                    lastPersistedAt: store.latestPoint(notAfter: now)?.timestamp
                ), "A real duplicate callback must remain filtered")
                XCTAssertFalse(store.appendLowPowerEvent(current))
                XCTAssertEqual(store.points.count, 3)
            }
        }
    }

    func testPassiveNearbyRefinementPreservesIdentityBeforeFutureHistory() throws {
        try withStore { store in
            let coarse = point(at: 20_000, accuracy: 80)
            let future = point(at: 30_000, source: .cloud)
            XCTAssertTrue(store.append(coarse))
            XCTAssertTrue(store.append(future))
            let refined = point(at: 20_060, accuracy: 20)
            XCTAssertTrue(store.appendLowPowerEvent(refined))
            XCTAssertEqual(store.points.count, 2)
            XCTAssertEqual(store.points.map(\.id), [coarse.id, future.id])
            XCTAssertEqual(store.latestPoint(notAfter: refined.timestamp)?.horizontalAccuracy, 20)
            XCTAssertFalse(store.appendLowPowerEvent(point(at: 20_120, accuracy: 22)))
            XCTAssertEqual(store.lastPoint?.id, future.id)
        }
    }

    func testClockRollbackRepairsMonitoringBoundAndRetainsDuplicateFiltering() {
        let now = Date(timeIntervalSince1970: 20_000)
        let latestPast = now.addingTimeInterval(-120)
        let priorClock = now.addingTimeInterval(3_600)
        let repaired = LowPowerMonitoringStartPolicy.resolvedStart(
            persistedStart: priorClock, isNewUserOptIn: false,
            now: now, lastPersistedAt: latestPast
        )
        XCTAssertEqual(repaired, latestPast)
        XCTAssertTrue(PassiveLocationSamplePolicy.accepts(
            timestamp: now.addingTimeInterval(-1), now: now,
            enabledAt: priorClock, lastPersistedAt: latestPast
        ))
        XCTAssertFalse(PassiveLocationSamplePolicy.accepts(
            timestamp: latestPast, now: now,
            enabledAt: priorClock, lastPersistedAt: latestPast
        ))
        XCTAssertTrue(PassiveLocationSamplePolicy.accepts(
            timestamp: now, now: now,
            enabledAt: latestPast, lastPersistedAt: priorClock
        ))
        XCTAssertEqual(LowPowerMonitoringStartPolicy.resolvedStart(
            persistedStart: nil, isNewUserOptIn: true,
            now: now, lastPersistedAt: priorClock
        ), now)
        XCTAssertEqual(LowPowerMonitoringStartPolicy.resolvedStart(
            persistedStart: nil, isNewUserOptIn: false,
            now: now, lastPersistedAt: priorClock
        ), .distantPast)
        XCTAssertFalse(PassiveLocationSamplePolicy.accepts(
            timestamp: now.addingTimeInterval(1), now: now,
            enabledAt: latestPast, lastPersistedAt: nil
        ))
        XCTAssertFalse(PassiveLocationSamplePolicy.accepts(
            timestamp: latestPast.addingTimeInterval(-1), now: now,
            enabledAt: latestPast, lastPersistedAt: nil
        ))
    }

    func testLatestNonfuturePointHandlesEmptyAndAllFutureHistory() throws {
        try withStore { store in
            let now = Date(timeIntervalSince1970: 20_000)
            XCTAssertNil(store.latestPoint(notAfter: now))
            XCTAssertTrue(store.append(point(at: 30_000)))
            XCTAssertNil(store.latestPoint(notAfter: now))
            XCTAssertEqual(store.latestPoint(notAfter: Date(timeIntervalSince1970: 30_000))?.timestamp,
                           Date(timeIntervalSince1970: 30_000))
        }
    }

    func testVendorExtensionTimeElevationAndMetadataCannotOverrideStandardPoint() throws {
        let xml = """
        <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:v="https://example.invalid/vendor"
             xmlns:own="https://lancet.studio/shuttermap/1">
          <trk><trkseg><trkpt lat="31" lon="121">
            <ele>12.5</ele><time>2026-09-04T12:00:00Z</time>
            <extensions>
              <own:accuracy>25</own:accuracy><own:source>visitArrival</own:source>
              <v:time>2026-09-05T12:00:00Z</v:time><v:ele>999</v:ele>
              <v:accuracy>149</v:accuracy><v:source>cloud</v:source>
              <time>not a standard direct child</time><ele>not a number</ele>
              <v:time>not a date</v:time><v:ele>not a number</v:ele>
            </extensions>
          </trkpt></trkseg></trk>
        </gpx>
        """
        let parsed = try GPXImporter.points(from: Data(xml.utf8))
        let actual = try XCTUnwrap(parsed.first)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(actual.timestamp, ISO8601DateFormatter().date(from: "2026-09-04T12:00:00Z"))
        XCTAssertEqual(actual.altitude, 12.5)
        XCTAssertEqual(actual.horizontalAccuracy, 25)
        XCTAssertEqual(actual.source, .visitArrival)
    }

    func testGPXNamespacesAndLegacyOwnFieldsRemainCompatible() throws {
        let namespaces = ["", "http://www.topografix.com/GPX/1/0", "http://www.topografix.com/GPX/1/1"]
        for namespace in namespaces {
            let declaration = namespace.isEmpty ? "" : " xmlns=\"\(namespace)\""
            let xml = """
            <gpx\(declaration)><wpt lat="31" lon="121">
              <time>2026-09-04T12:00:00.125Z</time><ele>8</ele>
              <extensions><accuracy>15</accuracy><source>timedGPS</source></extensions>
            </wpt></gpx>
            """
            let parsed = try GPXImporter.points(from: Data(xml.utf8))
            XCTAssertEqual(parsed.count, 1)
            XCTAssertEqual(parsed[0].horizontalAccuracy, 15)
            XCTAssertEqual(parsed[0].source, .timedGPS)
            XCTAssertEqual(parsed[0].altitude, 8)
        }
    }

    private func coordinateAttributeDocument(
        version: String,
        pointElement: String,
        coordinates: [(String, String)]
    ) -> Data {
        let namespace = "http://www.topografix.com/GPX/\(version.replacingOccurrences(of: ".", with: "/"))"
        let points = coordinates.enumerated().map { index, coordinate in
            """
            <\(pointElement) lat="\(coordinate.0)" lon="\(coordinate.1)">
              <ele>-4.125</ele><time>2026-09-04T12:00:0\(index)Z</time>
            </\(pointElement)>
            """
        }.joined(separator: "\n")
        let contents: String
        switch pointElement {
        case "trkpt": contents = "<trk><trkseg>\(points)</trkseg></trk>"
        case "rtept": contents = "<rte>\(points)</rte>"
        default: contents = points
        }
        return Data("""
        <gpx version="\(version)" creator="coordinate fixture" xmlns="\(namespace)">
          \(contents)
        </gpx>
        """.utf8)
    }

    func testGPXCoordinateAttributesAcceptSurroundingXMLWhitespaceWithoutChangingPoints() throws {
        let ordinary = [("31.125", "121.625"), ("-33.125", "-70.625"), ("0", "-0")]
        let padding = [
            (" \t\r\n", "\n\r\t "),
            ("&#x20;&#x9;&#xD;&#xA;", "&#xA;&#xD;&#x9;&#x20;")
        ]
        for version in ["1.0", "1.1"] {
            for element in ["trkpt", "rtept", "wpt"] {
                let baseline = try GPXImporter.points(from: coordinateAttributeDocument(
                    version: version, pointElement: element, coordinates: ordinary
                ))
                for (leading, trailing) in padding {
                    let mixed = [ordinary[0],
                        (leading + ordinary[1].0 + trailing, leading + ordinary[1].1 + trailing),
                        ordinary[2]]
                    let parsed = try GPXImporter.points(from: coordinateAttributeDocument(
                        version: version, pointElement: element, coordinates: mixed
                    ))
                    XCTAssertEqual(parsed.count, 3)
                    XCTAssertEqual(parsed.map(\.latitude), baseline.map(\.latitude))
                    XCTAssertEqual(parsed.map(\.longitude), baseline.map(\.longitude))
                    XCTAssertEqual(parsed.map(\.timestamp), baseline.map(\.timestamp),
                                   "Attribute whitespace must not reorder the mixed point sequence")
                    XCTAssertEqual(parsed.map(\.altitude), [-4.125, -4.125, -4.125])
                    XCTAssertEqual(parsed.map(\.source), baseline.map(\.source))
                    XCTAssertEqual(parsed.last?.longitude.sign, .minus,
                                   "Unchanged ordinary values retain signed zero")
                }
            }
        }
    }

    func testGPXCoordinateWhitespaceDoesNotRepairInvalidValuesOrPartiallyImport() throws {
        let invalidCoordinates = [
            ("31 .125", "121.625"), ("31.125", "121. 625"),
            ("31&#x9;.125", "121.625"), ("31.125", "121.&#x20;625"),
            ("&#xA0;31.125&#xA0;", "121.625"),
            ("31.125", "&#x2003;121.625&#x2003;"),
            (" 91 ", "121.625"), ("31.125", " -181 "),
            (" NaN ", "121.625"), ("31.125", " Infinity "),
            (" \t\r\n ", "121.625")
        ]
        try withStore { store in
            XCTAssertTrue(store.append(point(at: 1_725_000_000)))
            let originalHistory = store.points
            for version in ["1.0", "1.1"] {
                for element in ["trkpt", "rtept", "wpt"] {
                    for invalid in invalidCoordinates {
                        let mixed = [("31.125", "121.625"), invalid, ("-33.125", "-70.625")]
                        let data = coordinateAttributeDocument(
                            version: version, pointElement: element, coordinates: mixed
                        )
                        XCTAssertThrowsError(try store.importNewPoints(GPXImporter.points(from: data)),
                                             "\(version) \(element) \(invalid)")
                        XCTAssertEqual(store.points, originalHistory,
                                       "A malformed middle point must reject the whole file")
                    }
                }
            }
        }
    }

    func testGPX10VendorPreviewDoesNotCountAsATrackPoint() throws {
        let xml = """
        <gpx xmlns="http://www.topografix.com/GPX/1/0" xmlns:d="urn:gpx-device"
             version="1.0" creator="fixture">
          <wpt lat="31" lon="121"><time>2026-11-19T01:00:00Z</time>
            <d:preview><wpt lat="30" lon="120"><time>2026-11-18T01:00:00Z</time></wpt></d:preview>
          </wpt>
          <trk><trkseg><trkpt lat="32" lon="122"><time>2026-11-19T02:00:00Z</time></trkpt></trkseg></trk>
        </gpx>
        """
        let points = try GPXImporter.points(from: Data(xml.utf8))
        XCTAssertEqual(points.map(\.latitude), [31, 32])
        XCTAssertEqual(points.map(\.longitude), [121, 122])
        // Without the vendor namespace, misplaced GPX waypoints remain invalid.
        let malformed = xml.replacingOccurrences(of: "d:preview", with: "preview")
        XCTAssertThrowsError(try GPXImporter.points(from: Data(malformed.utf8)))
    }

    func testDefaultVendorNamespaceAndNestedFakePointsAreIgnored() throws {
        let xml = """
        <g:gpx xmlns:g="http://www.topografix.com/GPX/1/1">
          <g:rte><g:rtept lat="31" lon="121"><g:time>2026-09-04T12:00:00Z</g:time>
            <g:extensions>
              <time xmlns="https://example.invalid/vendor">invalid</time>
              <g:trkpt lat="bad" lon="bad"><g:time>invalid</g:time></g:trkpt>
              <wrapper><accuracy>invalid</accuracy><source>cloud</source></wrapper>
            </g:extensions>
          </g:rtept></g:rte>
        </g:gpx>
        """
        let parsed = try GPXImporter.points(from: Data(xml.utf8))
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].source, .importedGPX)
        XCTAssertEqual(parsed[0].horizontalAccuracy, 0)
    }

    func testExtensionTimeCannotRescueMissingOrMalformedStandardTime() {
        for standardTime in ["", "<time>invalid</time>", "<time><other>2026-09-04T12:00:00Z</other></time>"] {
            let xml = """
            <gpx xmlns:v="https://example.invalid/vendor"><trk><trkseg><trkpt lat="31" lon="121">
              \(standardTime)<extensions><v:time>2026-09-04T12:00:00Z</v:time></extensions>
            </trkpt></trkseg></trk></gpx>
            """
            XCTAssertThrowsError(try GPXImporter.points(from: Data(xml.utf8)))
        }
    }

    func testDuplicateStandardGPXFieldsRejectWholeFileAndPreserveExistingHistory() throws {
        let time = "2026-09-04T12:00:00Z"
        let duplicateFields = [
            "<time>\(time)</time><time>2026-09-05T12:00:00Z</time>",
            "<time>\(time)</time><time><![CDATA[\(time)]]></time>",
            "<ele>0</ele><ele>999</ele><time>\(time)</time>",
            "<ele>0</ele><ele><![CDATA[0]]></ele><time>\(time)</time>"
        ]
        try withStore { store in
            XCTAssertTrue(store.append(point(at: 1_725_000_000)))
            let originalHistory = store.points
            for namespace in ["", "http://www.topografix.com/GPX/1/0", "http://www.topografix.com/GPX/1/1"] {
                let declaration = namespace.isEmpty ? "" : " xmlns=\"\(namespace)\""
                for element in ["wpt", "rtept", "trkpt"] {
                    for fields in duplicateFields {
                        let malformed = "<\(element) lat=\"32\" lon=\"122\">\(fields)</\(element)>"
                        let pointXML: String
                        switch element {
                        case "rtept": pointXML = "<rte>\(malformed)</rte>"
                        case "trkpt": pointXML = "<trk><trkseg>\(malformed)</trkseg></trk>"
                        default: pointXML = malformed
                        }
                        let xml = """
                        <gpx\(declaration)>
                          <wpt lat="31" lon="121"><time>\(time)</time></wpt>
                          \(pointXML)
                        </gpx>
                        """
                        let context = "\(namespace) \(element) \(fields)"
                        XCTAssertThrowsError(try store.importNewPoints(
                            GPXImporter.points(from: Data(xml.utf8))), context)
                        XCTAssertEqual(store.points, originalHistory, context)
                    }
                }
            }
        }
    }

    func testMalformedGPXTimestampRejectsTheWholeFileAndPreservesExistingHistory() throws {
        let invalidTimes = [
            "2026-02-30T10:00:00Z", "2026-02-29T10:00:00Z",
            "1900-02-29T10:00:00Z", "2026-04-31T10:00:00Z",
            "2026-00-10T10:00:00Z", "2026-13-10T10:00:00Z",
            "2026-01-00T10:00:00Z", "0000-01-01T10:00:00Z",
            "2026-01-01T10:00:00Ztrash", "2026-01-01T10:00:00Z\ntrash",
            "2026-01-01T10:00:00+99:00", "2026-01-01T10:00:00+14:01",
            "2026-01-01T10:00:00-15:00", "2026-01-01T10:00:00+08:60",
            "2026-01-01T25:00:00Z", "2026-01-01T10:60:00Z",
            "2026-01-01T10:00:60Z", "2026-01-01T24:00:01Z",
            "2026-01-01T24:00:00.001Z", "2026-01-01T10:00:00.Z"
        ]
        try withStore { store in
            let existing = point(at: 1_725_000_000)
            XCTAssertTrue(store.append(existing))
            let originalHistory = store.points
            for time in invalidTimes {
                let xml = """
                <gpx version="1.1"><trk><trkseg>
                  <trkpt lat="31" lon="121"><time>2026-01-01T09:00:00Z</time></trkpt>
                  <trkpt lat="32" lon="122"><time>\(time)</time></trkpt>
                </trkseg></trk></gpx>
                """
                XCTAssertThrowsError(try store.importNewPoints(
                    GPXImporter.points(from: Data(xml.utf8))), time)
                XCTAssertEqual(store.points, originalHistory, time)
            }
        }
    }

    func testValidGPXTimestampsPreserveLeapDaysFractionsOffsetsAndMidnight() throws {
        let cases: [(String, String)] = [
            ("2024-02-29T10:00:00Z", "2024-02-29T10:00:00Z"),
            ("2000-02-29T10:00:00Z", "2000-02-29T10:00:00Z"),
            ("2026-01-01T10:00:00.125Z", "2026-01-01T10:00:00.125Z"),
            ("2026-01-01T10:00:00.125+05:45", "2026-01-01T04:15:00.125Z"),
            ("2026-01-01T10:00:00-03:30", "2026-01-01T13:30:00Z"),
            ("2026-01-01T10:00:00+14:00", "2025-12-31T20:00:00Z"),
            ("2026-01-01T10:00:00-14:00", "2026-01-02T00:00:00Z"),
            ("2026-12-31T24:00:00Z", "2027-01-01T00:00:00Z"),
            ("2026-12-31T24:00:00.000Z", "2027-01-01T00:00:00Z"),
            ("12345-01-01T10:00:00Z", "12345-01-01T10:00:00Z")
        ]
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for (time, expectedText) in cases {
            let expected = try XCTUnwrap(fractional.date(from: expectedText)
                ?? whole.date(from: expectedText))
            let xml = """
            <gpx><wpt lat="31" lon="121"><time>\(time)</time></wpt></gpx>
            """
            let imported = try GPXImporter.points(from: Data(xml.utf8))
            XCTAssertEqual(imported.count, 1, time)
            XCTAssertEqual(try XCTUnwrap(imported.first).timestamp.timeIntervalSince1970,
                           expected.timeIntervalSince1970, accuracy: 0.0001, time)
        }
    }

    func testStandardCDATAFieldsParseWithoutAllowingVendorCDATAOverrides() throws {
        for namespace in ["", "http://www.topografix.com/GPX/1/0", "http://www.topografix.com/GPX/1/1"] {
            let declaration = namespace.isEmpty ? "" : " xmlns=\"\(namespace)\""
            let xml = """
            <gpx\(declaration) xmlns:v="https://example.invalid/vendor"
                 xmlns:own="https://lancet.studio/shuttermap/1">
              <trk><trkseg><trkpt lat="31" lon="121">
                <time><![CDATA[2026-09-04T12:00:00Z]]></time>
                <ele>1<![CDATA[2.5]]></ele>
                <extensions>
                  <own:accuracy><![CDATA[25]]></own:accuracy>
                  <own:source><![CDATA[visitArrival]]></own:source>
                  <v:time><![CDATA[2026-09-05T12:00:00Z]]></v:time>
                  <v:ele><![CDATA[999]]></v:ele>
                  <v:accuracy><![CDATA[149]]></v:accuracy>
                  <v:source><![CDATA[cloud]]></v:source>
                  <v:time><![CDATA[invalid time]]></v:time>
                  <v:ele><![CDATA[invalid elevation]]></v:ele>
                </extensions>
              </trkpt></trkseg></trk>
            </gpx>
            """
            let parsed = try GPXImporter.points(from: Data(xml.utf8))
            let actual = try XCTUnwrap(parsed.first)
            XCTAssertEqual(parsed.count, 1)
            XCTAssertEqual(actual.timestamp, ISO8601DateFormatter().date(from: "2026-09-04T12:00:00Z"))
            XCTAssertEqual(actual.altitude, 12.5, "Mixed ordinary text and CDATA must concatenate")
            XCTAssertEqual(actual.horizontalAccuracy, 25)
            XCTAssertEqual(actual.source, .visitArrival)
        }
    }
}

extension GPXAuditRegressionTests {
    func testReconciledGPXTargetCannotBeReusedAcrossStorageDestinations() {
        let cloud = GPXReconciliationTarget(
            grouping: GPXFileGrouping.daily.rawValue,
            storageMode: LocationStorageMode.iCloudOnly.rawValue,
            accountScope: "account-a",
            storage: DailyGPXExportService.Storage.iCloudDrive.rawValue,
            directoryPath: "/cloud/GPX",
            ubiquityIdentityTokenData: Data([1])
        )
        let local = GPXReconciliationTarget(
            grouping: GPXFileGrouping.daily.rawValue,
            storageMode: LocationStorageMode.localOnly.rawValue,
            accountScope: nil,
            storage: DailyGPXExportService.Storage.localDocuments.rawValue,
            directoryPath: "/local/GPX",
            ubiquityIdentityTokenData: nil
        )
        XCTAssertNotEqual(cloud, local)
        XCTAssertFalse(cloud.matchesConfiguration(
            grouping: .daily, storageMode: .localOnly,
            accountScope: nil
        ))
        XCTAssertTrue(local.matchesConfiguration(
            grouping: .daily, storageMode: .localOnly,
            accountScope: nil
        ))
    }

    func testCleanupReadsCurrentLayoutContentsAndFailsClosedForMissingOrInvalidPoints() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-coverage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = point(at: 1_800_000_000, accuracy: 20)
        let second = point(at: 1_800_000_060, latitude: 32, accuracy: 10)
        let track = DayTrack(day: first.timestamp, points: [first, second])
        let filename = DailyGPXPlan.filename(for: first.timestamp, grouping: .daily)
        let url = directory.appendingPathComponent(filename)
        let cancellation = GPXFileInspectionCancellation()

        XCTAssertFalse(try DailyGPXExportService.selectedLayoutCoversHistory(
            tracks: [track], directory: directory, grouping: .daily,
            cancellation: cancellation
        ))
        try Data(GPXExporter.string(points: [first], name: filename).utf8)
            .write(to: url)
        XCTAssertFalse(try DailyGPXExportService.selectedLayoutCoversHistory(
            tracks: [track], directory: directory, grouping: .daily,
            cancellation: cancellation
        ))
        try Data(GPXExporter.string(points: [first, second], name: filename).utf8)
            .write(to: url)
        XCTAssertTrue(try DailyGPXExportService.selectedLayoutCoversHistory(
            tracks: [track], directory: directory, grouping: .daily,
            cancellation: cancellation
        ))
        try Data("not GPX".utf8).write(to: url)
        XCTAssertThrowsError(try DailyGPXExportService.selectedLayoutCoversHistory(
            tracks: [track], directory: directory, grouping: .daily,
            cancellation: cancellation
        ))
    }

    func testCleanupKeepsOldFileUntilItsExtraPointsExistInCurrentLayout() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-old-coverage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let databasePoint = point(at: 1_800_000_000, accuracy: 20)
        let oldOnlyPoint = point(at: 1_800_000_060, latitude: 32, accuracy: 10)
        let track = DayTrack(day: databasePoint.timestamp, points: [databasePoint])
        let selectedURL = directory.appendingPathComponent(
            DailyGPXPlan.filename(for: databasePoint.timestamp, grouping: .daily)
        )
        let oldFilename = DailyGPXPlan.filename(for: databasePoint.timestamp, grouping: .single)
        let oldURL = directory.appendingPathComponent(oldFilename)
        try Data(GPXExporter.string(points: [databasePoint], name: selectedURL.lastPathComponent).utf8)
            .write(to: selectedURL)
        let oldXML = GPXExporter.string(points: [databasePoint, oldOnlyPoint], name: oldFilename)
        try Data(oldXML.utf8).write(to: oldURL)

        let cancellation = GPXFileInspectionCancellation()
        XCTAssertNil(try DailyGPXExportService.cleanupCoverageDigests(
            tracks: [track], directory: directory, grouping: .daily,
            candidateFilenames: [oldFilename], cancellation: cancellation
        ))

        try Data(GPXExporter.string(points: [databasePoint, oldOnlyPoint], name: selectedURL.lastPathComponent).utf8)
            .write(to: selectedURL)
        let originalDigests = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
            tracks: [track], directory: directory, grouping: .daily,
            candidateFilenames: [oldFilename], cancellation: cancellation
        ))
        XCTAssertNotNil(originalDigests[oldFilename])

        try Data((oldXML + "\n").utf8).write(to: oldURL)
        let changedDigests = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
            tracks: [track], directory: directory, grouping: .daily,
            candidateFilenames: [oldFilename], cancellation: cancellation
        ))
        XCTAssertNotEqual(originalDigests[oldFilename], changedDigests[oldFilename])
    }

    func testCleanupConversionCompletesAllTwelveLayoutChangesAndIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-conversion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for selected in GPXFileGrouping.allCases {
            for old in GPXFileGrouping.allCases where old != selected {
                let directory = root.appendingPathComponent("\(old.rawValue)-\(selected.rawValue)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let databasePoint = point(at: 1_800_000_000, accuracy: 10, source: .refinedGPS)
                // An older version has the same UUID but different fields;
                // another record exists only in GPX, in a different month.
                let legacy = point(at: 1_800_000_000, latitude: 31.0001,
                                   accuracy: 30, id: databasePoint.id)
                let extra = point(at: 1_805_200_000, latitude: 32)
                let oldPoints = [databasePoint, legacy, extra, extra]
                let byOldFilename = Dictionary(grouping: oldPoints) {
                    DailyGPXPlan.filename(for: $0.timestamp, grouping: old)
                }
                var originals: [String: Data] = [:]
                for (filename, points) in byOldFilename {
                    let data = Data(GPXExporter.string(
                        points: points, name: filename, preservingPointIdentifiers: true
                    ).utf8)
                    try data.write(to: directory.appendingPathComponent(filename))
                    originals[filename] = data
                }
                let selectedURL = directory.appendingPathComponent(
                    DailyGPXPlan.filename(for: databasePoint.timestamp, grouping: selected)
                )
                try Data(GPXExporter.string(points: [databasePoint], name: selectedURL.lastPathComponent,
                                           preservingPointIdentifiers: true).utf8).write(to: selectedURL)
                let tracks = [DayTrack(day: databasePoint.timestamp, points: [databasePoint])]
                let candidates = Set(originals.keys)
                let cancellation = GPXFileInspectionCancellation()
                XCTAssertNil(try DailyGPXExportService.cleanupCoverageDigests(
                    tracks: tracks, directory: directory, grouping: selected,
                    candidateFilenames: candidates, cancellation: cancellation
                ))
                try DailyGPXExportService.completeCleanupLayout(
                    tracks: tracks, directory: directory, grouping: selected,
                    candidateFilenames: candidates, cancellation: cancellation
                )
                let digests = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
                    tracks: tracks, directory: directory, grouping: selected,
                    candidateFilenames: candidates, cancellation: cancellation
                ))
                XCTAssertEqual(Set(digests.keys), candidates)
                let selectedNames = Set(oldPoints.map {
                    DailyGPXPlan.filename(for: $0.timestamp, grouping: selected)
                })
                var converted: [String: Data] = [:]
                var convertedPoints: [LocationPoint] = []
                for filename in selectedNames {
                    let data = try Data(contentsOf: directory.appendingPathComponent(filename))
                    converted[filename] = data
                    convertedPoints += try GPXImporter.points(from: data, preservingPointIdentifiers: true)
                }
                XCTAssertEqual(GPXExporter.semanticPointPayloads(convertedPoints),
                               GPXExporter.semanticPointPayloads(oldPoints))
                XCTAssertEqual(Set(convertedPoints.map(\.id)).count, convertedPoints.count)
                try DailyGPXExportService.completeCleanupLayout(
                    tracks: tracks, directory: directory, grouping: selected,
                    candidateFilenames: candidates, cancellation: cancellation
                )
                for (filename, data) in originals.merging(converted, uniquingKeysWith: { _, new in new }) {
                    XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(filename)), data)
                }
                for filename in candidates.sorted() {
                    let deleted = try await DailyGPXExportService.coordinatedDeleteCoveredCandidate(
                        at: directory.appendingPathComponent(filename),
                        expectedDigest: try XCTUnwrap(digests[filename]),
                        directory: directory, grouping: selected, cancellation: cancellation
                    )
                    XCTAssertTrue(deleted)
                    XCTAssertFalse(FileManager.default.fileExists(
                        atPath: directory.appendingPathComponent(filename).path
                    ))
                }
                for (filename, data) in converted {
                    XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(filename)), data)
                }
            }
        }
    }

    func testCleanupConversionDoesNotMultiplyPointsAcrossOverlappingOldLayouts() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-overlap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = point(at: 1_800_000_000)
        var candidates: Set<String> = []
        for (grouping, count) in [(GPXFileGrouping.daily, 1), (.weekly, 2), (.monthly, 3)] {
            let name = DailyGPXPlan.filename(for: sample.timestamp, grouping: grouping)
            candidates.insert(name)
            try Data(GPXExporter.string(points: Array(repeating: sample, count: count), name: name).utf8)
                .write(to: directory.appendingPathComponent(name))
        }
        let cancellation = GPXFileInspectionCancellation()
        try DailyGPXExportService.completeCleanupLayout(
            tracks: [DayTrack(day: sample.timestamp, points: [sample])],
            directory: directory, grouping: .single,
            candidateFilenames: candidates, cancellation: cancellation
        )
        let selectedURL = directory.appendingPathComponent(
            DailyGPXPlan.filename(for: sample.timestamp, grouping: .single)
        )
        XCTAssertEqual(try GPXImporter.points(from: Data(contentsOf: selectedURL)).count, 3)
        XCTAssertNotNil(try DailyGPXExportService.cleanupCoverageDigests(
            tracks: [], directory: directory, grouping: .single,
            candidateFilenames: candidates, cancellation: cancellation
        ))
    }

    func testCleanupConversionPreservesOldFilesWhenSourceOrSelectedFileIsUnsafe() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-unsafe-conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = point(at: 1_800_000_000, accuracy: 30)
        let selectedURL = directory.appendingPathComponent(
            DailyGPXPlan.filename(for: sample.timestamp, grouping: .daily)
        )
        let oldName = DailyGPXPlan.filename(for: sample.timestamp, grouping: .single)
        let oldURL = directory.appendingPathComponent(oldName)
        let selectedXML = GPXExporter.string(points: [sample], name: selectedURL.lastPathComponent)
        let oldXML = GPXExporter.string(points: [sample], name: oldName)
        func coarse(_ xml: String) -> Data {
            Data(xml.replacingOccurrences(of: "30.00000000", with: "3001.00000000").utf8)
        }
        let selectedValid = Data(selectedXML.utf8)
        let oldValid = Data(oldXML.utf8)
        let broken = Data("broken GPX".utf8)
        for (selected, old) in [(selectedValid, coarse(oldXML)), (selectedValid, broken),
                                (broken, oldValid), (coarse(selectedXML), oldValid)] {
            try selected.write(to: selectedURL)
            try old.write(to: oldURL)
            XCTAssertThrowsError(try DailyGPXExportService.completeCleanupLayout(
                tracks: [], directory: directory, grouping: .daily,
                candidateFilenames: [oldName], cancellation: GPXFileInspectionCancellation()
            ))
            XCTAssertEqual(try Data(contentsOf: oldURL), old)
            XCTAssertEqual(try Data(contentsOf: selectedURL), selected)
        }
    }

    func testCleanupConversionCancellationAndDestinationChangePreventLateWrites() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-cancel-conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = point(at: 1_800_000_000)
        let selectedURL = directory.appendingPathComponent(
            DailyGPXPlan.filename(for: sample.timestamp, grouping: .daily)
        )
        let oldName = DailyGPXPlan.filename(for: sample.timestamp, grouping: .single)
        let oldURL = directory.appendingPathComponent(oldName)
        let old = Data(GPXExporter.string(points: [sample], name: oldName).utf8)
        try old.write(to: oldURL)
        for changesDestination in [false, true] {
            let cancellation = GPXFileInspectionCancellation()
            var validations = 0
            XCTAssertThrowsError(try DailyGPXExportService.completeCleanupLayout(
                tracks: [], directory: directory, grouping: .daily,
                candidateFilenames: [oldName], cancellation: cancellation,
                validateDestination: {
                    validations += 1
                    if validations == 2 {
                        if changesDestination { throw CocoaError(.fileWriteNoPermission) }
                        cancellation.cancel()
                    }
                }
            ))
            XCTAssertFalse(FileManager.default.fileExists(atPath: selectedURL.path))
            XCTAssertEqual(try Data(contentsOf: oldURL), old)
        }
    }

    func testCleanupRechecksSelectedLayoutInsideFinalDeleteCallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPX-delete-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let databasePoint = point(at: 1_800_000_000)
        let oldOnlyPoint = point(at: 1_800_000_060, latitude: 32)
        let selectedURL = directory.appendingPathComponent(
            DailyGPXPlan.filename(for: databasePoint.timestamp, grouping: .daily)
        )
        let oldFilename = DailyGPXPlan.filename(for: databasePoint.timestamp, grouping: .single)
        let oldURL = directory.appendingPathComponent(oldFilename)
        let completeSelected = Data(GPXExporter.string(
            points: [databasePoint, oldOnlyPoint], name: selectedURL.lastPathComponent
        ).utf8)
        try completeSelected.write(to: selectedURL)
        try Data(GPXExporter.string(
            points: [databasePoint, oldOnlyPoint], name: oldFilename
        ).utf8).write(to: oldURL)

        let cancellation = GPXFileInspectionCancellation()
        let digests = try XCTUnwrap(DailyGPXExportService.cleanupCoverageDigests(
            tracks: [DayTrack(day: databasePoint.timestamp, points: [databasePoint])],
            directory: directory, grouping: .daily,
            candidateFilenames: [oldFilename], cancellation: cancellation
        ))
        let expectedDigest = try XCTUnwrap(digests[oldFilename])
        func deleteAfterFinalValidation(replacingSelectedWith replacement: Data? = nil) async throws -> Bool {
            try await DailyGPXExportService.coordinatedDeleteCoveredCandidate(
                at: oldURL, expectedDigest: expectedDigest, directory: directory,
                grouping: .daily, cancellation: cancellation,
                afterPreflight: {
                    if let replacement {
                        try replacement.write(to: selectedURL, options: .atomic)
                    }
                }
            )
        }

        // The preparation check passed, but another writer removed the point
        // that exists only in the old file after coordinated preflight reads.
        let incompleteSelected = Data(GPXExporter.string(
            points: [databasePoint], name: selectedURL.lastPathComponent
        ).utf8)
        do {
            _ = try await deleteAfterFinalValidation(replacingSelectedWith: incompleteSelected)
            XCTFail("A current-layout file that lost old-only points must block deletion")
        } catch { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldURL.path))

        try completeSelected.write(to: selectedURL, options: .atomic)
        do {
            _ = try await deleteAfterFinalValidation(replacingSelectedWith: Data("not GPX".utf8))
            XCTFail("A malformed current-layout file must block deletion")
        } catch { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldURL.path))

        try completeSelected.write(to: selectedURL, options: .atomic)
        let deleted = try await deleteAfterFinalValidation()
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
    }

    func testGPXIdentityRefinementReplacesCoarsePointAtAnyDistanceWithoutLosingHistory() {
        for delta in [0.00001, 0.001] {
            let old = point(at: 1_800_000_000, accuracy: 100)
            let refined = point(at: 1_800_000_001, latitude: 31 + delta, accuracy: 5, source: .refinedGPS, id: old.id)
            let historical = point(at: 1_799_913_600, latitude: 30)
            let merged = DailyGPXPlan.mergedFilePoints(existing: [historical, old], current: [refined], through: refined.timestamp)
            XCTAssertEqual(merged, [historical, refined])
            XCTAssertEqual(DailyGPXPlan.mergedFilePoints(existing: merged, current: [old], through: refined.timestamp), merged,
                           "A stale device must not undo a precision improvement")
        }
    }

    func testGPXRepairDuplicateIdentityAndRoundTripAreIdempotent() throws {
        let old = point(at: 1_800_000_000, accuracy: 100)
        let refined = point(at: 1_800_000_000, latitude: 31.001, accuracy: 5, source: .refinedGPS, id: old.id)
        let merged = DailyGPXPlan.mergedFilePoints(existing: [old, refined], current: [old, refined], through: refined.timestamp)
        XCTAssertEqual(merged, [refined])
        let decoded = try GPXImporter.points(from: Data(GPXExporter.string(points: merged, name: "refinement", preservingPointIdentifiers: true).utf8), preservingPointIdentifiers: true)
        let repeated = DailyGPXPlan.mergedFilePoints(existing: decoded, current: [old, refined], through: refined.timestamp)
        XCTAssertEqual(repeated.count, 1)
        XCTAssertEqual(repeated[0].id, refined.id)
        XCTAssertEqual(repeated[0].horizontalAccuracy, 5)
        XCTAssertFalse(DailyGPXExportService.mergedGPXRequiresWrite(existingPoints: decoded, mergedPoints: repeated))
    }

    func testGPXUnknownAccuracyCannotReplaceKnownIdentityAndDifferentIDsStillDeduplicate() {
        let known = point(at: 1_800_000_000, accuracy: 5)
        let unknown = point(at: 1_800_000_000, latitude: 31.1, accuracy: -1, id: known.id)
        let duplicate = point(at: 1_800_000_000, accuracy: 5)
        XCTAssertEqual(DailyGPXPlan.mergedFilePoints(existing: [known], current: [unknown, duplicate], through: known.timestamp), [known])
    }

    func testArchiveMergeAndCloudCheckShareTwoSecondBoundaryAcrossEpoch() {
        for start in [-10.5, -1.5, -0.5, 0.5, 1_800_000_000.5] {
            for delta in [1.999, 2.0, 2.001] {
                let first = point(at: start), last = point(at: start + delta)
                for (existing, incoming) in [(first, last), (last, first)] {
                    let merged = DailyGPXPlan.mergedFilePoints(
                        existing: [existing], current: [incoming], through: last.timestamp
                    )
                    let filename = DailyGPXPlan.filename(for: incoming.timestamp, grouping: .single)
                    let missing = DailyGPXPlan.remoteMutationsMissingFromExistingGPX(
                        [incoming], inspectionsByFilename: [filename: .valid([existing])], grouping: .single
                    )
                    XCTAssertEqual(merged, delta <= 2 ? [existing] : [first, last])
                    XCTAssertEqual(missing, delta <= 2 ? [] : [incoming])
                }
            }
        }
    }

    func testArchiveSecondBucketsRetainUniqueRefinementForExtremeFiniteDates() {
        for time in [-TimeInterval(Int.max) * 2, TimeInterval(Int.max) * 2] {
            let coarse = point(at: time, accuracy: 100)
            let precise = point(at: time, accuracy: 5, source: .refinedGPS)
            let distant = point(at: time, latitude: 32, accuracy: 5)
            let filename = DailyGPXPlan.filename(for: coarse.timestamp, grouping: .single)
            let missing = DailyGPXPlan.remoteMutationsMissingFromExistingGPX(
                [precise, distant], inspectionsByFilename: [filename: .valid([coarse])], grouping: .single
            )
            XCTAssertEqual(missing, [precise, distant])
            let merged = DailyGPXPlan.mergedFilePoints(
                existing: [coarse], current: [precise, distant], through: coarse.timestamp
            )
            XCTAssertEqual(Set(merged.map(\.id)), [precise.id, distant.id])
        }
    }
}

final class GPXBlockingWritePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var released = false
    private var waiting = false
    var isWaitingForWriter: Bool { lock.withLock { waiting } }
    init(url: URL) { presentedItemURL = url }
    func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        let shouldWait = lock.withLock {
            waiting = true
            return !released
        }
        if shouldWait { _ = gate.wait(timeout: .now() + 10) }
        writer(nil)
    }
    func releaseWriter() {
        lock.withLock { released = true }
        gate.signal()
    }
}

private actor GPXWriteTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { released = true; continuation?.resume(); continuation = nil }
}

extension GPXAuditRegressionTests {
    func testCloudStallWatchdogRecoversWithoutWaitingForBackendCallback() async throws {
        let watchdog = ICloudProgressWatchdog()
        defer { watchdog.stop() }
        let stalled = expectation(description: "Stalled worker can be abandoned")
        let backend = GPXWriteTestGate()
        let request = Task { await backend.wait() }
        var recoveryCount = 0
        watchdog.start(generation: 1, timeout: .milliseconds(40)) {
            recoveryCount += 1
            stalled.fulfill()
        }
        await fulfillment(of: [stalled], timeout: 2)
        XCTAssertEqual(recoveryCount, 1)
        // Even after the ignored request finally returns, no second recovery
        // can cancel the replacement worker or consume another retry credit.
        await backend.open()
        await request.value
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(recoveryCount, 1)
    }

    func testCloudStallWatchdogAllowsLongDownloadThatKeepsMakingProgress() async throws {
        let watchdog = ICloudProgressWatchdog()
        defer { watchdog.stop() }
        var recovered = false
        watchdog.start(generation: 1, timeout: .milliseconds(200)) { recovered = true }
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(50))
            watchdog.recordProgress(generation: 1)
        }
        XCTAssertFalse(recovered, "Total duration must not abort a healthy paginated download")
    }

    func testOldCloudWorkerProgressCannotKeepNewStalledWorkerAlive() async throws {
        let watchdog = ICloudProgressWatchdog()
        defer { watchdog.stop() }
        let stalled = expectation(description: "Only current worker progress counts")
        watchdog.start(generation: 1, timeout: .seconds(5)) { XCTFail("Replaced timer fired") }
        watchdog.start(generation: 2, timeout: .milliseconds(60)) { stalled.fulfill() }
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(20))
            watchdog.recordProgress(generation: 1)
        }
        await fulfillment(of: [stalled], timeout: 1)
    }

    func testStoppedCloudWatchdogCannotCancelFollowingSync() async throws {
        let watchdog = ICloudProgressWatchdog()
        defer { watchdog.stop() }
        watchdog.start(generation: 1, timeout: .milliseconds(30)) { XCTFail("Stopped timer fired") }
        watchdog.stop()
        watchdog.start(generation: 2, timeout: .seconds(1)) { XCTFail("New worker cancelled too early") }
        try await Task.sleep(for: .milliseconds(100))
        watchdog.stop()
    }

    func testGPXCleanupCancellationAndChangedDestinationPreserveFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gpx")
        let original = Data("original GPX fixture".utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let stopped = GPXFileInspectionCancellation()
        stopped.cancel()
        XCTAssertThrowsError(try DailyGPXExportService.coordinatedDelete(at: url, cancellation: stopped))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertThrowsError(try DailyGPXExportService.coordinatedDelete(at: url, cancellation: .init(), validate: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(try DailyGPXExportService.coordinatedDelete(at: url, cancellation: .init()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTimedOutGPXCleanupDoesNotDeleteWhenFileProviderEventuallyReturns() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gpx")
        let original = Data("keep after timeout".utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let lane = GPXFileWorkLane()
        let gate = GPXWriteTestGate()
        let cancellation = GPXFileInspectionCancellation()
        do {
            _ = try await lane.run(until: .now.advanced(by: .milliseconds(40)), cancellation: cancellation) {
                await gate.wait()
                return try DailyGPXExportService.coordinatedDelete(at: url, cancellation: cancellation)
            }
            XCTFail("Expected deadline")
        } catch GPXFileWaitError.timedOut {}
        XCTAssertTrue(lane.isBusy)
        XCTAssertEqual(try Data(contentsOf: url), original)
        await gate.open()
        let limit = ContinuousClock.now.advanced(by: .seconds(1))
        while lane.isBusy && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(lane.isBusy)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testGPXWriteTimeoutBoundsWaitingAndBlocksLateWriteAndOverlappingRetries() async throws {
        let lane = GPXFileWorkLane()
        let gate = GPXWriteTestGate()
        let token = GPXFileInspectionCancellation()
        let start = ContinuousClock.now
        do {
            _ = try await lane.run(until: start.advanced(by: .milliseconds(40)), cancellation: token) {
                await gate.wait() // FileProvider-style operation which ignores cancellation.
                try token.checkCancellation() // Same check as the production commit boundary.
                XCTFail("Timed-out work must not reach the write")
                return true
            }
            XCTFail("Expected timeout")
        } catch GPXFileWaitError.timedOut {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertTrue(lane.isBusy, "Do not release a writer still inside FileProvider")
        for _ in 0..<20 {
            do {
                _ = try await lane.run(until: ContinuousClock.now.advanced(by: .seconds(1)), cancellation: .init()) {
                    XCTFail("Retries must not start competing writers"); return true
                }
                XCTFail("Expected busy")
            } catch GPXFileWaitError.busy {} catch { XCTFail("Unexpected error: \(error)") }
        }
        await gate.open()
        let limit = ContinuousClock.now.advanced(by: .seconds(1))
        while lane.isBusy && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(lane.isBusy)
        let result = try await lane.run(until: ContinuousClock.now.advanced(by: .seconds(1)), cancellation: .init()) { 42 }
        XCTAssertEqual(result, 42, "A completed cancellation must allow a fresh retry")
    }

    func testGPXWriteCancellationReleasesCallerAndCannotCommitLate() async throws {
        let lane = GPXFileWorkLane()
        let gate = GPXWriteTestGate()
        let token = GPXFileInspectionCancellation()
        let task = Task { @MainActor in
            try await lane.run(until: ContinuousClock.now.advanced(by: .seconds(5)), cancellation: token) {
                await gate.wait()
                try token.checkCancellation()
                XCTFail("Cancelled write must not commit")
                return true
            }
        }
        while !lane.isBusy { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        await gate.open()
    }

    func testGPXWriteFailureReleasesLaneForRetry() async throws {
        let lane = GPXFileWorkLane()
        do {
            _ = try await lane.run(until: ContinuousClock.now.advanced(by: .seconds(1)), cancellation: .init()) {
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("Expected write failure")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileWriteNoPermission.rawValue) }
        XCTAssertFalse(lane.isBusy)
        let result = try await lane.run(until: ContinuousClock.now.advanced(by: .seconds(1)), cancellation: .init()) { true }
        XCTAssertTrue(result)
    }
}

extension GPXAuditRegressionTests {
    func testInternalGPXIdentitySurvivesDiskBeforeRefinementButImportsGetNewIDs() throws {
        let old = point(at: 1_800_000_000, accuracy: 100)
        let refined = point(at: 1_800_000_001, latitude: 31.001, accuracy: 5, source: .refinedGPS, id: old.id)
        let data = Data(GPXExporter.string(points: [old], name: "own-track", preservingPointIdentifiers: true).utf8)
        let disk = try GPXImporter.points(from: data, preservingPointIdentifiers: true)
        XCTAssertEqual(disk[0].id, old.id)
        XCTAssertEqual(DailyGPXPlan.mergedFilePoints(existing: disk, current: [refined], through: refined.timestamp), [refined])
        let imported = try GPXImporter.points(from: data)
        XCTAssertNotEqual(imported[0].id, old.id, "An external import must not overwrite an existing database identity")
        XCTAssertFalse(GPXExporter.string(points: [old], name: "shared-track").contains("shuttermap:id"))
    }
}

extension GPXAuditRegressionTests {
    func testLegacyGPXRefinementKeepsBetterNearbyPointAndSchedulesRemoteRewrite() throws {
        let old = point(at: 1_800_000_000, accuracy: 100)
        let refined = point(at: 1_800_000_000, latitude: 31.00001, accuracy: 5, source: .refinedGPS, id: old.id)
        let disk = try GPXImporter.points(from: Data(GPXExporter.string(points: [old], name: "legacy").utf8))
        XCTAssertNotEqual(disk[0].id, old.id)
        let merged = DailyGPXPlan.mergedFilePoints(existing: disk, current: [refined], through: refined.timestamp)
        XCTAssertEqual(merged, [refined])
        let file = DailyGPXPlan.filename(for: old.timestamp, grouping: .single)
        XCTAssertEqual(DailyGPXPlan.remoteMutationsMissingFromExistingGPX([refined],
            inspectionsByFilename: [file: .valid(disk)], grouping: .single), [refined])
        XCTAssertTrue(DailyGPXPlan.remoteMutationsMissingFromExistingGPX([old],
            inspectionsByFilename: [file: .valid(merged)], grouping: .single).isEmpty)
    }
}

extension GPXAuditRegressionTests {
    func testFutureGPXDoesNotBlockServiceStationaryAnchorOrCadence() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await withModeJournalFixture { _, _, store, service in
            XCTAssertNil(service.stationaryCarryForwardAnchor(through: now))
            let future = self.point(
                at: now.timeIntervalSince1970 + 86_400, source: .importedGPX
            )
            let imported = try GPXImporter.points(from: Data(GPXExporter.string(
                points: [future], name: "Future history"
            ).utf8))
            XCTAssertEqual(try store.importNewPoints(imported).count, 1)
            XCTAssertNil(service.stationaryCarryForwardAnchor(through: now),
                         "Future-only history must not create a current stationary anchor")

            let current = self.point(
                at: now.timeIntervalSince1970 - 7_200,
                latitude: 32, source: .timedGPS
            )
            XCTAssertTrue(store.append(current))
            XCTAssertEqual(store.lastPoint?.timestamp, future.timestamp)
            let anchor = try XCTUnwrap(service.stationaryCarryForwardAnchor(through: now))
            XCTAssertEqual(anchor.id, current.id)
            XCTAssertTrue(DailyGPXPlan.inactivityRefreshIsDue(
                isEnabled: true, lastSavedLocation: anchor.timestamp,
                now: now, intervalSeconds: 3_600, notBefore: current.timestamp
            ))
            XCTAssertEqual(DailyGPXPlan.nextInactivityRefreshDate(
                isEnabled: true, lastSavedLocation: anchor.timestamp,
                now: now, intervalSeconds: 3_600, notBefore: current.timestamp
            ), now)

            let candidates = StationaryCarryForwardPolicy.points(
                from: anchor, through: now, intervalSeconds: 3_600,
                isEnabled: true, notBefore: current.timestamp
            )
            XCTAssertEqual(candidates.map(\.timestamp), [
                now.addingTimeInterval(-3_600), now
            ])
            let committed = store.appendStationaryIntervals(candidates)
            XCTAssertEqual(committed.map(\.timestamp), candidates.map(\.timestamp))
            XCTAssertTrue(committed.allSatisfy {
                $0.latitude == current.latitude && $0.source == .stationaryInterval
            })
            XCTAssertEqual(store.lastPoint?.timestamp, future.timestamp,
                           "The future imported point remains intact after current stationary records")
            XCTAssertEqual(service.stationaryCarryForwardAnchor(through: now)?.timestamp, now)
        }
    }

    func testHistoricalLastMillisecondExportsBeforeJournalClearsAndKeepsMidnightSeparate()
        async throws {
        let calendar = Calendar.autoupdatingCurrent
        let nextMidnight = calendar.startOfDay(for: Date())
        let previousDay = try XCTUnwrap(
            calendar.date(byAdding: .day, value: -1, to: nextMidnight)
        )
        let baseline = point(
            at: previousDay.addingTimeInterval(3_600).timeIntervalSince1970,
            source: .timedGPS
        )
        let late = point(
            at: nextMidnight.addingTimeInterval(-0.0005).timeIntervalSince1970,
            latitude: 32, source: .timedGPS
        )
        let midnight = point(
            at: nextMidnight.timeIntervalSince1970,
            latitude: 33, source: .timedGPS
        )
        XCTAssertLessThan(late.timestamp, nextMidnight)
        XCTAssertGreaterThan(late.timestamp, nextMidnight.addingTimeInterval(-0.001))

        for exportsInBackground in [false, true] {
            try await withModeJournalFixture { directory, _, store, service in
                XCTAssertTrue(store.append(baseline))
                XCTAssertTrue(service.exportPendingDatesAndCurrentDay(
                    now: baseline.timestamp.addingTimeInterval(1)
                ))
                let oldURL = self.archiveURL(in: directory, for: baseline)
                let before = try Data(contentsOf: oldURL)
                XCTAssertTrue(store.append(late))
                XCTAssertTrue(store.append(midnight))
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal())
                    .entries.contains { $0.timestamp == late.timestamp })

                let now = nextMidnight.addingTimeInterval(1)
                let succeeded: Bool
                if exportsInBackground {
                    succeeded = await service.exportPendingDatesAndCurrentDayInBackground(now: now)
                } else {
                    succeeded = service.exportPendingDatesAndCurrentDay(now: now)
                }
                XCTAssertTrue(succeeded)
                let after = try Data(contentsOf: oldURL)
                let previousDayPoints = try GPXImporter.points(
                    from: after, preservingPointIdentifiers: true
                )
                XCTAssertNotEqual(after, before)
                XCTAssertEqual(previousDayPoints.map(\.id), [baseline.id, late.id])
                let exportedLate = try XCTUnwrap(previousDayPoints.first { $0.id == late.id })
                XCTAssertLessThan(exportedLate.timestamp, nextMidnight)
                XCTAssertLessThanOrEqual(abs(exportedLate.timestamp.timeIntervalSince(late.timestamp)), 0.001)
                let currentDayPoints = try GPXImporter.points(
                    from: Data(contentsOf: self.archiveURL(in: directory, for: midnight)),
                    preservingPointIdentifiers: true
                )
                XCTAssertEqual(currentDayPoints.map(\.id), [midnight.id])
                XCTAssertEqual(currentDayPoints.first?.timestamp, nextMidnight)
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
                XCTAssertFalse(service.hasPendingGPXMutations)
            }
        }
    }

    func testContinuousPointsWriteCurrentGPXBeforeStopWithAutomaticLocationDisabled() async throws {
        for grouping in GPXFileGrouping.allCases {
            try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
                settings.automaticGPXExportEnabled = false
                settings.gpxFileGrouping = grouping
                let service = DailyGPXExportService(
                    defaults: defaults,
                    settings: settings, store: store,
                    localDirectoryOverride: directory.appendingPathComponent("GPX"),
                    hasFullAccess: { true }
                )
                let now = Date()
                var session = ContinuousRecordingCaptureState()
                _ = try XCTUnwrap(session.begin(at: now.addingTimeInterval(-5), duration: 60))
                let startedAt = try XCTUnwrap(session.startedAt)
                let first = self.point(at: now.addingTimeInterval(-4).timeIntervalSince1970,
                                       accuracy: 8, source: .timedGPS)
                XCTAssertTrue(store.appendLiveObservation(
                    first, requestedAt: startedAt, responseAt: now
                ))
                XCTAssertTrue(session.didPersist([first], at: now))
                _ = service.noteLocationMutations([first], exportImmediately: false)
                service.recordScheduledRefreshFailed(at: now)
                XCTAssertFalse(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false
                ), "Ordinary continuous callbacks still honor an earlier failed-write retry date.")
                XCTAssertTrue(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false, ignoringRetryAfter: true
                ), "A user's new continuous session must write its first fresh point despite old backoff.")
                let url = directory.appendingPathComponent("GPX")
                    .appendingPathComponent(DailyGPXPlan.filename(for: now, grouping: grouping))
                let initial = try await self.waitForGPXArchive(
                    at: url, containing: [first.id], service: service
                )
                XCTAssertEqual(initial.map(\.id), [first.id])
                let later = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                       accuracy: 8, source: .timedGPS)
                XCTAssertTrue(store.appendLiveObservation(
                    later, requestedAt: startedAt, responseAt: Date()
                ), "A genuinely later observation at the same place must remain in continuous GPX.")
                XCTAssertFalse(store.appendLiveObservation(
                    later, requestedAt: startedAt, responseAt: Date()
                ), "Redelivering the same observation must not duplicate it.")
                _ = service.noteLocationMutations([later], exportImmediately: false)
                XCTAssertTrue(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false
                ))
                let updated = try await self.waitForGPXArchive(
                    at: url, containing: [first.id, later.id], service: service
                )
                XCTAssertEqual(updated.map(\.id), [first.id, later.id])
                XCTAssertEqual(session.endDate(for: 60), startedAt.addingTimeInterval(60))
                // The next stream observation moves beyond the continuous
                // recorder's 20 m filter. A same-place sample only ~1.7 seconds
                // later would be an intentional legacy GPX merge duplicate.
                let final = self.point(at: Date().timeIntervalSince1970,
                                       latitude: later.latitude + 0.001,
                                       accuracy: 8, source: .timedGPS)
                XCTAssertGreaterThan(later.distance(to: final), 20)
                XCTAssertTrue(store.appendLiveObservation(
                    final, requestedAt: startedAt, responseAt: Date()
                ))
                _ = service.noteLocationMutations([final], exportImmediately: false)
                service.recordScheduledRefreshFailed()
                XCTAssertFalse(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false
                ))
                XCTAssertTrue(service.hasPendingGPXMutations)
                XCTAssertTrue(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false, ignoringRetryAfter: true
                ), "Stopping a session flushes its final durable point despite old backoff.")
                let completed = try await self.waitForGPXArchive(
                    at: url, containing: [first.id, later.id, final.id], service: service
                )
                XCTAssertEqual(completed.map(\.id), [first.id, later.id, final.id])
            }
        }
    }

    func testContinuousGPXRequestWaitsForOlderWriterAndExportsItsNewPoint() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let first = self.point(at: now.addingTimeInterval(-3).timeIntervalSince1970,
                                   accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(first))
            _ = service.noteLocationMutations([first], exportImmediately: false)
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: first)
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer {
                presenter.releaseWriter()
                NSFileCoordinator.removeFilePresenter(presenter)
            }
            let olderWriter = Task { @MainActor in
                await service.exportPendingDatesAndCurrentDayInBackground(now: now)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                _ = await olderWriter.value
                XCTFail("The real coordinated GPX writer did not reach its frozen snapshot.")
                return
            }
            // This point is newer than the older writer's cutoff even if the
            // original snapshot had not yet captured the store's point list.
            let later = self.point(at: Date().timeIntervalSince1970,
                                   accuracy: 8, source: .timedGPS)
            XCTAssertGreaterThan(later.timestamp, now)
            XCTAssertTrue(store.appendLiveObservation(
                later, requestedAt: first.timestamp, responseAt: Date()
            ))
            _ = service.noteLocationMutations([later], exportImmediately: false)
            XCTAssertTrue(service.scheduleImmediateMutationExport(
                requiringAutomaticSchedule: false, ignoringRetryAfter: true
            ))
            try await Task.sleep(for: .seconds(
                DailyGPXExportService.immediateMutationExportCoalescingDelay * 2 + 0.1
            ))
            XCTAssertTrue(service.hasPendingGPXMutations)
            presenter.releaseWriter()
            let olderSucceeded = await olderWriter.value
            XCTAssertTrue(olderSucceeded)
            let updated = try await self.waitForGPXArchive(
                at: url, containing: [first.id, later.id], service: service
            )
            XCTAssertEqual(updated.map(\.id), [first.id, later.id])
        }
    }

    func testContinuousFirstWriteDrainsNewerPointsDespitePriorBackoff() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let first = self.point(at: now.addingTimeInterval(-3).timeIntervalSince1970,
                                   accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(first))
            _ = service.noteLocationMutations([first], exportImmediately: false)
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: first)
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer {
                presenter.releaseWriter()
                NSFileCoordinator.removeFilePresenter(presenter)
            }
            _ = service.noteLocationMutations([first], exportImmediately: false)
            service.recordScheduledRefreshFailed(at: now)
            XCTAssertTrue(service.scheduleImmediateMutationExport(
                requiringAutomaticSchedule: false, ignoringRetryAfter: true
            ))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                XCTFail("The explicit first GPX pass did not reach its frozen snapshot.")
                return
            }
            let later = self.point(at: Date().timeIntervalSince1970,
                                   accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.appendLiveObservation(
                later, requestedAt: first.timestamp, responseAt: Date()
            ))
            _ = service.noteLocationMutations([later], exportImmediately: false)
            XCTAssertFalse(service.scheduleImmediateMutationExport(
                requiringAutomaticSchedule: false
            ), "A normal callback must not independently bypass the old retry date.")
            presenter.releaseWriter()
            let updated = try await self.waitForGPXArchive(
                at: url, containing: [first.id, later.id], service: service
            )
            XCTAssertEqual(updated.map(\.id), [first.id, later.id])
            XCTAssertFalse(service.hasPendingGPXMutations)
        }
    }

    func testExplicitContinuousGPXFlushStillRequiresPurchaseAccess() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { false }
            )
            XCTAssertFalse(service.scheduleImmediateMutationExport(
                requiringAutomaticSchedule: false, ignoringRetryAfter: true
            ))
        }
    }

    func testStoppedContinuousGPXFailureRetriesAfterRelaunchWithoutAutomaticLocation() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let destination = directory.appendingPathComponent("GPX")
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: destination, hasFullAccess: { true }
            )
            let observation = self.point(at: Date().addingTimeInterval(-1).timeIntervalSince1970,
                                         accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(observation))
            _ = service.noteLocationMutations([observation], exportImmediately: false)
            // A regular file at the GPX directory URL makes the real directory
            // preparation fail deterministically, without signed iCloud access.
            try Data("temporarily unavailable".utf8).write(to: destination)
            for _ in 0..<2 {
                let previousRetry = defaults.object(forKey: "nextGPXExportRetryDate") as? Date
                XCTAssertTrue(service.scheduleImmediateMutationExport(
                    requiringAutomaticSchedule: false, ignoringRetryAfter: true
                ))
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while ContinuousClock.now < deadline {
                    if let retry = defaults.object(forKey: "nextGPXExportRetryDate") as? Date,
                       retry != previousRetry, case .unavailable = service.status { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard case .unavailable = service.status else {
                    return XCTFail("Both the continuous session and stop flush must reach the real file failure.")
                }
                XCTAssertNotEqual(defaults.object(forKey: "nextGPXExportRetryDate") as? Date, previousRetry)
            }
            let retry = try XCTUnwrap(defaults.object(forKey: "nextGPXExportRetryDate") as? Date)
            try FileManager.default.removeItem(at: destination)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

            let reloadedStore = TrackStore(storageDirectory: directory, defaults: defaults)
            let reloaded = DailyGPXExportService(
                defaults: defaults, settings: settings, store: reloadedStore,
                localDirectoryOverride: destination, hasFullAccess: { true }
            )
            XCTAssertEqual(reloadedStore.points.map(\.id), [observation.id])
            XCTAssertTrue(reloaded.hasPendingGPXMutations)
            XCTAssertEqual(reloaded.nextScheduledExportDate, retry,
                           "A failed stop flush must retain a file-only recovery wake after relaunch.")
            XCTAssertFalse(reloaded.updateIsDue(now: retry.addingTimeInterval(-1)),
                           "Recovery must honor the failed file operation's retry date.")
            XCTAssertTrue(reloaded.updateIsDue(now: retry))
            XCTAssertTrue(reloaded.postSyncRefreshIsDue(now: retry))
            XCTAssertFalse(reloaded.timedLocationUpdateIsDue(now: retry),
                           "Retrying already captured points must not request a new GPS sample.")
            XCTAssertTrue(reloaded.refreshIfDue(now: retry))
            let written = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: observation)),
                preservingPointIdentifiers: true
            )
            XCTAssertEqual(written.map(\.id), [observation.id])
            XCTAssertFalse(reloaded.hasPendingGPXMutations)
            XCTAssertNil(reloaded.nextScheduledExportDate,
                         "Finishing the authorized export must not leave an automatic recording schedule enabled.")
            let unrequested = self.point(at: Date().timeIntervalSince1970,
                                         latitude: observation.latitude + 0.001,
                                         accuracy: 8, source: .timedGPS)
            XCTAssertTrue(reloadedStore.append(unrequested))
            _ = reloaded.noteLocationMutations([unrequested], exportImmediately: false)
            XCTAssertTrue(reloaded.hasPendingGPXMutations)
            XCTAssertNil(reloaded.nextScheduledExportDate,
                         "A completed request cannot authorize a later unrelated dirty mutation.")
            XCTAssertFalse(reloaded.updateIsDue(now: retry))
            XCTAssertFalse(reloaded.postSyncRefreshIsDue(now: retry))
        }
    }

    func testExplicitContinuousGPXRecoveryKeepsAccountAndPurchaseBoundaries() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            let accountA = self.modeJournalAccount("continuous-recovery-A")
            let accountB = self.modeJournalAccount("continuous-recovery-B")
            _ = try store.bind(toCloudAccountScope: accountA)
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let pointA = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                    accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(pointA))
            _ = service.noteLocationMutations([pointA], exportImmediately: false)
            XCTAssertNil(service.nextScheduledExportDate,
                         "A dirty point alone does not authorize exporting with automatic recording disabled.")
            service.recordScheduledRefreshFailed(at: now)
            var recoveryInvalidations = 0
            let recoveryObservation = service.objectWillChange.sink { recoveryInvalidations += 1 }
            defer { recoveryObservation.cancel() }
            XCTAssertFalse(service.scheduleImmediateMutationExport(requiringAutomaticSchedule: false),
                           "The authorized request is retained, while the file retry date still blocks dispatch.")
            XCTAssertEqual(recoveryInvalidations, 1,
                           "A request retained during backoff must invalidate the app's foreground schedule even before a writer starts.")
            let retry = try XCTUnwrap(service.nextScheduledExportDate)
            let denied = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { false }
            )
            XCTAssertNil(denied.nextScheduledExportDate)
            XCTAssertFalse(denied.updateIsDue(now: retry))
            XCTAssertFalse(denied.postSyncRefreshIsDue(now: retry))

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountB)
            let pointB = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                    latitude: 33, accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(pointB))
            _ = service.noteLocationMutations([pointB], exportImmediately: false)
            XCTAssertTrue(service.hasPendingGPXMutations)
            XCTAssertNil(service.nextScheduledExportDate,
                         "Account A's unfinished request cannot authorize an export of account B's history.")
            XCTAssertFalse(service.updateIsDue(now: retry))
            XCTAssertFalse(service.postSyncRefreshIsDue(now: retry))

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountA)
            XCTAssertEqual(store.points.map(\.id), [pointA.id])
            XCTAssertEqual(service.nextScheduledExportDate, retry)
            XCTAssertTrue(service.updateIsDue(now: retry),
                          "Returning to the owner must recover its original unfinished export.")
        }
    }

    private func waitForGPXArchive(
        at url: URL,
        containing ids: Set<UUID>,
        service: DailyGPXExportService
    ) async throws -> [LocationPoint] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: url),
               let points = try? GPXImporter.points(from: data, preservingPointIdentifiers: true),
               Set(points.map(\.id)) == ids, !service.hasPendingGPXMutations {
                return points
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("The queued real GPX export did not commit the expected points: \(url.lastPathComponent)")
        return []
    }

    private func modeJournalAccount(_ name: String) -> String {
        TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.com.example.GPXModeJournal",
            userRecordName: name
        )
    }

    private func withModeJournalFixture(
        _ body: (URL, AppSettings, TrackStore, DailyGPXExportService) async throws -> Void
    ) async throws {
        try await withModeJournalDefaultsFixture { directory, _, settings, store, service in
            try await body(directory, settings, store, service)
        }
    }

    private func withModeJournalDefaultsFixture(
        _ body: (URL, UserDefaults, AppSettings, TrackStore, DailyGPXExportService) async throws -> Void
    ) async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-GPXModeJournal-\(identifier)")
        let suiteName = "ShutterMap.GPXModeJournal.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localOnly.rawValue,
                     forKey: LocationStorageMode.defaultsKey)
        defaults.set(GPXFileGrouping.daily.rawValue, forKey: "gpxFileGrouping")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: defaults, cloud: nil,
                                   notificationCenter: NotificationCenter())
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        let service = DailyGPXExportService(
            defaults: defaults, settings: settings, store: store,
            localDirectoryOverride: directory.appendingPathComponent("GPX")
        )
        try await body(directory, defaults, settings, store, service)
    }

    private func crossDayJournalPoints() -> (old: LocationPoint, refined: LocationPoint, now: Date) {
        let midnight = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        let old = point(at: midnight.addingTimeInterval(-10).timeIntervalSince1970,
                        accuracy: 100, needsUpload: false)
        let refined = point(at: midnight.addingTimeInterval(10).timeIntervalSince1970,
                            latitude: 31.00001, accuracy: 5, source: .refinedGPS,
                            id: old.id, needsUpload: false)
        return (old, refined, midnight.addingTimeInterval(30))
    }

    private func archiveURL(in directory: URL, for point: LocationPoint) -> URL {
        directory.appendingPathComponent("GPX")
            .appendingPathComponent(DailyGPXPlan.filename(for: point.timestamp, grouping: .daily))
    }

    func testRetractedStationaryIntervalsLeaveNextDayGPXAfterRelaunch() async throws {
        for exportsInBackground in [false, true] {
            for archivePreservesIDs in [false, true] {
                try await withModeJournalDefaultsFixture { directory, defaults, settings, store, service in
                    let midnight = Calendar.autoupdatingCurrent.startOfDay(for: Date())
                    let original = self.point(at: midnight.addingTimeInterval(-3_600).timeIntervalSince1970,
                                              accuracy: 8)
                    let now = midnight.addingTimeInterval(3_601)
                    XCTAssertTrue(store.append(original))
                    let stale = StationaryCarryForwardPolicy.points(
                        from: original, through: now, intervalSeconds: 3_600, isEnabled: true)
                    XCTAssertEqual(store.appendStationaryIntervals(stale).count, 2)
                    XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
                    let staleArchive = self.archiveURL(in: directory, for: try XCTUnwrap(stale.first))
                    if !archivePreservesIDs {
                        try Data(GPXExporter.string(points: stale, name: staleArchive.lastPathComponent).utf8)
                            .write(to: staleArchive, options: .atomic)
                    }
                    XCTAssertEqual(try GPXImporter.points(from: Data(contentsOf: staleArchive)).count, 2)

                    let delayed = self.point(at: midnight.addingTimeInterval(-600).timeIntervalSince1970,
                                             latitude: original.latitude + 0.01, accuracy: 8)
                    XCTAssertTrue(store.appendLowPowerEvent(delayed))
                    XCTAssertEqual(store.points.map(\.id), [original.id, delayed.id])
                    XCTAssertEqual(Set(try XCTUnwrap(store.pendingGPXMutationJournal()).entries
                        .compactMap(\.supersededID)), Set(stale.map(\.id)))
                    let resumed = TrackStore(storageDirectory: directory, defaults: defaults)
                    let resumedService = DailyGPXExportService(
                        defaults: defaults, settings: settings, store: resumed,
                        localDirectoryOverride: directory.appendingPathComponent("GPX"))
                    let succeeded = exportsInBackground
                        ? await resumedService.exportPendingDatesAndCurrentDayInBackground(now: now)
                        : resumedService.exportPendingDatesAndCurrentDay(now: now)
                    XCTAssertTrue(succeeded)
                    XCTAssertTrue(try GPXImporter.points(from: Data(contentsOf: staleArchive)).isEmpty,
                                  "A delayed observation before midnight disproves next-day stationary estimates even though its real fix is in another GPX file.")
                    let observed = try GPXImporter.points(
                        from: Data(contentsOf: self.archiveURL(in: directory, for: delayed)),
                        preservingPointIdentifiers: true)
                    XCTAssertEqual(observed.map(\.id), [original.id, delayed.id])
                    XCTAssertTrue(try XCTUnwrap(resumed.pendingGPXMutationJournal()).entries.isEmpty)
                    XCTAssertFalse(resumedService.hasPendingGPXMutations)
                }
            }
        }
    }

    func testDeletedObservedReplacementStillRetainsItsArchivedPayload() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let account = self.modeJournalAccount("deleted-observed-replacement")
            let sample = try await self.prepareRemoteModeJournalCorrection(
                settings: settings, store: store, service: service, account: account)
            let oldURL = self.archiveURL(in: directory, for: sample.old)
            let archived = try Data(contentsOf: oldURL)
            try store.mergeRemote([], deletedRecordIDs: [sample.refined.id], accountScope: account)
            XCTAssertTrue(store.points.isEmpty)
            _ = service.exportPendingDatesAndCurrentDay(now: sample.now)
            XCTAssertEqual(try Data(contentsOf: oldURL), archived,
                           "Deleting an observed replacement preserves the existing historical GPX archive.")
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testReturningToEitherGPXDestinationReconcilesAcknowledgedReplacement() throws {
        for grouping in GPXFileGrouping.allCases {
            for correctionOccursInCloud in [true, false] {
                let identifier = UUID().uuidString
                let root = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ShutterMap-GPXDestination-\(identifier)")
                let suite = "ShutterMap.GPXDestination.\(identifier)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    try? FileManager.default.removeItem(at: root)
                }
                defaults.set(LocationStorageMode.localOnly.rawValue,
                             forKey: LocationStorageMode.defaultsKey)
                defaults.set(grouping.rawValue, forKey: "gpxFileGrouping")
                let settings = AppSettings(defaults: defaults, cloud: nil,
                                           notificationCenter: NotificationCenter())
                let store = TrackStore(storageDirectory: root, defaults: defaults)
                let localDirectory = root.appendingPathComponent("local-GPX")
                let cloudDirectory = root.appendingPathComponent("simulated-cloud-GPX")
                let local = DailyGPXExportService(defaults: defaults, settings: settings,
                                                 store: store, localDirectoryOverride: localDirectory)
                let cloud = DailyGPXExportService(defaults: defaults, settings: settings,
                                                 store: store, localDirectoryOverride: cloudDirectory)
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .autoupdatingCurrent
                calendar.firstWeekday = Calendar.autoupdatingCurrent.firstWeekday
                calendar.minimumDaysInFirstWeek = Calendar.autoupdatingCurrent.minimumDaysInFirstWeek
                let monthStart = try XCTUnwrap(calendar.date(from: DateComponents(
                    year: 2026, month: 6, day: 1
                )))
                let boundary = grouping == .weekly
                    ? try XCTUnwrap(calendar.dateInterval(of: .weekOfYear, for: monthStart)).start
                    : monthStart
                let old = point(at: boundary.addingTimeInterval(-10).timeIntervalSince1970,
                                accuracy: 100, needsUpload: false)
                let refined = point(at: boundary.addingTimeInterval(10).timeIntervalSince1970,
                                    latitude: 31.00001, accuracy: 5, source: .refinedGPS,
                                    id: old.id, needsUpload: false)
                let manual = point(at: old.timestamp.addingTimeInterval(-600).timeIntervalSince1970,
                                   latitude: 32, longitude: 122, accuracy: 10, needsUpload: false)
                if grouping != .single {
                    XCTAssertNotEqual(DailyGPXPlan.filename(for: old.timestamp, grouping: grouping),
                                      DailyGPXPlan.filename(for: refined.timestamp, grouping: grouping))
                }
                let account = modeJournalAccount("two-destinations")
                let now = refined.timestamp.addingTimeInterval(30)
                XCTAssertTrue(store.append(old))
                XCTAssertTrue(local.exportPendingDatesAndCurrentDay(now: old.timestamp))
                try store.setStorageMode(.localAndICloud)
                settings.locationStorageMode = .localAndICloud
                _ = try store.bind(toCloudAccountScope: account)
                XCTAssertTrue(cloud.exportPendingDatesAndCurrentDay(now: old.timestamp))

                // Preserve a user's unrelated archive-only point while removing
                // just the old payload that was superseded in the other target.
                let returningDirectory = correctionOccursInCloud ? localDirectory : cloudDirectory
                let oldArchive = returningDirectory.appendingPathComponent(
                    DailyGPXPlan.filename(for: old.timestamp, grouping: grouping)
                )
                // The weekly case also exercises archives from older releases
                // that did not include private point identifiers.
                try Data(GPXExporter.string(points: [old, manual], name: oldArchive.deletingPathExtension().lastPathComponent,
                                            preservingPointIdentifiers: grouping != .weekly).utf8)
                    .write(to: oldArchive, options: .atomic)
                if !correctionOccursInCloud {
                    try store.setStorageMode(.localOnly)
                    settings.locationStorageMode = .localOnly
                }
                XCTAssertTrue(store.append(refined))
                let correctingService = correctionOccursInCloud ? cloud : local
                XCTAssertTrue(correctingService.exportPendingDatesAndCurrentDay(now: now))
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
                if correctionOccursInCloud {
                    try store.setStorageMode(.localOnly)
                    settings.locationStorageMode = .localOnly
                } else {
                    try store.setStorageMode(.localAndICloud)
                    settings.locationStorageMode = .localAndICloud
                    _ = try store.bind(toCloudAccountScope: account)
                }
                // Local replacement and its journal must survive a relaunch
                // before the old destination has received the correction.
                let resumedLocalStore = correctionOccursInCloud
                    ? TrackStore(storageDirectory: root, defaults: defaults) : store
                let returningService = correctionOccursInCloud
                    ? DailyGPXExportService(defaults: defaults, settings: settings,
                                            store: resumedLocalStore,
                                            localDirectoryOverride: localDirectory)
                    : cloud
                XCTAssertTrue(returningService.exportPendingDatesAndCurrentDay(now: now))
                let oldContents = try GPXImporter.points(from: Data(contentsOf: oldArchive),
                                                        preservingPointIdentifiers: true)
                let oldPayloads = GPXExporter.semanticPointPayloads(oldContents)
                XCTAssertFalse(oldPayloads.contains(try XCTUnwrap(GPXExporter.semanticPointPayloads([old]).first)),
                               "\(grouping), correctionOccursInCloud=\(correctionOccursInCloud)")
                XCTAssertTrue(oldPayloads.contains(try XCTUnwrap(GPXExporter.semanticPointPayloads([manual]).first)))
                let newArchive = returningDirectory.appendingPathComponent(
                    DailyGPXPlan.filename(for: refined.timestamp, grouping: grouping)
                )
                let updated = try GPXImporter.points(from: Data(contentsOf: newArchive),
                                                    preservingPointIdentifiers: true)
                XCTAssertEqual(updated.filter { $0.id == old.id }.map(\.timestamp), [refined.timestamp])
                XCTAssertEqual(store.points.map(\.timestamp), [refined.timestamp])
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
            }
        }
    }

    func testInjectedGPXDirectoryKeepsCloudModeExportsAndBackgroundInspectionLocal() async throws {
        for exportsInBackground in [false, true] {
            try await withModeJournalFixture { directory, settings, store, service in
                let sample = self.point(at: 1_725_000_000, accuracy: 5, source: .timedGPS,
                                        needsUpload: false)
                XCTAssertTrue(store.append(sample))
                try store.setStorageMode(.localAndICloud)
                settings.locationStorageMode = .localAndICloud
                _ = try store.bind(toCloudAccountScope: self.modeJournalAccount("isolated-directory"))
                let now = sample.timestamp.addingTimeInterval(30)
                let succeeded: Bool
                if exportsInBackground {
                    succeeded = await service.exportPendingDatesAndCurrentDayInBackground(now: now)
                } else {
                    succeeded = service.exportPendingDatesAndCurrentDay(now: now)
                }
                XCTAssertTrue(succeeded)
                let expectedURL = self.archiveURL(in: directory, for: sample).standardizedFileURL
                XCTAssertEqual(service.lastExportURL?.standardizedFileURL, expectedURL,
                               "A signed cloud-capable test host must still use its injected directory")
                let exported = try GPXImporter.points(from: Data(contentsOf: expectedURL),
                                                      preservingPointIdentifiers: true)
                XCTAssertEqual(exported.map(\.id), [sample.id])
                XCTAssertEqual(exported.map(\.timestamp), [sample.timestamp])
                guard case .success(_, _, let storage) = service.status else {
                    XCTFail("The isolated export must report its completed destination")
                    return
                }
                XCTAssertEqual(storage, .localDocuments)
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
                let missing = try await service.remoteMutationsMissingFromExistingGPXInBackground([sample])
                XCTAssertTrue(missing.isEmpty,
                              "Background inspection must read the same injected file as either export path")
            }
        }
    }

    private func prepareRemoteModeJournalCorrection(
        settings: AppSettings,
        store: TrackStore,
        service: DailyGPXExportService,
        account: String
    ) async throws -> (old: LocationPoint, refined: LocationPoint, now: Date) {
        let sample = crossDayJournalPoints()
        XCTAssertTrue(store.append(sample.old))
        XCTAssertTrue(service.exportPendingDatesAndCurrentDay(
            now: sample.old.timestamp.addingTimeInterval(1)
        ))
        XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        try store.setStorageMode(.localAndICloud)
        settings.locationStorageMode = .localAndICloud
        _ = try store.bind(toCloudAccountScope: account)
        let applied = try await store.mergeRemoteInBackground(
            [sample.refined], accountScope: account
        )
        // CloudSync marks the applied remote version; the former day and exact
        // payload are recovered from the journal committed with the merge.
        _ = service.noteLocationMutations(applied, exportImmediately: false)
        XCTAssertEqual(store.points.map(\.timestamp), [sample.refined.timestamp])
        return sample
    }

    func testCloudToLocalModePreservesRemoteCrossDayGPXCorrection() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let account = self.modeJournalAccount("cloud-to-local")
            let sample = try await self.prepareRemoteModeJournalCorrection(
                settings: settings, store: store, service: service, account: account
            )
            let original = try XCTUnwrap(store.pendingGPXMutationJournal())
            let expectedPayload = try XCTUnwrap(GPXExporter.semanticPointPayloads([sample.old]).first)
            XCTAssertTrue(original.entries.contains {
                $0.supersededID == sample.old.id && $0.supersededPayload == expectedPayload
            })

            try store.setStorageMode(.localOnly)
            settings.locationStorageMode = .localOnly
            let migrated = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertEqual(migrated.scope, "local")
            XCTAssertTrue(migrated.entries.contains {
                $0.timestamp == sample.old.timestamp
                    && $0.supersededID == sample.old.id
                    && $0.supersededPayload == expectedPayload
            })
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            let oldURL = self.archiveURL(in: directory, for: sample.old)
            let newURL = self.archiveURL(in: directory, for: sample.refined)
            XCTAssertTrue(try GPXImporter.points(from: Data(contentsOf: oldURL),
                                               preservingPointIdentifiers: true).isEmpty)
            let updated = try GPXImporter.points(from: Data(contentsOf: newURL),
                                                preservingPointIdentifiers: true)
            XCTAssertEqual(updated.map(\.id), [sample.old.id])
            XCTAssertEqual(updated.map(\.timestamp), [sample.refined.timestamp])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testLocalToCloudStagingPreservesLegacyGPXSupersessionUntilBinding() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let sample = self.crossDayJournalPoints()
            XCTAssertTrue(store.append(sample.old))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(
                now: sample.old.timestamp.addingTimeInterval(1)
            ))
            let oldURL = self.archiveURL(in: directory, for: sample.old)
            // Existing releases generated archives without the private UUID.
            // The exact superseded payload is needed even when both days have
            // the recorder's ordinary dirty markers.
            try Data(GPXExporter.string(
                points: [sample.old], name: oldURL.deletingPathExtension().lastPathComponent
            ).utf8).write(to: oldURL)
            XCTAssertTrue(store.append(sample.refined))
            _ = service.noteLocationMutations([sample.old, sample.refined], exportImmediately: false)
            let before = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertTrue(before.entries.contains { $0.supersededID == sample.old.id })

            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            XCTAssertNil(try store.pendingGPXMutationJournal(),
                         "Unbound staging must not be exported as an account")
            let account = self.modeJournalAccount("local-to-cloud")
            _ = try store.bind(toCloudAccountScope: account)
            let bound = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertEqual(bound.scope, account)
            XCTAssertTrue(bound.entries.contains {
                $0.supersededID == sample.old.id
                    && $0.supersededPayload == GPXExporter.semanticPointPayloads([sample.old]).first
            })
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            XCTAssertTrue(try GPXImporter.points(from: Data(contentsOf: oldURL)).isEmpty)
            let updated = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: sample.refined)),
                preservingPointIdentifiers: true
            )
            XCTAssertEqual(updated.map(\.id), [sample.old.id])
            XCTAssertEqual(updated.map(\.timestamp), [sample.refined.timestamp])
        }
    }

    func testRecreatedLocalSupersessionRollsBackWithDestinationWriteFailure() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let account = self.modeJournalAccount("acknowledged-local-replacement")
            let sample = try await self.prepareRemoteModeJournalCorrection(
                settings: settings, store: store, service: service, account: account
            )
            let completed = try XCTUnwrap(store.pendingGPXMutationJournal())
            try store.acknowledgeGPXMutationJournal(
                scope: completed.scope, sequences: Set(completed.entries.map(\.sequence))
            )
            let destination = directory.appendingPathComponent("locations-local.sqlite")
            _ = try self.sqliteValue(at: destination, query: """
                CREATE TRIGGER fail_recreated_supersession BEFORE INSERT ON gpx_mutation_journal
                WHEN NEW.superseded_payload IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'isolated replacement failure'); END;
                """)
            XCTAssertThrowsError(try store.setStorageMode(.localOnly))
            XCTAssertEqual(store.storageMode, .localAndICloud)
            XCTAssertEqual(store.activeCloudAccountScope, account)
            XCTAssertEqual(store.points.map(\.timestamp), [sample.refined.timestamp])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
            let retained = try LocationPointDatabase(url: destination).loadAll()
            XCTAssertEqual(retained.map(\.timestamp), [sample.old.timestamp])

            _ = try self.sqliteValue(at: destination, query: "DROP TRIGGER fail_recreated_supersession")
            try store.setStorageMode(.localOnly)
            let retry = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertTrue(retry.entries.contains {
                $0.supersededID == sample.old.id
                    && $0.supersededPayload == GPXExporter.semanticPointPayloads([sample.old]).first
            })
        }
    }

    func testLocalDestinationWithDuplicateLegacyJSONReconcilesEveryOldPayload() async throws {
        for createsEmptySQLite in [false, true] {
            try await withModeJournalDefaultsFixture { directory, defaults, settings, store, service in
                let sample = try await self.prepareRemoteModeJournalCorrection(
                    settings: settings, store: store, service: service,
                    account: self.modeJournalAccount("duplicate-legacy-json")
                )
                let completed = try XCTUnwrap(store.pendingGPXMutationJournal())
                try store.acknowledgeGPXMutationJournal(
                    scope: completed.scope, sequences: Set(completed.entries.map(\.sequence))
                )
                let alternate = self.point(at: sample.old.timestamp.addingTimeInterval(-60).timeIntervalSince1970,
                                           latitude: 31.00002, accuracy: 90, id: sample.old.id,
                                           needsUpload: false)
                let retainedHistory = self.point(at: sample.old.timestamp.addingTimeInterval(-600).timeIntervalSince1970,
                                                 latitude: 32, longitude: 122, accuracy: 10, needsUpload: false)
                for file in try FileManager.default.contentsOfDirectory(at: directory,
                                                                         includingPropertiesForKeys: nil)
                where file.lastPathComponent.hasPrefix("locations-local.sqlite") {
                    try FileManager.default.removeItem(at: file)
                }
                if createsEmptySQLite {
                    _ = try LocationPointDatabase(url: directory.appendingPathComponent("locations-local.sqlite"))
                }
                let legacy = directory.appendingPathComponent("locations-local.json")
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let legacyData = try encoder.encode([sample.old, sample.old, alternate, retainedHistory])
                try legacyData.write(to: legacy)
                let oldArchive = self.archiveURL(in: directory, for: sample.old)
                try Data(GPXExporter.string(points: [sample.old, alternate, retainedHistory],
                    name: oldArchive.deletingPathExtension().lastPathComponent).utf8)
                    .write(to: oldArchive, options: .atomic)

                try store.setStorageMode(.localOnly)
                settings.locationStorageMode = .localOnly
                let journal = try XCTUnwrap(store.pendingGPXMutationJournal())
                let oldPayloads = Set(GPXExporter.semanticPointPayloads([sample.old, alternate]))
                XCTAssertEqual(Set(journal.entries.compactMap(\.supersededPayload)), oldPayloads)
                XCTAssertEqual(journal.entries.filter { $0.supersededID != nil }.count, 2,
                               "Duplicate legacy rows must not duplicate the durable cleanup work")
                XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
                let archiveHistory = try GPXImporter.points(from: Data(contentsOf: oldArchive))
                XCTAssertEqual(GPXExporter.semanticPointPayloads(archiveHistory),
                               GPXExporter.semanticPointPayloads([retainedHistory]))
                XCTAssertEqual(store.points.map(\.timestamp), [sample.refined.timestamp])
                XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
                let resumed = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertEqual(resumed.points.map(\.timestamp), [sample.refined.timestamp],
                               "A retained legacy backup must not repopulate the replaced local snapshot")
                XCTAssertEqual(try Data(contentsOf: legacy), legacyData)
            }
        }
    }

    func testModeJournalImportFailureRollsBackDestinationAndRetainsSourceForRetry() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let account = self.modeJournalAccount("failed-import")
            let sample = try await self.prepareRemoteModeJournalCorrection(
                settings: settings, store: store, service: service, account: account
            )
            let before = try XCTUnwrap(store.pendingGPXMutationJournal())
            let destination = directory.appendingPathComponent("locations-local.sqlite")
            _ = try self.sqliteValue(at: destination, query: """
                CREATE TRIGGER fail_gpx_mode_import BEFORE INSERT ON gpx_mutation_journal
                WHEN NEW.superseded_payload IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'isolated GPX import failure'); END;
                """)
            XCTAssertThrowsError(try store.setStorageMode(.localOnly))
            XCTAssertEqual(store.storageMode, .localAndICloud)
            XCTAssertEqual(store.activeCloudAccountScope, account)
            XCTAssertEqual(try XCTUnwrap(store.pendingGPXMutationJournal()).entries, before.entries)
            let retainedDestination = try LocationPointDatabase(url: destination).loadAll()
            XCTAssertEqual(retainedDestination.map(\.timestamp), [sample.old.timestamp],
                           "The point replacement and journal must roll back together")

            _ = try self.sqliteValue(at: destination, query: "DROP TRIGGER fail_gpx_mode_import")
            try store.setStorageMode(.localOnly)
            settings.locationStorageMode = .localOnly
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            XCTAssertTrue(try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: sample.old))
            ).isEmpty)
        }
    }

    func testFailedBindingKeepsStagingJournalExclusiveToItsClaimedAccount() async throws {
        try await withModeJournalFixture { directory, settings, store, _ in
            let sample = self.crossDayJournalPoints()
            XCTAssertTrue(store.append(sample.old))
            XCTAssertTrue(store.append(sample.refined))
            let accountA = self.modeJournalAccount("owner-A")
            let accountB = self.modeJournalAccount("owner-B")
            let destinationA = directory.appendingPathComponent("locations-\(accountA).sqlite")
            _ = try LocationPointDatabase(url: destinationA)
            _ = try self.sqliteValue(at: destinationA, query: """
                CREATE TRIGGER fail_gpx_binding BEFORE INSERT ON gpx_mutation_journal
                BEGIN SELECT RAISE(ABORT, 'isolated binding failure'); END;
                """)
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            XCTAssertThrowsError(try store.bind(toCloudAccountScope: accountA))
            XCTAssertNil(store.activeCloudAccountScope)
            XCTAssertTrue(try LocationPointDatabase(url: destinationA).loadAll().isEmpty)

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountB)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty,
                          "Account B must never consume A's claimed staging journal")
            _ = try self.sqliteValue(at: destinationA, query: "DROP TRIGGER fail_gpx_binding")
            _ = try store.bind(toCloudAccountScope: accountA)
            XCTAssertEqual(store.points.map(\.id), [sample.old.id])
            XCTAssertEqual(store.points.map(\.timestamp), [sample.refined.timestamp])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.supersededID == sample.old.id
                    && $0.supersededPayload == GPXExporter.semanticPointPayloads([sample.old]).first
            }, "Returning to A must recover the same durable supersession")
        }
    }

    func testAcknowledgedSupersessionIsNotCopiedAcrossStorageModes() async throws {
        try await withModeJournalFixture { _, settings, store, _ in
            let sample = self.crossDayJournalPoints()
            XCTAssertTrue(store.append(sample.old))
            XCTAssertTrue(store.append(sample.refined))
            let original = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertTrue(original.entries.contains { $0.supersededID == sample.old.id })
            try store.acknowledgeGPXMutationJournal(
                scope: original.scope, sequences: Set(original.entries.map(\.sequence))
            )
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            _ = try store.bind(toCloudAccountScope: self.modeJournalAccount("already-acknowledged"))
            let cloud = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertTrue(cloud.entries.allSatisfy { $0.supersededID == nil })
            try store.acknowledgeGPXMutationJournal(
                scope: cloud.scope, sequences: Set(cloud.entries.map(\.sequence))
            )
            try store.setStorageMode(.localOnly)
            settings.locationStorageMode = .localOnly
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testJournalMigrationDeduplicatesCopiesButPreservesLaterOrdinaryEventSequence() async throws {
        try await withModeJournalFixture { directory, _, _, _ in
            let database = try LocationPointDatabase(url: directory.appendingPathComponent("journal-copy.sqlite"))
            let sample = self.crossDayJournalPoints()
            let change = GPXMutationJournalChange(
                timestamp: sample.old.timestamp, supersededID: sample.old.id,
                supersededPayload: GPXExporter.semanticPointPayloads([sample.old]).first
            )
            for _ in 0..<2 {
                try database.replaceAll(
                    with: [sample.refined], gpxMutationAccountScope: "owner-A",
                    gpxMutationChanges: [change], deduplicatingGPXMutations: true
                )
            }
            let copied = try database.pendingGPXMutations(accountScope: "owner-A")
            XCTAssertEqual(copied.count, 1)
            try database.apply(
                upserting: [], deleting: [], markingUploaded: [],
                gpxMutationAccountScope: "owner-A", gpxMutationChanges: [change]
            )
            let later = try database.pendingGPXMutations(accountScope: "owner-A")
            XCTAssertEqual(later.count, 2)
            XCTAssertGreaterThan(later[1].sequence, copied[0].sequence)
            try database.acknowledgeGPXMutations(
                accountScope: "owner-A", sequences: Set(copied.map(\.sequence))
            )
            XCTAssertEqual(try database.pendingGPXMutations(accountScope: "owner-A"), [later[1]])
            try database.replaceAll(
                with: [sample.refined], gpxMutationAccountScope: "owner-B",
                gpxMutationChanges: [change], deduplicatingGPXMutations: true
            )
            XCTAssertEqual(try database.pendingGPXMutations(accountScope: "owner-B").count, 1)
            XCTAssertEqual(try database.pendingGPXMutations(accountScope: "owner-A"), [later[1]])
        }
    }

    func testRetainedSourceJournalReplayNeverRestoresSupersededGPXPayload() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let account = self.modeJournalAccount("safe-source-replay")
            let sample = try await self.prepareRemoteModeJournalCorrection(
                settings: settings, store: store, service: service, account: account
            )
            try store.setStorageMode(.localOnly)
            settings.locationStorageMode = .localOnly
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)

            // Retaining the source avoids losing work before the caller's mode
            // setting commits. Returning to that source can repeat its exact
            // cleanup, but must never recreate the former point in either file.
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            _ = try store.bind(toCloudAccountScope: account)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.supersededID == sample.old.id
            })
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            let old = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: sample.old)),
                preservingPointIdentifiers: true
            )
            let updated = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: sample.refined)),
                preservingPointIdentifiers: true
            )
            XCTAssertTrue(old.isEmpty)
            XCTAssertEqual(updated.map(\.id), [sample.old.id])
            XCTAssertEqual(updated.map(\.timestamp), [sample.refined.timestamp])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testRefinementWhileAccountIsUnboundKeepsPrivateStagingSupersession() async throws {
        try await withModeJournalFixture { directory, settings, store, service in
            let sample = self.crossDayJournalPoints()
            XCTAssertTrue(store.append(sample.old))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(
                now: sample.old.timestamp.addingTimeInterval(1)
            ))
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
            let oldURL = self.archiveURL(in: directory, for: sample.old)
            try Data(GPXExporter.string(
                points: [sample.old], name: oldURL.deletingPathExtension().lastPathComponent
            ).utf8).write(to: oldURL)
            let originalArchive = try Data(contentsOf: oldURL)

            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            XCTAssertNil(store.activeCloudAccountScope)
            XCTAssertTrue(store.append(sample.refined))
            _ = service.noteLocationMutations([sample.old, sample.refined], exportImmediately: false)
            XCTAssertNil(try store.pendingGPXMutationJournal(),
                         "Private staging journal must not imply a verified cloud owner")
            XCTAssertFalse(service.exportPendingDatesAndCurrentDay(now: sample.now))
            XCTAssertEqual(try Data(contentsOf: oldURL), originalArchive)

            _ = try store.bind(toCloudAccountScope: self.modeJournalAccount("refined-before-binding"))
            let bound = try XCTUnwrap(store.pendingGPXMutationJournal())
            XCTAssertTrue(bound.entries.contains {
                $0.supersededID == sample.old.id
                    && $0.supersededPayload == GPXExporter.semanticPointPayloads([sample.old]).first
            })
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: sample.now))
            XCTAssertTrue(try GPXImporter.points(from: Data(contentsOf: oldURL)).isEmpty)
            let updated = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: sample.refined)),
                preservingPointIdentifiers: true
            )
            XCTAssertEqual(updated.map(\.id), [sample.old.id])
            XCTAssertEqual(updated.map(\.timestamp), [sample.refined.timestamp])
        }
    }
}


extension GPXAuditRegressionTests {
    func testManualGPXWaitsForBusyFileLaneThenWritesCapturedPoint() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let lane = GPXFileWorkLane()
            XCTAssertTrue(lane.acquire())
            defer { lane.release() }
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane,
                settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let captured = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            let url = self.archiveURL(in: directory, for: captured)
            let update = Task { @MainActor in
                await service.exportManualUpdateInBackground(now: now, availabilityTimeout: 2)
            }
            defer { update.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(lane.isBusy)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertTrue(service.hasPendingGPXMutations)

            lane.release()
            let succeeded = await update.value
            XCTAssertTrue(succeeded)
            let written = try GPXImporter.points(
                from: Data(contentsOf: url), preservingPointIdentifiers: true
            )
            XCTAssertEqual(written.map(\.id), [captured.id])
            XCTAssertFalse(service.hasPendingGPXMutations)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testManualGPXBusyTimeoutReplacesOldSuccessAndPreservesCapturedPoint() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let lane = GPXFileWorkLane()
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane,
                settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let previous = self.point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(previous))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            guard case .success = service.status else {
                return XCTFail("The fixture must start with an earlier successful GPX update.")
            }
            let previousURL = self.archiveURL(in: directory, for: previous)
            let original = try Data(contentsOf: previousURL)
            let observation = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                         latitude: previous.latitude + 0.001,
                                         accuracy: 8, source: .refinedGPS)
            let mutation = try XCTUnwrap(store.appendLiveObservationMutation(
                observation, requestedAt: now.addingTimeInterval(-1), responseAt: now
            ))
            let captured = mutation.committed
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            XCTAssertTrue(lane.acquire())
            defer { lane.release() }

            let succeeded = await service.exportManualUpdateInBackground(
                now: now, availabilityTimeout: 0.05
            )
            XCTAssertFalse(succeeded)
            guard case .unavailable(let message) = service.status else {
                return XCTFail("A timed-out manual update must replace the stale success status.")
            }
            XCTAssertFalse(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertTrue(lane.isBusy, "Waiting must not release another writer's file lane.")
            XCTAssertEqual(try Data(contentsOf: previousURL), original)
            XCTAssertTrue(store.points.contains { $0.id == captured.id })
            XCTAssertTrue(service.hasPendingGPXMutations)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == captured.timestamp
            })
        }
    }

    func testCancellingManualGPXWaitDoesNotWriteAfterFileLaneBecomesAvailable() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let lane = GPXFileWorkLane()
            XCTAssertTrue(lane.acquire())
            defer { lane.release() }
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane,
                settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let captured = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            let url = self.archiveURL(in: directory, for: captured)
            var updateCompleted = false
            let update = Task { @MainActor in
                let result = await service.exportManualUpdateInBackground(
                    now: now, availabilityTimeout: 10
                )
                updateCompleted = true
                return result
            }
            defer { update.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(updateCompleted, "The caller must still be waiting for the busy lane before cancellation.")
            let cancelledAt = ContinuousClock.now
            update.cancel()
            let succeeded = await update.value
            XCTAssertFalse(succeeded)
            XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(1))
            XCTAssertTrue(lane.isBusy)

            lane.release()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                           "Cancelling the caller must not leave a later manual export queued.")
            XCTAssertTrue(store.points.contains { $0.id == captured.id })
            XCTAssertTrue(service.hasPendingGPXMutations)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == captured.timestamp
            })
        }
    }

    func testManualGPXIncompleteCloudHistoryRequestsSyncOnceAndPreservesCapturedPoint() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.iCloudOnly)
            settings.locationStorageMode = .iCloudOnly
            _ = try store.bind(toCloudAccountScope: self.modeJournalAccount("manual-incomplete-history"))
            XCTAssertFalse(store.hasCompleteHistoryForGPX)
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let captured = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            var events: [String] = []

            let succeeded = await service.performManualUpdate(didCaptureCurrentLocation: true) {
                events.append("export")
                return await service.exportManualUpdateInBackground(
                    now: now, availabilityTimeout: 0.05
                )
            } requestSync: {
                events.append("requestSync")
            }
            XCTAssertFalse(succeeded)
            XCTAssertEqual(events, ["requestSync", "export"],
                           "Incomplete cloud history needs one preparation request before waiting to export.")
            guard case .unavailable(let message) = service.status else {
                return XCTFail("Incomplete history must leave a visible failure instead of the old idle status.")
            }
            XCTAssertFalse(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(store.hasCompleteHistoryForGPX)
            XCTAssertFalse(FileManager.default.fileExists(atPath:
                self.archiveURL(in: directory, for: captured).path))
            XCTAssertTrue(store.points.contains { $0.id == captured.id })
            XCTAssertTrue(service.hasPendingGPXMutations)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == captured.timestamp
            })
        }
    }
}


extension GPXAuditRegressionTests {
    func testLocalPointDuringWriterAfterLeavingICloudDoesNotCancelSameContextExport() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            _ = try store.bind(toCloudAccountScope: self.modeJournalAccount("writer-leaving-cloud"))
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let now = Date()
            let old = self.point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                 accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(old))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: old)

            try store.setStorageMode(.localOnly)
            settings.locationStorageMode = .localOnly
            XCTAssertNil(store.activeCloudAccountScope)
            XCTAssertEqual(store.points.map(\.id), [old.id])
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer { presenter.releaseWriter(); NSFileCoordinator.removeFilePresenter(presenter) }
            let update = Task { @MainActor in await service.exportManualUpdateInBackground(now: now) }
            defer { update.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                _ = await update.value
                return XCTFail("The local writer must be blocked before its first post-transition location callback.")
            }
            let later = self.point(at: Date().timeIntervalSince1970,
                                   latitude: old.latitude + 0.001, accuracy: 8, source: .timedGPS)
            XCTAssertGreaterThan(later.timestamp, now)
            XCTAssertTrue(store.append(later))
            _ = service.noteLocationMutations([later], exportImmediately: false)
            presenter.releaseWriter()
            let succeeded = await update.value
            XCTAssertTrue(succeeded,
                          "An ordinary local point after cloud-to-local conversion must not cancel the already-local writer.")
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == later.timestamp
            }, "The frozen writer cannot acknowledge the point that arrived after its cutoff.")
            let recovered = await service.exportManualUpdateInBackground(now: Date())
            XCTAssertTrue(recovered)
            let written = try GPXImporter.points(from: Data(contentsOf: url), preservingPointIdentifiers: true)
            XCTAssertEqual(Set(written.map(\.id)), [old.id, later.id])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testAccountSwitchDuringCoordinatedGPXWritePreservesBothAccountsFilesAndJournals() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            let accountA = self.modeJournalAccount("active-writer-A")
            let accountB = self.modeJournalAccount("active-writer-B")
            _ = try store.bind(toCloudAccountScope: accountA)
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let now = Date()
            let oldA = self.point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                  accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(oldA))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: oldA)
            let originalA = try Data(contentsOf: url)
            let freshA = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                    latitude: oldA.latitude + 0.001, accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(freshA))
            _ = service.noteLocationMutations([freshA], exportImmediately: false)
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer { presenter.releaseWriter(); NSFileCoordinator.removeFilePresenter(presenter) }
            let update = Task { @MainActor in await service.exportManualUpdateInBackground(now: now) }
            defer { update.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                _ = await update.value
                return XCTFail("The actual GPX writer must be blocked after freezing account A's snapshot.")
            }

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountB)
            let pointB = self.point(at: now.addingTimeInterval(-2).timeIntervalSince1970,
                                    latitude: 33, accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(pointB))
            // A provider may reuse the same logical container path for its new
            // account. Replace the visible file while the old accessor waits.
            let originalB = Data(GPXExporter.string(
                points: [pointB], name: url.deletingPathExtension().lastPathComponent,
                preservingPointIdentifiers: true
            ).utf8)
            try originalB.write(to: url, options: .atomic)
            presenter.releaseWriter()
            let succeeded = await update.value
            XCTAssertFalse(succeeded)
            XCTAssertEqual(try Data(contentsOf: url), originalB,
                           "An old account's delayed accessor must never merge its frozen points into the new account's file.")
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == pointB.timestamp
            }, "The old writer cannot acknowledge account B's journal.")

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountA)
            XCTAssertEqual(Set(store.points.map(\.id)), [oldA.id, freshA.id])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == freshA.timestamp
            }, "Account A's failed write remains recoverable after the switch.")
            try originalA.write(to: url, options: .atomic)
            let reloadedStore = TrackStore(storageDirectory: directory, defaults: defaults)
            _ = try reloadedStore.bind(toCloudAccountScope: accountA)
            let recovered = DailyGPXExportService(
                defaults: defaults, settings: settings, store: reloadedStore,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let recoveredSuccessfully = await recovered.exportManualUpdateInBackground(now: now)
            XCTAssertTrue(recoveredSuccessfully)
            let restoredA = try GPXImporter.points(from: Data(contentsOf: url), preservingPointIdentifiers: true)
            XCTAssertEqual(Set(restoredA.map(\.id)), [oldA.id, freshA.id])
            XCTAssertTrue(try XCTUnwrap(reloadedStore.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testAccountSwitchBeforeDestinationResolutionDoesNotExportNewAccountsPendingPoints() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            let accountA = self.modeJournalAccount("resolving-writer-A")
            let accountB = self.modeJournalAccount("resolving-writer-B")
            _ = try store.bind(toCloudAccountScope: accountA)
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let now = Date()
            let pointA = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                    accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(pointA))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: pointA)
            let oldB = self.point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                  latitude: 33, accuracy: 8, source: .timedGPS)
            let freshB = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                    latitude: 33.001, accuracy: 8, source: .timedGPS)
            let originalB = Data(GPXExporter.string(
                points: [oldB], name: url.deletingPathExtension().lastPathComponent,
                preservingPointIdentifiers: true
            ).utf8)
            var switched = false
            var switchError: Error?
            let observation = service.$status.dropFirst().sink { status in
                guard case .exporting = status, !switched else { return }
                switched = true
                do {
                    // This real published boundary runs after journal A was
                    // frozen and immediately before destination resolution.
                    store.suspendCloudAccountBinding()
                    _ = try store.bind(toCloudAccountScope: accountB)
                    XCTAssertTrue(store.append(oldB))
                    XCTAssertTrue(store.append(freshB))
                    try originalB.write(to: url, options: .atomic)
                } catch { switchError = error }
            }
            defer { observation.cancel() }
            let succeeded = await service.exportManualUpdateInBackground(now: now)
            XCTAssertTrue(switched)
            XCTAssertNil(switchError)
            XCTAssertFalse(succeeded)
            XCTAssertEqual(try Data(contentsOf: url), originalB,
                           "Account A's action cannot flush account B merely because the binding changed before resolution finished.")
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == freshB.timestamp
            })
        }
    }

    func testCancellingActualGPXWriterPreservesJournalUntilRelaunchedWriterCommits() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            let lane = GPXFileWorkLane()
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane, settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let now = Date()
            let old = self.point(at: now.addingTimeInterval(-120).timeIntervalSince1970,
                                 accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(old))
            XCTAssertTrue(service.exportPendingDatesAndCurrentDay(now: now))
            let url = self.archiveURL(in: directory, for: old)
            let original = try Data(contentsOf: url)
            let fresh = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                   latitude: old.latitude + 0.001, accuracy: 8, source: .timedGPS)
            XCTAssertTrue(store.append(fresh))
            _ = service.noteLocationMutations([fresh], exportImmediately: false)
            let presenter = GPXBlockingWritePresenter(url: url)
            NSFileCoordinator.addFilePresenter(presenter)
            defer { presenter.releaseWriter(); NSFileCoordinator.removeFilePresenter(presenter) }
            let update = Task { @MainActor in await service.exportManualUpdateInBackground(now: now) }
            defer { update.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !presenter.isWaitingForWriter, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard presenter.isWaitingForWriter else {
                presenter.releaseWriter()
                _ = await update.value
                return XCTFail("Cancellation must reach the real coordinated writer rather than only its queue.")
            }
            update.cancel()
            let succeeded = await update.value
            XCTAssertFalse(succeeded)
            presenter.releaseWriter()
            let releaseDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while lane.isBusy, ContinuousClock.now < releaseDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(lane.isBusy)
            XCTAssertEqual(try Data(contentsOf: url), original,
                           "A cancelled accessor released later must not perform a late write.")
            let reloadedStore = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(Set(reloadedStore.points.map(\.id)), [old.id, fresh.id])
            XCTAssertTrue(try XCTUnwrap(reloadedStore.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == fresh.timestamp
            })
            let recovered = DailyGPXExportService(
                defaults: defaults, settings: settings, store: reloadedStore,
                localDirectoryOverride: directory.appendingPathComponent("GPX"), hasFullAccess: { true }
            )
            let recoveredSuccessfully = await recovered.exportManualUpdateInBackground(now: now)
            XCTAssertTrue(recoveredSuccessfully)
            let written = try GPXImporter.points(from: Data(contentsOf: url), preservingPointIdentifiers: true)
            XCTAssertEqual(Set(written.map(\.id)), [old.id, fresh.id])
            XCTAssertTrue(try XCTUnwrap(reloadedStore.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }

    func testManualGPXWaitingAcrossAccountSwitchDoesNotExportAnotherAccountsHistory() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            let accountA = self.modeJournalAccount("manual-wait-owner-A")
            let accountB = self.modeJournalAccount("manual-wait-owner-B")
            _ = try store.bind(toCloudAccountScope: accountA)
            let lane = GPXFileWorkLane()
            XCTAssertTrue(lane.acquire())
            defer { lane.release() }
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane,
                settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let captured = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            var updateCompleted = false
            let update = Task { @MainActor in
                let result = await service.exportManualUpdateInBackground(
                    now: now, availabilityTimeout: 2
                )
                updateCompleted = true
                return result
            }
            defer { update.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(updateCompleted)

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountB)
            let otherAccountsHistory = self.point(
                at: now.addingTimeInterval(-120).timeIntervalSince1970,
                latitude: 33, accuracy: 8, source: .refinedGPS, needsUpload: false
            )
            XCTAssertTrue(store.append(otherAccountsHistory))
            XCTAssertEqual(store.points.map(\.id), [otherAccountsHistory.id])
            lane.release()
            let succeeded = await update.value
            XCTAssertFalse(succeeded,
                           "A capture from account A must not report success by exporting account B's old points.")
            guard case .unavailable(let message) = service.status else {
                return XCTFail("Changing the bound account during a manual wait must be visible.")
            }
            XCTAssertFalse(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath:
                self.archiveURL(in: directory, for: otherAccountsHistory).path))

            store.suspendCloudAccountBinding()
            _ = try store.bind(toCloudAccountScope: accountA)
            XCTAssertEqual(store.points.map(\.id), [captured.id])
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.timestamp == captured.timestamp
            }, "The original capture must remain durable in account A for a later explicit retry.")
        }
    }

    func testManualGPXWaitingForFirstAccountBindingExportsOriginalStagedCapture() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            settings.automaticGPXExportEnabled = false
            try store.setStorageMode(.localAndICloud)
            settings.locationStorageMode = .localAndICloud
            XCTAssertNil(store.activeCloudAccountScope)
            let lane = GPXFileWorkLane()
            XCTAssertTrue(lane.acquire())
            defer { lane.release() }
            let service = DailyGPXExportService(
                defaults: defaults, backgroundWriteLane: lane,
                settings: settings, store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX"),
                hasFullAccess: { true }
            )
            let now = Date()
            let captured = self.point(at: now.addingTimeInterval(-1).timeIntervalSince1970,
                                      accuracy: 8, source: .refinedGPS)
            XCTAssertTrue(store.append(captured))
            _ = service.noteLocationMutations([captured], exportImmediately: false)
            var updateCompleted = false
            let update = Task { @MainActor in
                let result = await service.exportManualUpdateInBackground(
                    now: now, availabilityTimeout: 2
                )
                updateCompleted = true
                return result
            }
            defer { update.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(updateCompleted)
            let account = self.modeJournalAccount("manual-first-binding")
            _ = try store.bind(toCloudAccountScope: account)
            XCTAssertTrue(store.points.contains { $0.id == captured.id })
            lane.release()

            let succeeded = await update.value
            XCTAssertTrue(succeeded,
                          "The first verified account binding may claim and export the same staged capture.")
            let written = try GPXImporter.points(
                from: Data(contentsOf: self.archiveURL(in: directory, for: captured)),
                preservingPointIdentifiers: true
            )
            XCTAssertEqual(written.map(\.id), [captured.id])
            XCTAssertEqual(store.activeCloudAccountScope, account)
            XCTAssertFalse(service.hasPendingGPXMutations)
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.isEmpty)
        }
    }
}

extension GPXAuditRegressionTests {
    func testForegroundGPXLoopObservesEarlierFileRetryWhileWaitingForLongInterval() async throws {
        try await withScheduledCaptureFixture(intervalSeconds: 12 * 3600) { _, _, _, store, service in
            let calendar = Calendar.autoupdatingCurrent
            let previousDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: Date()))
            let startedAt = try XCTUnwrap(calendar.date(
                bySettingHour: 8, minute: 0, second: 0, of: previousDay
            ))
            let failedAt = startedAt.addingTimeInterval(3600)
            let retryAt = failedAt.addingTimeInterval(15 * 60)
            service.recordScheduledRefreshCompleted(at: startedAt)
            service.recordScheduledLocationCaptureSucceeded(at: startedAt)
            XCTAssertEqual(service.nextScheduledExportDate(now: startedAt),
                           startedAt.addingTimeInterval(12 * 3600))

            var clock = startedAt
            var failureWasIntroduced = false
            var firstRetryAt: Date?
            var waits = 0
            await ForegroundGPXRefreshLoop.run(
                canRefresh: { firstRetryAt == nil && waits < 800 },
                nextScheduledDate: { service.nextScheduledExportDate(now: clock) },
                now: { clock },
                wait: { delay in
                    waits += 1
                    let wakeAt = clock.addingTimeInterval(delay)
                    // A separate manual/immediate writer fails while the app's
                    // existing foreground worker is asleep. No scene, setting
                    // or schedule-availability change restarts that worker.
                    if !failureWasIntroduced, failedAt <= wakeAt {
                        clock = failedAt
                        let captured = self.point(at: failedAt.timeIntervalSince1970, source: .refinedGPS)
                        XCTAssertTrue(store.append(captured))
                        _ = service.noteLocationMutations([captured], exportImmediately: false)
                        service.recordScheduledRefreshFailed(at: failedAt)
                        failureWasIntroduced = true
                        XCTAssertEqual(service.nextScheduledExportDate(now: clock), retryAt)
                    }
                    clock = wakeAt
                },
                refresh: { _ in
                    if failureWasIntroduced, service.updateIsDue(now: clock) {
                        firstRetryAt = clock
                    }
                }
            )

            let observedRetry = try XCTUnwrap(firstRetryAt)
            XCTAssertGreaterThanOrEqual(observedRetry, retryAt,
                                       "A file retry must retain its fifteen-minute backoff.")
            XCTAssertLessThanOrEqual(observedRetry.timeIntervalSince(retryAt), 60,
                                     "The foreground worker must observe the earlier retry instead of sleeping until the original twelve-hour deadline.")
        }
    }

    func testForegroundGPXLoopWithoutScheduleDoesNotRefreshOrWait() async {
        var refreshes = 0
        var waits = 0
        await ForegroundGPXRefreshLoop.run(
            canRefresh: { true },
            nextScheduledDate: { nil },
            wait: { _ in waits += 1 },
            refresh: { _ in refreshes += 1 }
        )
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(waits, 0)
    }

    func testForegroundGPXLoopCancelledDuringWaitDoesNotRefreshAgain() async {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = startedAt
        var refreshes = 0
        var waits = 0
        let worker = Task { @MainActor in
            await ForegroundGPXRefreshLoop.run(
                canRefresh: { true },
                nextScheduledDate: { startedAt.addingTimeInterval(12 * 3600) },
                now: { clock },
                wait: { delay in
                    waits += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    clock = clock.addingTimeInterval(delay)
                },
                refresh: { _ in refreshes += 1 }
            )
        }
        await worker.value
        XCTAssertTrue(worker.isCancelled)
        XCTAssertEqual(refreshes, 1,
                       "Cancelling a waiting foreground worker must prevent another capture or export request.")
        XCTAssertEqual(waits, 1)
    }

    func testMissingMergedMonthlyGPXRestoresFullHistoryOnIncrementalExport() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let gpxDirectory = directory.appendingPathComponent("GPX", isDirectory: true)
            let service = DailyGPXExportService(
                defaults: defaults,
                settings: settings,
                store: store,
                localDirectoryOverride: gpxDirectory,
                hasFullAccess: { true }
            )
            settings.gpxFileGrouping = .monthly
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = Calendar.autoupdatingCurrent.timeZone
            let now = Date()
            let comps = calendar.dateComponents([.year, .month], from: now)
            let monthStart = try XCTUnwrap(calendar.date(from: comps))
            // Pick 3 distinct days inside the same past calendar month so every
            // point is strictly <= now and belongs to the same monthly GPX file.
            let targetMonthStart = try XCTUnwrap(calendar.date(byAdding: .month, value: -1, to: monthStart))
            let day1 = targetMonthStart.addingTimeInterval(3600)
            let day2 = targetMonthStart.addingTimeInterval(86_400 + 3600)
            let day3 = targetMonthStart.addingTimeInterval(2 * 86_400 + 3600)

            let p1 = self.point(at: day1.timeIntervalSince1970, source: .importedGPX, needsUpload: false)
            let p2 = self.point(at: day2.timeIntervalSince1970, source: .importedGPX, needsUpload: false)
            XCTAssertTrue(store.append(p1))
            XCTAssertTrue(store.append(p2))
            let initialExport = await service.exportPendingDatesAndCurrentDayInBackground(now: now, advancesSchedule: false)
            XCTAssertTrue(initialExport)

            let monthlyURL = gpxDirectory.appendingPathComponent(
                DailyGPXPlan.filename(for: day1, grouping: .monthly)
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: monthlyURL.path))
            try FileManager.default.removeItem(at: monthlyURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: monthlyURL.path))

            // Add a new point in the same month and run an incremental export
            // (reconcilesMissingFiles: false via scheduleImmediateMutationExport).
            let p3 = self.point(at: day3.timeIntervalSince1970, source: .importedGPX, needsUpload: false)
            XCTAssertTrue(store.append(p3))
            _ = service.noteLocationMutations([p3], exportImmediately: false)
            XCTAssertTrue(service.scheduleImmediateMutationExport(requiringAutomaticSchedule: false))
            let restored = try await self.waitForGPXArchive(
                at: monthlyURL,
                containing: [p1.id, p2.id, p3.id],
                service: service
            )
            XCTAssertEqual(Set(restored.map(\.id)), Set([p1.id, p2.id, p3.id]),
                           "Incremental export into a missing merged archive must rebuild all due historical days")
        }
    }

    func testFutureDatedLocationDoesNotBlockReconciledTargetOrUnusedGPXCleanup() async throws {
        try await withModeJournalDefaultsFixture { directory, defaults, settings, store, _ in
            let gpxDirectory = directory.appendingPathComponent("GPX", isDirectory: true)
            let service = DailyGPXExportService(
                defaults: defaults,
                settings: settings,
                store: store,
                localDirectoryOverride: gpxDirectory,
                hasFullAccess: { true }
            )
            let now = Date()
            let past = self.point(at: now.addingTimeInterval(-3_600).timeIntervalSince1970,
                                  source: .importedGPX, needsUpload: false)
            let future = self.point(at: now.addingTimeInterval(2 * 86_400).timeIntervalSince1970,
                                    source: .importedGPX, needsUpload: false)
            XCTAssertTrue(store.append(past))
            XCTAssertTrue(store.append(future))
            _ = service.noteLocationMutations([past, future], exportImmediately: false)

            // Export daily layout first, then switch to monthly so the daily
            // file becomes an unused generated cleanup candidate.
            let dailyExported = await service.exportPendingDatesAndCurrentDayInBackground(now: now, advancesSchedule: false)
            XCTAssertTrue(dailyExported)
            let dailyURL = gpxDirectory.appendingPathComponent(
                DailyGPXPlan.filename(for: past.timestamp, grouping: .daily)
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: dailyURL.path))

            settings.gpxFileGrouping = .monthly
            let monthlyExported = await service.exportPendingDatesAndCurrentDayInBackground(now: now, advancesSchedule: false)
            XCTAssertTrue(monthlyExported)
            let plan = try await service.prepareUnusedGeneratedGPXFiles(now: now)
            XCTAssertEqual(plan?.filenames, [dailyURL.lastPathComponent],
                           "Future-dated mutations must not block reconciledTarget or old GPX cleanup")
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: gpxDirectory.appendingPathComponent(
                    DailyGPXPlan.filename(for: future.timestamp, grouping: .daily)
                ).path
            ))
        }
    }

    func testUnboundLocalAndICloudRejectsModeSwitchWhenHistoryExistsOnDiskButAllowsEmptyStore() async throws {
        // 1. Existing scoped cloud history on disk must block unbound switch to localOnly / iCloudOnly.
        try await withModeJournalDefaultsFixture { directory, defaults, _, store, _ in
            let account = self.modeJournalAccount("unbound-switch-guard")
            let savedCloudPoint = self.point(at: 1_750_000_000, latitude: 31.2, longitude: 121.4,
                                             accuracy: 8, source: .timedGPS, needsUpload: false)
            let savedLocalPoint = self.point(at: 1_749_990_000, latitude: 30.1, longitude: 120.2,
                                             accuracy: 10, source: .timedGPS, needsUpload: false)
            XCTAssertTrue(store.append(savedLocalPoint))
            try store.setStorageMode(.localAndICloud)
            _ = try store.bind(toCloudAccountScope: account)
            try store.mergeRemote([savedCloudPoint], accountScope: account)
            defaults.set(LocationStorageMode.localAndICloud.rawValue,
                         forKey: LocationStorageMode.defaultsKey)

            // Simulate cold launch in .localAndICloud before CloudKit binds.
            let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(relaunched.storageMode, .localAndICloud)
            XCTAssertNil(relaunched.activeCloudAccountScope)
            XCTAssertTrue(relaunched.points.isEmpty)
            XCTAssertTrue(relaunched.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))
            XCTAssertTrue(relaunched.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .iCloudOnly))

            XCTAssertThrowsError(try relaunched.setStorageMode(.localOnly))
            XCTAssertEqual(relaunched.storageMode, .localAndICloud)
            XCTAssertThrowsError(try relaunched.setStorageMode(.iCloudOnly))
            XCTAssertEqual(relaunched.storageMode, .localAndICloud)

            // Both locations-local.sqlite and locations-<scope>.sqlite must stay completely intact.
            let localDB = try LocationPointDatabase(
                url: directory.appendingPathComponent("locations-local.sqlite")
            )
            XCTAssertEqual(try localDB.loadAll().map(\.id), [savedLocalPoint.id])
            let scopedDB = try LocationPointDatabase(
                url: directory.appendingPathComponent("locations-\(account).sqlite")
            )
            XCTAssertEqual(try scopedDB.loadAll().map(\.id), [savedLocalPoint.id, savedCloudPoint.id])

            // Binding to an empty cloud account must refuse overwriting a non-empty local store.
            let emptyAccount = self.modeJournalAccount("empty-account-must-not-wipe-local")
            _ = try relaunched.bind(toCloudAccountScope: emptyAccount)
            XCTAssertTrue(relaunched.points.isEmpty)
            XCTAssertThrowsError(try relaunched.setStorageMode(.localOnly))
            XCTAssertEqual(relaunched.storageMode, .localAndICloud)
            XCTAssertEqual(try localDB.loadAll().map(\.id), [savedLocalPoint.id],
                           "An empty cloud account snapshot must never wipe non-empty locations-local.sqlite")

            // After binding to the account with actual history, switching migrates cleanly.
            _ = try relaunched.bind(toCloudAccountScope: account)
            XCTAssertNoThrow(try relaunched.setStorageMode(.localOnly))
            XCTAssertEqual(relaunched.storageMode, .localOnly)
            XCTAssertEqual(relaunched.points.map(\.id), [savedLocalPoint.id, savedCloudPoint.id])
        }

        // 2. Brand-new user with zero persisted history on disk can still switch offline,
        // and a retained v1 locations.json backup once a cloud scope is already known does not block offline switch.
        let freshDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-FreshUnboundSwitch-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.FreshUnboundSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue,
                     forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: freshDir)
        }
        try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
        let freshStore = TrackStore(storageDirectory: freshDir, defaults: defaults)
        XCTAssertNil(freshStore.activeCloudAccountScope)
        XCTAssertFalse(freshStore.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))
        XCTAssertNoThrow(try freshStore.setStorageMode(.localOnly))
        XCTAssertEqual(freshStore.storageMode, .localOnly)

        // With a previously known cloud account scope and only a retained legacy v1 locations.json,
        // switching offline must NOT be blocked by the inactive legacy backup.
        let legacyBackupDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-LegacyBackupSwitch-\(UUID().uuidString)", isDirectory: true)
        let legacySuite = "ShutterMap.LegacyBackupSwitch.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        legacyDefaults.set(LocationStorageMode.localAndICloud.rawValue,
                           forKey: LocationStorageMode.defaultsKey)
        legacyDefaults.set(self.modeJournalAccount("prior-known-scope"),
                           forKey: "trackStoreActiveCloudAccountScope")
        defer {
            legacyDefaults.removePersistentDomain(forName: legacySuite)
            try? FileManager.default.removeItem(at: legacyBackupDir)
        }
        try FileManager.default.createDirectory(at: legacyBackupDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacyPoint = self.point(at: 1_740_000_000, latitude: 31.0, longitude: 121.0,
                                     accuracy: 10, source: .timedGPS, needsUpload: false)
        try encoder.encode([legacyPoint]).write(
            to: legacyBackupDir.appendingPathComponent("locations.json"),
            options: .atomic
        )
        let retainedBackupStore = TrackStore(storageDirectory: legacyBackupDir, defaults: legacyDefaults)
        XCTAssertFalse(retainedBackupStore.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly),
                       "Retained v1 locations.json must not block offline switching once lastKnownCloudAccountScope is set")
        XCTAssertNoThrow(try retainedBackupStore.setStorageMode(.localOnly))

        // Verify read-only probe does not create WAL/SHM sidecars or mutate an existing WAL-mode SQLite file.
        let probeURL = legacyBackupDir.appendingPathComponent("probe-readonly.sqlite")
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(probeURL.path, &rawDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, "PRAGMA journal_mode=WAL; CREATE TABLE location_points (id TEXT PRIMARY KEY); INSERT INTO location_points VALUES ('p1'); PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)
        try? FileManager.default.removeItem(atPath: probeURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: probeURL.path + "-shm")
        let beforeBytes = try Data(contentsOf: probeURL)
        let probe = try LocationPointDatabase.probePersistedHistoryReadOnly(
            at: probeURL,
            legacyJSONMigrationKey: "local.legacy-json-migration.v2"
        )
        XCTAssertTrue(probe.hasLocationPoints)
        XCTAssertFalse(probe.hasLegacyJSONMigrationMarker)
        XCTAssertEqual(try Data(contentsOf: probeURL), beforeBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: probeURL.path + "-wal"),
                       "Read-only probe on a WAL-mode database without active -wal must not create -wal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: probeURL.path + "-shm"),
                       "Read-only probe on a WAL-mode database without active -wal must not create -shm")

        // Verify interrupted recovery sidecars (.recovery-ready / .recovery-in-progress) fail closed
        // even if locations-local.sqlite itself was removed mid-recovery.
        let recoveryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-InterruptedRecoverySwitch-\(UUID().uuidString)", isDirectory: true)
        let recoverySuite = "ShutterMap.InterruptedRecoverySwitch.\(UUID().uuidString)"
        let recoveryDefaults = try XCTUnwrap(UserDefaults(suiteName: recoverySuite))
        recoveryDefaults.set(LocationStorageMode.localAndICloud.rawValue,
                             forKey: LocationStorageMode.defaultsKey)
        defer {
            recoveryDefaults.removePersistentDomain(forName: recoverySuite)
            try? FileManager.default.removeItem(at: recoveryDir)
        }
        try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        let localTargetURL = recoveryDir.appendingPathComponent("locations-local.sqlite")
        try LocationPointDatabase(url: localTargetURL).replaceAll(with: [legacyPoint])
        let readyURL = URL(fileURLWithPath: localTargetURL.path + ".recovery-ready")
        let markerURL = URL(fileURLWithPath: localTargetURL.path + ".recovery-in-progress")
        try FileManager.default.moveItem(at: localTargetURL, to: readyURL)
        try? FileManager.default.removeItem(atPath: localTargetURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: localTargetURL.path + "-shm")
        try Data("interrupted".utf8).write(to: markerURL, options: .atomic)
        let recoveryStore = TrackStore(storageDirectory: recoveryDir, defaults: recoveryDefaults)
        XCTAssertTrue(recoveryStore.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))
        XCTAssertThrowsError(try recoveryStore.setStorageMode(.localOnly))
        _ = try recoveryStore.bind(toCloudAccountScope: self.modeJournalAccount("empty-recovery-guard"))
        XCTAssertThrowsError(try recoveryStore.setStorageMode(.localOnly),
                             "Empty cloud account must not overwrite a local store undergoing interrupted recovery")
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testGPXImportSupersedesSameTimestampStationaryCarryForwardWithinTwentyMeters() throws {
        try withStore { store in
            let anchorTime = Date(timeIntervalSince1970: 1_750_000_000)
            let stationaryTime = anchorTime.addingTimeInterval(3_600)
            let anchor = LocationPoint(
                timestamp: anchorTime,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .timedGPS
            )
            let stationary = LocationPoint(
                timestamp: stationaryTime,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            XCTAssertTrue(store.append(anchor))
            XCTAssertEqual(store.appendStationaryIntervals([stationary]).count, 1)
            XCTAssertEqual(store.points.count, 2)

            // Real GPX observation at the exact same timestamp, ~10 m away (within 20 m).
            let realFix = LocationPoint(
                timestamp: stationaryTime,
                latitude: 31.00009, longitude: 121.00000,
                horizontalAccuracy: 3, source: .importedGPX
            )
            let imported = try store.importNewPoints([realFix])
            XCTAssertEqual(imported.map(\.id), [realFix.id],
                           "A real GPX point at the exact timestamp of a stationary carry-forward must supersede it even within 20 m.")
            XCTAssertEqual(store.points.map(\.id), [anchor.id, realFix.id])
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 3)

            // Normal real-to-real proximity dedup within 2 s and 20 m remains intact.
            let nearbyDuplicateReal = LocationPoint(
                timestamp: stationaryTime.addingTimeInterval(1),
                latitude: 31.00010, longitude: 121.00000,
                horizontalAccuracy: 2, source: .importedGPX
            )
            XCTAssertTrue(try store.importNewPoints([nearbyDuplicateReal]).isEmpty)
            XCTAssertEqual(store.points.map(\.id), [anchor.id, realFix.id])

            // Reverse order in a single GPX import batch (stationary before real at exact same timestamp).
            let batchTime = stationaryTime.addingTimeInterval(7_200)
            let batchStationary = LocationPoint(
                timestamp: batchTime,
                latitude: 32.00000, longitude: 121.00000,
                horizontalAccuracy: 40, source: .stationaryInterval
            )
            let batchReal = LocationPoint(
                timestamp: batchTime,
                latitude: 32.00005, longitude: 121.00000,
                horizontalAccuracy: 4, source: .importedGPX
            )
            let batchImported = try store.importNewPoints([batchStationary, batchReal])
            XCTAssertEqual(batchImported.map(\.id), [batchReal.id])

            // Evicted stationary point must NOT cause adjacent real points (+/- 1 s, ~14 m from stationary,
            // ~28 m from the superseding real point) to be falsely dropped by proximity dedup.
            let neighborAnchorTime = batchTime.addingTimeInterval(3_600)
            let neighborTime = neighborAnchorTime.addingTimeInterval(3_600)
            let neighborAnchor = LocationPoint(
                timestamp: neighborAnchorTime,
                latitude: 33.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .timedGPS
            )
            let neighborStationary = LocationPoint(
                timestamp: neighborTime,
                latitude: 33.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            XCTAssertTrue(store.append(neighborAnchor))
            XCTAssertEqual(store.appendStationaryIntervals([neighborStationary]).count, 1)
            let northSuperseding = LocationPoint(
                timestamp: neighborTime,
                latitude: 33.000126, longitude: 121.00000, // ~14 m north of stationary
                horizontalAccuracy: 3, source: .importedGPX
            )
            let southBefore = LocationPoint(
                timestamp: neighborTime.addingTimeInterval(-1),
                latitude: 32.999874, longitude: 121.00000, // ~14 m south of stationary, ~28 m from north
                horizontalAccuracy: 3, source: .importedGPX
            )
            let southAfter = LocationPoint(
                timestamp: neighborTime.addingTimeInterval(1),
                latitude: 32.999874, longitude: 121.00030, // >25 m from both northSuperseding and southBefore, ~28 m
                horizontalAccuracy: 3, source: .importedGPX
            )
            let adjacentImported = try store.importNewPoints([southBefore, northSuperseding, southAfter])
            XCTAssertEqual(Set(adjacentImported.map(\.id)),
                           Set([southBefore.id, northSuperseding.id, southAfter.id]),
                           "Superseded stationary carry-forward points must be evicted from proximity dedup for both earlier and later neighbors.")
            XCTAssertFalse(store.points.contains { $0.id == neighborStationary.id })
        }

        // Same-batch counterexample on an empty store: importing [A (stationary), B (same-ts real +14m north),
        // C (+1s real +14m south, 28m from B)] must keep both B and C and drop A.
        try withStore { emptyStore in
            let t0 = Date(timeIntervalSince1970: 1_760_000_000)
            let pointA = LocationPoint(
                timestamp: t0,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            let pointB = LocationPoint(
                timestamp: t0,
                latitude: 31.000126, longitude: 121.00000, // ~14 m north of A
                horizontalAccuracy: 3, source: .importedGPX
            )
            let pointC = LocationPoint(
                timestamp: t0.addingTimeInterval(1),
                latitude: 30.999874, longitude: 121.00000, // ~14 m south of A, ~28 m from B
                horizontalAccuracy: 3, source: .importedGPX
            )
            let imported = try emptyStore.importNewPoints([pointA, pointB, pointC])
            XCTAssertEqual(imported.map(\.id), [pointB.id, pointC.id])
            XCTAssertEqual(emptyStore.points.map(\.id), [pointB.id, pointC.id])
        }

        // Combined existing + same-batch stationary counterexample:
        // Existing S (t+1, 0m) + incoming [A (t, stationary, 0m), B (t, real, +14m N), C (t+1, real, -14m S)]
        // must keep both B and C while discarding S and A.
        try withStore { combinedStore in
            let anchorTime = Date(timeIntervalSince1970: 1_760_100_000)
            let t = anchorTime.addingTimeInterval(3_600)
            let tPlus1 = t.addingTimeInterval(1)
            let anchor = LocationPoint(
                timestamp: anchorTime,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .timedGPS
            )
            let existingS = LocationPoint(
                timestamp: tPlus1,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            XCTAssertTrue(combinedStore.append(anchor))
            XCTAssertEqual(combinedStore.appendStationaryIntervals([existingS]).count, 1)

            let batchA = LocationPoint(
                timestamp: t,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            let batchB = LocationPoint(
                timestamp: t,
                latitude: 31.000126, longitude: 121.00000, // ~14 m north of S/A
                horizontalAccuracy: 3, source: .importedGPX
            )
            let batchC = LocationPoint(
                timestamp: tPlus1,
                latitude: 30.999874, longitude: 121.00000, // ~14 m south of S/A, ~28 m from B
                horizontalAccuracy: 3, source: .importedGPX
            )
            let imported = try combinedStore.importNewPoints([batchA, batchB, batchC])
            XCTAssertEqual(imported.map(\.id), [batchB.id, batchC.id])
            XCTAssertEqual(combinedStore.points.map(\.id), [anchor.id, batchB.id, batchC.id])
        }

        // Canonicalization-invalidated stationary counterexample:
        // Existing S (t, 0m) + incoming [B (t, real, +50m), A (t+1, stationary, 0m), C (t+2, real, +14m)]
        // must keep both B and C (inferred stationary A cannot block real C before canonicalization drops A).
        try withStore { invalidatedStore in
            let anchorTime = Date(timeIntervalSince1970: 1_760_200_000)
            let t = anchorTime.addingTimeInterval(3_600)
            let anchor = LocationPoint(
                timestamp: anchorTime,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .timedGPS
            )
            let existingS = LocationPoint(
                timestamp: t,
                latitude: 31.00000, longitude: 121.00000,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            XCTAssertTrue(invalidatedStore.append(anchor))
            XCTAssertEqual(invalidatedStore.appendStationaryIntervals([existingS]).count, 1)

            let pointB = LocationPoint(
                timestamp: t,
                latitude: 31.00045, longitude: 121.00000, // ~50 m north of S
                horizontalAccuracy: 3, source: .importedGPX
            )
            let pointA = LocationPoint(
                timestamp: t.addingTimeInterval(1),
                latitude: 31.00000, longitude: 121.00000, // stale stationary inconsistent with B
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            let pointC = LocationPoint(
                timestamp: t.addingTimeInterval(2),
                latitude: 31.000126, longitude: 121.00000, // ~14 m from A, ~36 m from B
                horizontalAccuracy: 3, source: .importedGPX
            )
            let imported = try invalidatedStore.importNewPoints([pointB, pointA, pointC])
            XCTAssertEqual(imported.map(\.id), [pointB.id, pointC.id])
            XCTAssertEqual(invalidatedStore.points.map(\.id), [anchor.id, pointB.id, pointC.id])
        }

        // 2-cycle rollback counterexample:
        // Existing S (t, 0m) + incoming real B (t-4, +50m), A (t-1, 0m identical to S), C (t+2, +14m).
        // B invalidates S; evicting S admits A which resurrects S; pinning S drops A and C and kills S again.
        // The lattice must break the 2-cycle and commit B, A, and C instead of dropping C.
        try withStore { cycleStore in
            let anchorTime = Date(timeIntervalSince1970: 1_760_300_000)
            let t = anchorTime.addingTimeInterval(3_600)
            let anchor = LocationPoint(
                timestamp: anchorTime,
                latitude: 31.00000, longitude: 121.00000, altitude: 10,
                horizontalAccuracy: 50, source: .timedGPS
            )
            let existingS = LocationPoint(
                timestamp: t,
                latitude: 31.00000, longitude: 121.00000, altitude: 10,
                horizontalAccuracy: 50, source: .stationaryInterval
            )
            XCTAssertTrue(cycleStore.append(anchor))
            XCTAssertEqual(cycleStore.appendStationaryIntervals([existingS]).count, 1)

            let pointB = LocationPoint(
                timestamp: t.addingTimeInterval(-4),
                latitude: 31.00045, longitude: 121.00000, altitude: 10,
                horizontalAccuracy: 3, source: .importedGPX
            )
            let pointA = LocationPoint(
                timestamp: t.addingTimeInterval(-1),
                latitude: 31.00000, longitude: 121.00000, altitude: 10,
                horizontalAccuracy: 50, source: .importedGPX
            )
            let pointC = LocationPoint(
                timestamp: t.addingTimeInterval(2),
                latitude: 31.000126, longitude: 121.00000, altitude: 10,
                horizontalAccuracy: 3, source: .importedGPX
            )
            let imported = try cycleStore.importNewPoints([pointB, pointA, pointC])
            XCTAssertEqual(imported.map(\.id), [pointB.id, pointA.id, pointC.id])
            XCTAssertTrue(cycleStore.points.contains { $0.id == pointB.id })
            XCTAssertTrue(cycleStore.points.contains { $0.id == pointA.id })
            XCTAssertTrue(cycleStore.points.contains { $0.id == pointC.id })
        }
    }

    func testDuplicateShutterMapGPXExtensionFieldsRejectFileWhileKeepingThirdPartyCompatibility() throws {
        let time = "2026-09-04T12:00:00Z"
        let duplicateExtensions = [
            "<sm:accuracy>3001</sm:accuracy><sm:accuracy>3</sm:accuracy>",
            "<sm:accuracy>3</sm:accuracy><sm:accuracy>3001</sm:accuracy>",
            "<accuracy>15</accuracy><accuracy>5</accuracy>",
            "<sm:source>timedGPS</sm:source><sm:source>cloud</sm:source>",
            "<sm:source>timedGPS</sm:source><sm:source>timedGPS</sm:source>",
            "<sm:source>futureUnknown</sm:source><sm:source>timedGPS</sm:source>",
            "<source>timedGPS</source><source>refinedGPS</source>"
        ]
        for extensions in duplicateExtensions {
            let xml = """
            <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"
                 xmlns:sm="https://lancet.studio/shuttermap/1">
              <trk><trkseg><trkpt lat="31" lon="121">
                <time>\(time)</time>
                <extensions>\(extensions)</extensions>
              </trkpt></trkseg></trk>
            </gpx>
            """
            XCTAssertThrowsError(try GPXImporter.points(from: Data(xml.utf8)), extensions)
        }

        // Single third-party unprefixed <source> and legacy BBTech namespace stay compatible.
        let compatibleXML = """
        <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:bb="https://bbtech.studio/shuttermap/1">
          <trk><trkseg>
            <trkpt lat="31" lon="121">
              <time>\(time)</time>
              <extensions><source>Garmin</source><bb:accuracy>12</bb:accuracy></extensions>
            </trkpt>
          </trkseg></trk>
        </gpx>
        """
        let points = try GPXImporter.points(from: Data(compatibleXML.utf8))
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points[0].source, .importedGPX)
        XCTAssertEqual(points[0].horizontalAccuracy, 12)
    }

    func testIncrementalGPXMergePreservesHighPrecisionStationaryCarryForwardPoints() throws {
        // SM-01: Measured point with >8 fractional digits rounded on disk to %.8f must not drop
        // subsequent unrounded stationary carry-forward points during incremental GPX merge.
        let t0 = Date(timeIntervalSince1970: 1_774_500_000)
        let t1 = t0.addingTimeInterval(300)
        let measured = LocationPoint(
            id: UUID(),
            timestamp: t0,
            latitude: 31.123456789,
            longitude: 121.987654321,
            altitude: 12.123456789,
            horizontalAccuracy: 5.123456781,
            source: .timedGPS
        )
        let stationary = LocationPoint(
            id: UUID(),
            timestamp: t1,
            latitude: measured.latitude,
            longitude: measured.longitude,
            altitude: measured.measuredAltitude,
            horizontalAccuracy: measured.measuredHorizontalAccuracy,
            source: .stationaryInterval
        )
        // First export serializes `measured` to 8 decimal places on disk.
        let gpx1 = GPXExporter.string(points: [measured], name: "2026-03-26", preservingPointIdentifiers: true)
        let onDisk = try GPXImporter.points(from: Data(gpx1.utf8), preservingPointIdentifiers: true)
        XCTAssertEqual(onDisk.count, 1)
        XCTAssertNotEqual(onDisk[0].latitude, measured.latitude)

        // Second incremental merge keeps both the measured anchor and the new stationary point.
        let merged = DailyGPXPlan.mergedFilePoints(
            existing: onDisk,
            current: [measured, stationary],
            through: t1
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged.contains(where: { $0.id == stationary.id && $0.source == .stationaryInterval }))
    }

    func testSameFileUserEditedPointWithSupersededUUIDIsNotOverwrittenByAccuracyRefinement() throws {
        // SM-02: User edits elevation on a GPX point while keeping its UUID, then DB refines
        // the same UUID with better horizontalAccuracy. The user's edit must NOT be overwritten.
        let t0 = Date(timeIntervalSince1970: 1_774_500_000)
        let sharedID = UUID()
        let original = LocationPoint(
            id: sharedID, timestamp: t0, latitude: 31.1, longitude: 121.2,
            altitude: 10, horizontalAccuracy: 80, source: .significantChange
        )
        let userEditedOnDisk = LocationPoint(
            id: sharedID, timestamp: t0, latitude: 31.1, longitude: 121.2,
            altitude: 99, horizontalAccuracy: 80, source: .significantChange
        )
        let refinedInDB = LocationPoint(
            id: sharedID, timestamp: t0, latitude: 31.1, longitude: 121.2,
            altitude: 10, horizontalAccuracy: 5, source: .refinedGPS
        )
        let oldPayload = try XCTUnwrap(GPXExporter.semanticPointPayloads([original]).first)
        let filename = DailyGPXPlan.filename(for: t0)
        let merged = DailyGPXPlan.mergedFilePoints(
            existing: [userEditedOnDisk],
            current: [refinedInDB],
            through: t0,
            filename: filename,
            currentFilenameByID: [sharedID: filename],
            supersededPoints: [GPXSupersededPoint(id: sharedID, payload: oldPayload)]
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].measuredAltitude, 99, "User's manual elevation edit must not be overwritten by accuracy refinement")
    }

    @MainActor
    func testFreshUnboundInstallPreservesImportedGPXAcrossRelaunchAndLocalSwitch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-FreshUnboundPersist-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.FreshUnboundPersist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let importedPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_000_000),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 12,
            horizontalAccuracy: 5,
            source: .importedGPX
        )
        do {
            let firstLaunch = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertNil(firstLaunch.activeCloudAccountScope)
            XCTAssertTrue(firstLaunch.append(importedPoint))
            XCTAssertEqual(firstLaunch.points.map(\.id), [importedPoint.id])
        }

        // Relaunch while still never bound to any iCloud account: imported GPX must remain visible.
        let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertNil(relaunched.activeCloudAccountScope)
        XCTAssertEqual(relaunched.points.map(\.id), [importedPoint.id])
        XCTAssertFalse(relaunched.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))

        // Switching to .localOnly offline succeeds, preserves the point, and removes the initial staging file.
        try relaunched.setStorageMode(.localOnly)
        XCTAssertEqual(relaunched.storageMode, .localOnly)
        XCTAssertEqual(relaunched.points.map(\.id), [importedPoint.id])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("locations-staging-initial.sqlite").path
        ))
        let localDB = try LocationPointDatabase(url: directory.appendingPathComponent("locations-local.sqlite"))
        XCTAssertEqual(try localDB.loadAll().map(\.id), [importedPoint.id])
    }

    @MainActor
    func testCloudToLocalOnlySwitchArchivesDisplacedLocalHistoryBackup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-LocalBackup-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.LocalBackup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let localOnlyPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_100_000),
            latitude: 30.2741,
            longitude: 120.1551,
            horizontalAccuracy: 6,
            source: .timedGPS,
            needsUpload: false
        )
        let cloudPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_200_000),
            latitude: 31.2304,
            longitude: 121.4737,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: false
        )
        let localURL = directory.appendingPathComponent("locations-local.sqlite")
        try LocationPointDatabase(url: localURL).replaceAll(with: [localOnlyPoint])

        let account = TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.org.shuttermap.ShutterMap",
            userRecordName: "backup-test-user"
        )
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        _ = try store.bind(toCloudAccountScope: account)
        try store.mergeRemote([cloudPoint], accountScope: account)
        try store.setStorageMode(.localOnly)

        XCTAssertEqual(store.points.map(\.id), [cloudPoint.id])
        let backupsDir = directory.appendingPathComponent("LocalHistoryBackups", isDirectory: true)
        let backups = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "gpx" }
        XCTAssertEqual(backups.count, 1)
        let recovered = try GPXImporter.points(from: Data(contentsOf: backups[0]), preservingPointIdentifiers: true)
        XCTAssertEqual(recovered.map(\.id), [localOnlyPoint.id])
    }

    @MainActor
    func testICloudOnlyModeSwitchSucceedsWhenCustomZoneMissingOrDeletedWhileMergingLegacyPoints() async throws {
        let cases: [(CKError.Code, Bool)] = [
            (.zoneNotFound, false),
            (.zoneNotFound, true),
            (.userDeletedZone, false),
            (.userDeletedZone, true)
        ]
        for (errorCode, throwsFromRecordsLookup) in cases {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-MissingZoneExit-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.MissingZoneExit.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let legacyPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_300_000),
                latitude: 30.2741,
                longitude: 120.1551,
                altitude: 14,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let pendingPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_300_600),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: true
            )
            let backend = MissingZoneReadOnlyPullCloudBackend(
                zoneFailure: CKError(errorCode),
                throwsFromRecordsLookup: throwsFromRecordsLookup,
                legacyPoints: [legacyPoint]
            )
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(store.append(pendingPoint))
            let settings = AppSettings(
                defaults: defaults,
                cloud: nil,
                notificationCenter: NotificationCenter()
            )
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )

            let switched = await service.updateLocationStorageMode(.localOnly)
            XCTAssertTrue(
                switched,
                "Switching .iCloudOnly -> .localOnly must succeed when custom zone returns \(errorCode) (throws=\(throwsFromRecordsLookup))"
            )
            XCTAssertEqual(settings.locationStorageMode, .localOnly)
            XCTAssertEqual(store.storageMode, .localOnly)
            XCTAssertEqual(Set(store.points.map(\.id)), Set([legacyPoint.id, pendingPoint.id]))
            XCTAssertEqual(backend.modifyRecordCalls, 0)
            XCTAssertEqual(backend.zoneSaveCalls, 0)
        }

        // Also verify .iCloudOnly -> .localAndICloud recovery succeeds when custom zone was deleted,
        // while subsequent normal non-read-only sync still fails closed without recreating the zone.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-MissingZoneRecovery-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.MissingZoneRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let legacyPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_310_000),
            latitude: 30.2741,
            longitude: 120.1551,
            altitude: 14,
            horizontalAccuracy: 6,
            source: .timedGPS,
            needsUpload: false
        )
        let pendingPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_310_600),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 10,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: true
        )
        let backend = MissingZoneReadOnlyPullCloudBackend(
            zoneFailure: CKError(.userDeletedZone),
            throwsFromRecordsLookup: false,
            legacyPoints: [legacyPoint]
        )
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.append(pendingPoint))
        let settings = AppSettings(
            defaults: defaults,
            cloud: nil,
            notificationCenter: NotificationCenter()
        )
        let service = CloudSyncService(
            backend: backend,
            store: store,
            settings: settings,
            defaults: defaults,
            operationArbiter: ICloudOperationArbiter(),
            enablesSystemSideEffects: false
        )

        let recovered = await service.updateLocationStorageMode(.localAndICloud)
        XCTAssertTrue(recovered)
        XCTAssertEqual(settings.locationStorageMode, .localAndICloud)
        XCTAssertEqual(store.storageMode, .localAndICloud)
        XCTAssertEqual(Set(store.points.map(\.id)), Set([legacyPoint.id, pendingPoint.id]))
        XCTAssertEqual(backend.zoneSaveCalls, 0)

        let normalSync = await service.refreshNow()
        XCTAssertFalse(normalSync, "Normal non-read-only sync must still fail closed on deleted zone")
        XCTAssertEqual(backend.zoneSaveCalls, 0)
    }

    @MainActor
    func testRemoveAllDeletesLocalHistoryBackupsAndArchiveCapsRetainedBackups() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-RemoveAllBackups-\(UUID().uuidString)", isDirectory: true)
        let baseDir = parent.appendingPathComponent(AppIdentity.storageFolderName, isDirectory: true)
        let suiteName = "ShutterMap.RemoveAllBackups.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: parent)
        }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let account = TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.org.shuttermap.ShutterMap",
            userRecordName: "backup-cap-user"
        )
        let localURL = baseDir.appendingPathComponent("locations-local.sqlite")
        let store = TrackStore(storageDirectory: baseDir, defaults: defaults)
        _ = try store.bind(toCloudAccountScope: account)
        let cloudPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_400_000),
            latitude: 31.2304,
            longitude: 121.4737,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: false
        )
        try store.mergeRemote([cloudPoint], accountScope: account)

        // Perform 12 switches that each displace a distinct local-only point; backup directory must cap at 10 files.
        var lastDisplacedID = UUID()
        for index in 0..<12 {
            let displaced = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_410_000 + Double(index * 60)),
                latitude: 30.2 + Double(index) * 0.001,
                longitude: 120.1,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            lastDisplacedID = displaced.id
            try LocationPointDatabase(url: localURL).replaceAll(with: [displaced])
            try store.setStorageMode(.localOnly)
            try store.setStorageMode(.localAndICloud)
            _ = try store.bind(toCloudAccountScope: account)
        }

        let backupsDir = baseDir.appendingPathComponent("LocalHistoryBackups", isDirectory: true)
        let retainedBackups = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "gpx" }
        XCTAssertEqual(retainedBackups.count, 10, "LocalHistoryBackups must be capped to the 10 most recent backups")
        let recoveredIDs = try retainedBackups.flatMap {
            try GPXImporter.points(from: Data(contentsOf: $0), preservingPointIdentifiers: true).map(\.id)
        }
        XCTAssertTrue(recoveredIDs.contains(lastDisplacedID), "Newest displaced backup must be retained")

        // Also seed a sibling LocalHistoryBackups directory when sibling naming differs.
        let siblingBackupsDir: URL?
        if AppIdentity.storageFolderName != "ShutterMap" {
            let dir = parent
                .appendingPathComponent("ShutterMap", isDirectory: true)
                .appendingPathComponent("LocalHistoryBackups", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("<gpx/>".utf8).write(to: dir.appendingPathComponent("stale.gpx"), options: .atomic)
            siblingBackupsDir = dir
        } else {
            siblingBackupsDir = nil
        }

        XCTAssertTrue(store.removeAll())
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupsDir.path),
                       "removeAll() must delete LocalHistoryBackups")
        if let siblingBackupsDir {
            XCTAssertFalse(FileManager.default.fileExists(atPath: siblingBackupsDir.path),
                           "removeAll() must delete sibling LocalHistoryBackups")
        }
    }

    @MainActor
    func testInitialUnboundRecoveryArtifactsRecoverOnLaunchAndEstablishedSidecarsBlockReuse() throws {
        // Part A: Interrupted recovery on locations-staging-initial.sqlite recovers on launch.
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-InitialRecovery-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.InitialRecovery.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let savedPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_500_000),
                latitude: 31.2304,
                longitude: 121.4737,
                horizontalAccuracy: 5,
                source: .importedGPX
            )
            do {
                let first = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertTrue(first.append(savedPoint))
            }
            let initialURL = directory.appendingPathComponent("locations-staging-initial.sqlite")
            try FileManager.default.moveItem(
                at: initialURL,
                to: URL(fileURLWithPath: initialURL.path + ".recovery-ready")
            )
            try? FileManager.default.removeItem(atPath: initialURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: initialURL.path + "-shm")
            try Data("interrupted".utf8).write(
                to: URL(fileURLWithPath: initialURL.path + ".recovery-in-progress"),
                options: .atomic
            )

            let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertNil(relaunched.persistenceError)
            XCTAssertEqual(relaunched.points.map(\.id), [savedPoint.id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: initialURL.path))
        }

        // Part B: Recovery / backup sidecars for an established cloud account store must prevent
        // reusing locations-staging-initial.sqlite even without lastKnownCloudAccountScope.
        for sidecarSuffix in [".sqlite.recovery-in-progress", ".sqlite.backup-1"] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-EstablishedSidecar-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.EstablishedSidecar.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let initialPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_510_000),
                latitude: 31.2304,
                longitude: 121.4737,
                horizontalAccuracy: 5,
                source: .importedGPX
            )
            let initialURL = directory.appendingPathComponent("locations-staging-initial.sqlite")
            try LocationPointDatabase(url: initialURL).replaceAll(with: [initialPoint])

            let account = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.org.shuttermap.ShutterMap",
                userRecordName: "sidecar-account-user"
            )
            let sidecarURL = directory.appendingPathComponent("locations-\(account)\(sidecarSuffix)")
            try Data("sidecar".utf8).write(to: sidecarURL, options: .atomic)

            let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(
                relaunched.points.isEmpty,
                "Established cloud store sidecar \(sidecarSuffix) must prevent reusing locations-staging-initial.sqlite"
            )
            XCTAssertTrue(relaunched.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))
        }
    }

    @MainActor
    func testNeverBoundOfflineStorageModeRoundTripSurvivesRestartAndSwitchesBackToLocalOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-NeverBoundRoundTrip-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.NeverBoundRoundTrip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let point1 = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_600_000),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 12,
            horizontalAccuracy: 5,
            source: .importedGPX
        )
        let point2 = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_600_600),
            latitude: 31.2404,
            longitude: 121.4837,
            altitude: 15,
            horizontalAccuracy: 5,
            source: .timedGPS
        )

        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertNil(store.activeCloudAccountScope)
            XCTAssertTrue(store.append(point1))

            try store.setStorageMode(.localOnly)
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            XCTAssertEqual(store.points.map(\.id), [point1.id])

            try store.setStorageMode(.localAndICloud)
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            XCTAssertEqual(store.points.map(\.id), [point1.id])
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(files.contains("locations-staging-initial.sqlite"),
                      "Never-bound .localOnly -> .localAndICloud must reuse locations-staging-initial.sqlite")
        XCTAssertFalse(files.contains { $0.hasPrefix("locations-staging-unbound-") },
                       "Never-bound .localOnly -> .localAndICloud must not mint an orphaned unbound staging file")

        // Relaunch offline: point1 must survive restart.
        let relaunched = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(relaunched.storageMode, .localAndICloud)
        XCTAssertNil(relaunched.activeCloudAccountScope)
        XCTAssertEqual(relaunched.points.map(\.id), [point1.id])
        XCTAssertTrue(relaunched.append(point2))

        // Switching back to .localOnly offline must succeed and persist both points.
        XCTAssertFalse(relaunched.requiresCloudAccountBindingBeforeStorageModeSwitch(to: .localOnly))
        try relaunched.setStorageMode(.localOnly)
        XCTAssertEqual(relaunched.storageMode, .localOnly)
        XCTAssertEqual(relaunched.points.map(\.id), [point1.id, point2.id])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("locations-staging-initial.sqlite").path
        ))
        let localDB = try LocationPointDatabase(url: directory.appendingPathComponent("locations-local.sqlite"))
        XCTAssertEqual(try localDB.loadAll().map(\.id), [point1.id, point2.id])
    }

    @MainActor
    func testReadOnlyModeSwitchPersistsUserDeletedZoneEvidenceAgainstLaterZoneNotFound() async throws {
        // Verify BOTH metadata lookup (hasMetadataRecord) and incremental change pull
        // (fetchIncrementalChanges) persist explicit userDeletedZone evidence during a
        // read-only .iCloudOnly -> .localOnly switch, so a subsequent normal sync seeing
        // .zoneNotFound (even after local scoped SQLite cache removal) refuses to recreate
        // the zone or re-upload local tracks.
        let deletionDeliveryCases: [(recordsFailure: CKError, changePageFailure: CKError, throwsFromRecordsLookup: Bool, label: String)] = [
            (CKError(.userDeletedZone), CKError(.zoneNotFound), false, "hasMetadataRecordPerItem"),
            (CKError(.userDeletedZone), CKError(.zoneNotFound), true, "hasMetadataRecordThrown"),
            (CKError(.zoneNotFound), CKError(.userDeletedZone), false, "fetchIncrementalChanges")
        ]

        for testCase in deletionDeliveryCases {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-UserDeletedZonePersist-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.UserDeletedZonePersist.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let legacyPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_700_000),
                latitude: 30.2741,
                longitude: 120.1551,
                altitude: 14,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let pendingPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_700_600),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: true
            )
            let userName = "deleted-zone-persist-\(testCase.label)"
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
                userRecordName: userName,
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            let backend = MutableZoneFailureCloudBackend(
                userName: userName,
                recordZonesFailure: CKError(.userDeletedZone),
                recordsFailure: testCase.recordsFailure,
                changePageFailure: testCase.changePageFailure,
                throwsFromRecordsLookup: testCase.throwsFromRecordsLookup,
                legacyPoints: [legacyPoint]
            )
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(store.append(pendingPoint))
            let settings = AppSettings(
                defaults: defaults,
                cloud: nil,
                notificationCenter: NotificationCenter()
            )
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )

            // 1. Read-only exit from .iCloudOnly -> .localOnly must succeed cleanly.
            let switchedToLocal = await service.updateLocationStorageMode(.localOnly)
            XCTAssertTrue(switchedToLocal, "Read-only switch out must succeed (\(testCase.label))")
            XCTAssertEqual(settings.locationStorageMode, .localOnly)
            XCTAssertEqual(store.storageMode, .localOnly)
            XCTAssertEqual(Set(store.points.map(\.id)), Set([legacyPoint.id, pendingPoint.id]))
            XCTAssertEqual(backend.zoneSaveCalls, 0)
            XCTAssertEqual(backend.modifyRecordCalls, 0)

            // 2. Simulate cleared scoped SQLite cache (database + WAL/SHM + backup sidecars)
            // + CloudKit now returning .zoneNotFound with no remote established-zone sentinel.
            let scopedPrefix = "locations-\(accountScope).sqlite"
            for item in (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )) ?? [] where item.lastPathComponent.hasPrefix(scopedPrefix) {
                try? FileManager.default.removeItem(at: item)
            }
            backend.recordZonesFailure = CKError(.zoneNotFound)
            backend.recordsFailure = CKError(.zoneNotFound)
            backend.changePageFailure = CKError(.zoneNotFound)

            // 3. Switching back to iCloud and syncing must refuse to recreate the zone or re-upload.
            let switchedBackToCloud = await service.updateLocationStorageMode(.localAndICloud)
            XCTAssertTrue(switchedBackToCloud)
            for _ in 0..<400 where service.hasActiveSync {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(service.hasActiveSync)
            XCTAssertEqual(
                backend.zoneSaveCalls,
                0,
                "Normal sync seeing .zoneNotFound must not recreate a previously user-deleted zone (\(testCase.label))"
            )
            XCTAssertEqual(
                backend.modifyRecordCalls,
                0,
                "Normal sync seeing .zoneNotFound must not re-upload user-deleted local tracks (\(testCase.label))"
            )
            XCTAssertEqual(
                service.status,
                .unavailable(
                    L10n.format(
                        "同步失败：%@",
                        L10n.text("检测到 iCloud 地点数据已被清除，已停止自动回传本地缓存")
                    )
                )
            )

            let repeatedNormalSync = await service.refreshNow()
            XCTAssertFalse(repeatedNormalSync)
            XCTAssertEqual(backend.zoneSaveCalls, 0)
            XCTAssertEqual(backend.modifyRecordCalls, 0)

            // 4. Another account scope sharing the same defaults must remain unaffected.
            let otherDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-OtherAccountFreshZone-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: otherDirectory) }
            try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
            let otherBackend = MutableZoneFailureCloudBackend(
                userName: "brand-new-other-\(testCase.label)",
                recordZonesFailure: nil,
                recordsFailure: nil,
                changePageFailure: nil,
                legacyPoints: []
            )
            let otherStore = TrackStore(storageDirectory: otherDirectory, defaults: defaults)
            let otherSettings = AppSettings(
                defaults: defaults,
                cloud: nil,
                notificationCenter: NotificationCenter()
            )
            let otherService = CloudSyncService(
                backend: otherBackend,
                store: otherStore,
                settings: otherSettings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )
            let otherSynced = await otherService.refreshNow()
            XCTAssertTrue(otherSynced, "A different fresh account must not be blocked by another account's deleted zone")
            XCTAssertEqual(otherBackend.zoneSaveCalls, 1)

            // 5. If CloudKit later reports a live existing zone for the original account, sync resumes cleanly.
            backend.zoneExists = true
            backend.recordZonesFailure = nil
            backend.recordsFailure = nil
            backend.changePageFailure = nil
            let recoveredOnLiveZone = await service.refreshNow()
            XCTAssertTrue(recoveredOnLiveZone)
            XCTAssertEqual(backend.zoneSaveCalls, 0)
        }
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryKeepLocalDataReestablishesZoneAndUploadsLocalPoints() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-ZoneRecoverKeep-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.ZoneRecoverKeep.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let legacyPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_800_000),
            latitude: 30.2741,
            longitude: 120.1551,
            altitude: 14,
            horizontalAccuracy: 6,
            source: .timedGPS,
            needsUpload: false
        )
        let localPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_800_600),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 10,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: false
        )
        let backend = MutableZoneFailureCloudBackend(
            userName: "recover-keep-user",
            recordZonesFailure: CKError(.userDeletedZone),
            recordsFailure: CKError(.userDeletedZone),
            changePageFailure: CKError(.userDeletedZone),
            legacyPoints: [legacyPoint]
        )
        backend.seedRemoteEstablishedSentinel()
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.append(localPoint))
        let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
        let service = CloudSyncService(
            backend: backend,
            store: store,
            settings: settings,
            defaults: defaults,
            operationArbiter: ICloudOperationArbiter(),
            enablesSystemSideEffects: false
        )

        // Normal sync detects user-deleted zone, refuses to recreate, and exposes recovery state.
        let blocked = await service.refreshNow()
        XCTAssertFalse(blocked)
        XCTAssertTrue(service.requiresLocationZoneRecovery)
        XCTAssertEqual(backend.zoneSaveCalls, 0)

        // Even when CloudKit later returns plain .zoneNotFound, normal sync stays blocked.
        backend.recordZonesFailure = CKError(.zoneNotFound)
        backend.recordsFailure = CKError(.zoneNotFound)
        backend.changePageFailure = CKError(.zoneNotFound)
        let stillBlocked = await service.refreshNow()
        XCTAssertFalse(stillBlocked)
        XCTAssertTrue(service.requiresLocationZoneRecovery)
        XCTAssertEqual(backend.zoneSaveCalls, 0)

        // Explicit user-confirmed recovery keeping local data recreates the zone and uploads local points.
        let recovered = await service.reestablishLocationZone(mode: .keepLocalDataAndReenable)
        XCTAssertTrue(recovered)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
        XCTAssertEqual(backend.zoneSaveCalls, 1)
        XCTAssertTrue(backend.zoneExists)
        XCTAssertEqual(backend.savedLocationPointIDs, [localPoint.id])
        XCTAssertFalse(backend.savedLocationPointIDs.contains(legacyPoint.id))
        XCTAssertEqual(Set(store.points.map(\.id)), [localPoint.id])

        // Subsequent normal sync succeeds cleanly.
        let followUp = await service.refreshNow()
        XCTAssertTrue(followUp)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryClearLocalCacheStartsFreshAndPreservesDataOnNetworkFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-ZoneRecoverClear-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.ZoneRecoverClear.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let legacyPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_900_000),
            latitude: 30.2741,
            longitude: 120.1551,
            altitude: 14,
            horizontalAccuracy: 6,
            source: .timedGPS,
            needsUpload: false
        )
        let localPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_900_600),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 10,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: true
        )
        let backend = MutableZoneFailureCloudBackend(
            userName: "recover-clear-user",
            recordZonesFailure: CKError(.userDeletedZone),
            recordsFailure: CKError(.userDeletedZone),
            changePageFailure: CKError(.userDeletedZone),
            legacyPoints: [legacyPoint]
        )
        backend.seedRemoteEstablishedSentinel()
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.append(localPoint))
        let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
        let service = CloudSyncService(
            backend: backend,
            store: store,
            settings: settings,
            defaults: defaults,
            operationArbiter: ICloudOperationArbiter(),
            enablesSystemSideEffects: false
        )

        let initialBlocked = await service.refreshNow()
        XCTAssertFalse(initialBlocked)
        XCTAssertTrue(service.requiresLocationZoneRecovery)

        // If zone recreation fails over the network, local points and safety guards must remain intact.
        backend.saveRecordZoneFailure = CKError(.networkFailure)
        let failedRecovery = await service.reestablishLocationZone(mode: .clearLocalCacheAndReenable)
        XCTAssertFalse(failedRecovery)
        XCTAssertTrue(service.requiresLocationZoneRecovery)
        XCTAssertEqual(Set(store.points.map(\.id)), [localPoint.id])
        XCTAssertFalse(backend.zoneExists)
        // A passive normal sync afterwards must still stay blocked.
        let passiveAfterFailure = await service.refreshNow()
        XCTAssertFalse(passiveAfterFailure)
        XCTAssertFalse(backend.zoneExists)

        // Once network recovers, confirmed clear-cache recovery creates an empty zone without re-uploading old points.
        backend.saveRecordZoneFailure = nil
        let recovered = await service.reestablishLocationZone(mode: .clearLocalCacheAndReenable)
        XCTAssertTrue(recovered)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
        XCTAssertTrue(backend.zoneExists)
        XCTAssertTrue(store.points.isEmpty)
        XCTAssertTrue(backend.savedLocationPointIDs.isEmpty)

        // Subsequent normal sync remains healthy.
        let healthyFollowUp = await service.refreshNow()
        XCTAssertTrue(healthyFollowUp)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryClearLocalCacheIsolatesOtherAccountsAndLocalOnlyStore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-ZoneRecoverScopedClear-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.ZoneRecoverScopedClear.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let independentLocalPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_910_000),
            latitude: 39.9042,
            longitude: 116.4074,
            altitude: 43,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: false
        )
        let otherAccountPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_910_600),
            latitude: 35.6762,
            longitude: 139.6503,
            altitude: 22,
            horizontalAccuracy: 4,
            source: .timedGPS,
            needsUpload: false
        )
        let currentAccountPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_911_200),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 10,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: true
        )

        let localOnlyURL = directory.appendingPathComponent("locations-local.sqlite")
        let otherAccountScope = TrackStore.accountScopeIdentifier(
            containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
            userRecordName: "other-isolated-account",
            cloudEnvironment: CloudSyncService.cloudEnvironment
        )
        let otherAccountURL = directory.appendingPathComponent("locations-\(otherAccountScope).sqlite")
        do {
            let localDB = try LocationPointDatabase(url: localOnlyURL, enablesRollingBackups: false)
            try localDB.upsert([independentLocalPoint])
            let otherDB = try LocationPointDatabase(url: otherAccountURL, enablesRollingBackups: false)
            try otherDB.upsert([otherAccountPoint])
        }
        let backupsDirectory = directory.appendingPathComponent("LocalHistoryBackups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        let backupFileURL = backupsDirectory.appendingPathComponent("retained-local-backup.gpx")
        let backupBytesBefore = Data("<gpx>retained</gpx>".utf8)
        try backupBytesBefore.write(to: backupFileURL)

        let localOnlyBytesBefore = try Data(contentsOf: localOnlyURL)
        let otherAccountBytesBefore = try Data(contentsOf: otherAccountURL)

        let backend = MutableZoneFailureCloudBackend(
            userName: "recover-scoped-clear-user",
            recordZonesFailure: CKError(.userDeletedZone),
            recordsFailure: CKError(.userDeletedZone),
            changePageFailure: CKError(.userDeletedZone),
            legacyPoints: []
        )
        backend.seedRemoteEstablishedSentinel()
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.append(currentAccountPoint))
        let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
        let service = CloudSyncService(
            backend: backend,
            store: store,
            settings: settings,
            defaults: defaults,
            operationArbiter: ICloudOperationArbiter(),
            enablesSystemSideEffects: false
        )

        let blocked = await service.refreshNow()
        XCTAssertFalse(blocked)
        XCTAssertTrue(service.requiresLocationZoneRecovery)
        XCTAssertEqual(Set(store.points.map(\.id)), [currentAccountPoint.id])

        let recovered = await service.reestablishLocationZone(mode: .clearLocalCacheAndReenable)
        XCTAssertTrue(recovered)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
        XCTAssertTrue(store.points.isEmpty)
        XCTAssertTrue(backend.savedLocationPointIDs.isEmpty)

        // Other account's SQLite, independent locations-local.sqlite, and backups must be 100% untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: localOnlyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherAccountURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupFileURL.path))
        XCTAssertEqual(try Data(contentsOf: localOnlyURL), localOnlyBytesBefore)
        XCTAssertEqual(try Data(contentsOf: otherAccountURL), otherAccountBytesBefore)
        XCTAssertEqual(try Data(contentsOf: backupFileURL), backupBytesBefore)
        let reloadedLocalPoints = try LocationPointDatabase(url: localOnlyURL, enablesRollingBackups: false).loadAll()
        let reloadedOtherPoints = try LocationPointDatabase(url: otherAccountURL, enablesRollingBackups: false).loadAll()
        XCTAssertEqual(reloadedLocalPoints, [independentLocalPoint])
        XCTAssertEqual(reloadedOtherPoints, [otherAccountPoint])
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryPersistsSkipLegacyDefaultZoneImportAcrossInterruptedSync() async throws {
        for mode in [
            CloudSyncService.LocationZoneRecoveryMode.clearLocalCacheAndReenable,
            .keepLocalDataAndReenable
        ] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-ZoneRecoverInterrupted-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.ZoneRecoverInterrupted.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let legacyPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_920_000),
                latitude: 30.2741,
                longitude: 120.1551,
                altitude: 14,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let localPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_920_600),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: false
            )
            let userName = "recover-interrupted-user-\(mode == .clearLocalCacheAndReenable ? "clear" : "keep")"
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
                userRecordName: userName,
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            let backend = MutableZoneFailureCloudBackend(
                userName: userName,
                recordZonesFailure: CKError(.userDeletedZone),
                recordsFailure: CKError(.userDeletedZone),
                changePageFailure: CKError(.userDeletedZone),
                legacyPoints: [legacyPoint]
            )
            backend.seedRemoteEstablishedSentinel()
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(store.append(localPoint))
            let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )

            let blocked = await service.refreshNow()
            XCTAssertFalse(blocked)
            XCTAssertTrue(service.requiresLocationZoneRecovery)

            // Interrupt right after saveRecordZone succeeds, before saveRemoteLegacyMigrationMarker writes.
            backend.modifyRecordsFailure = CKError(.networkFailure)
            let interrupted = await service.reestablishLocationZone(mode: mode)
            XCTAssertFalse(interrupted)
            XCTAssertTrue(backend.zoneExists)
            XCTAssertEqual(backend.zoneSaveCalls, 1)
            XCTAssertEqual(backend.legacyDefaultZoneQueryCalls, 0)
            XCTAssertFalse(backend.savedLocationPointIDs.contains(legacyPoint.id))
            XCTAssertTrue(
                try store.hasPendingRecoverySkipLegacyDefaultZoneImport(
                    accountScope: accountScope,
                    environment: CloudSyncService.cloudEnvironment
                )
            )
            XCTAssertFalse(
                try store.hasCompletedLegacyCloudMigration(
                    accountScope: accountScope,
                    environment: CloudSyncService.cloudEnvironment
                )
            )

            // Simulate a subsequent normal refresh after relaunch once network recovers.
            backend.modifyRecordsFailure = nil
            let restartedStore = TrackStore(storageDirectory: directory, defaults: defaults)
            let restartedSettings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
            let restartedService = CloudSyncService(
                backend: backend,
                store: restartedStore,
                settings: restartedSettings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )
            let followUp = await restartedService.refreshNow()
            XCTAssertTrue(followUp)
            XCTAssertFalse(restartedService.requiresLocationZoneRecovery)
            XCTAssertEqual(backend.legacyDefaultZoneQueryCalls, 0)
            XCTAssertFalse(backend.savedLocationPointIDs.contains(legacyPoint.id))
            XCTAssertFalse(restartedStore.points.contains(where: { $0.id == legacyPoint.id }))
            if mode == .clearLocalCacheAndReenable {
                XCTAssertTrue(backend.savedLocationPointIDs.isEmpty)
                XCTAssertTrue(restartedStore.points.isEmpty)
            } else {
                XCTAssertEqual(backend.savedLocationPointIDs, [localPoint.id])
                XCTAssertEqual(Set(restartedStore.points.map(\.id)), [localPoint.id])
            }
            XCTAssertFalse(
                try restartedStore.hasPendingRecoverySkipLegacyDefaultZoneImport(
                    accountScope: accountScope,
                    environment: CloudSyncService.cloudEnvironment
                )
            )
            XCTAssertTrue(
                try restartedStore.hasCompletedLegacyCloudMigration(
                    accountScope: accountScope,
                    environment: CloudSyncService.cloudEnvironment
                )
            )
        }
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryHandlesAlreadyExistingCloudZone() async throws {
        // 1. .clearLocalCacheAndReenable against an already-existing zone (both with and without remote migration marker).
        for hasRemoteMarker in [false, true] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-ZoneRecoverExistingClear-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.ZoneRecoverExistingClear.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let legacyPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_930_000),
                latitude: 30.2741,
                longitude: 120.1551,
                altitude: 14,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let localPendingPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_930_600),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: true
            )
            let otherDevicePoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_931_200),
                latitude: 35.6762,
                longitude: 139.6503,
                altitude: 20,
                horizontalAccuracy: 4,
                source: .timedGPS,
                needsUpload: false
            )
            let backend = MutableZoneFailureCloudBackend(
                userName: "recover-existing-clear-\(hasRemoteMarker)",
                recordZonesFailure: CKError(.userDeletedZone),
                recordsFailure: CKError(.userDeletedZone),
                changePageFailure: CKError(.userDeletedZone),
                legacyPoints: [legacyPoint]
            )
            backend.seedRemoteEstablishedSentinel()
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(store.append(localPendingPoint))
            let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )

            let blocked = await service.refreshNow()
            XCTAssertFalse(blocked)
            XCTAssertTrue(service.requiresLocationZoneRecovery)

            // Another device (or timed-out save) already recreated the zone with its own point.
            backend.zoneExists = true
            backend.recordZonesFailure = nil
            backend.recordsFailure = nil
            backend.changePageFailure = nil
            backend.seedLocationZonePoint(otherDevicePoint)
            if hasRemoteMarker {
                backend.seedRemoteLegacyMigrationMarker()
            }

            let recovered = await service.reestablishLocationZone(mode: .clearLocalCacheAndReenable)
            XCTAssertTrue(recovered)
            XCTAssertFalse(service.requiresLocationZoneRecovery)
            XCTAssertEqual(backend.zoneSaveCalls, 0)
            XCTAssertEqual(backend.legacyDefaultZoneQueryCalls, 0)
            XCTAssertFalse(backend.savedLocationPointIDs.contains(localPendingPoint.id))
            XCTAssertFalse(backend.savedLocationPointIDs.contains(legacyPoint.id))
            XCTAssertEqual(backend.savedLocationPointIDs, [otherDevicePoint.id])
            XCTAssertEqual(Set(store.points.map(\.id)), [otherDevicePoint.id])
        }

        // 2. .keepLocalDataAndReenable against an already-existing zone with a remote migration marker.
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-ZoneRecoverExistingKeep-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.ZoneRecoverExistingKeep.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let legacyPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_940_000),
                latitude: 30.2741,
                longitude: 120.1551,
                altitude: 14,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let localPreviouslySyncedPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_940_600),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 10,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: false
            )
            let otherDevicePoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_775_941_200),
                latitude: 35.6762,
                longitude: 139.6503,
                altitude: 20,
                horizontalAccuracy: 4,
                source: .timedGPS,
                needsUpload: false
            )
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
                userRecordName: "recover-existing-keep",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            let scopedURL = directory.appendingPathComponent("locations-\(accountScope).sqlite")
            do {
                let db = try LocationPointDatabase(url: scopedURL, enablesRollingBackups: false)
                try db.upsert([localPreviouslySyncedPoint])
            }
            let backend = MutableZoneFailureCloudBackend(
                userName: "recover-existing-keep",
                recordZonesFailure: CKError(.userDeletedZone),
                recordsFailure: CKError(.userDeletedZone),
                changePageFailure: CKError(.userDeletedZone),
                legacyPoints: [legacyPoint]
            )
            backend.seedRemoteEstablishedSentinel()
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: ICloudOperationArbiter(),
                enablesSystemSideEffects: false
            )

            let blocked = await service.refreshNow()
            XCTAssertFalse(blocked)
            XCTAssertTrue(service.requiresLocationZoneRecovery)
            XCTAssertEqual(Set(store.points.map(\.id)), [localPreviouslySyncedPoint.id])

            backend.zoneExists = true
            backend.recordZonesFailure = nil
            backend.recordsFailure = nil
            backend.changePageFailure = nil
            backend.seedLocationZonePoint(otherDevicePoint)
            backend.seedRemoteLegacyMigrationMarker()

            let recovered = await service.reestablishLocationZone(mode: .keepLocalDataAndReenable)
            XCTAssertTrue(recovered)
            XCTAssertFalse(service.requiresLocationZoneRecovery)
            XCTAssertEqual(backend.zoneSaveCalls, 0)
            XCTAssertEqual(backend.legacyDefaultZoneQueryCalls, 0)
            XCTAssertFalse(backend.savedLocationPointIDs.contains(legacyPoint.id))
            XCTAssertEqual(
                backend.savedLocationPointIDs,
                Set([otherDevicePoint.id, localPreviouslySyncedPoint.id])
            )
            XCTAssertEqual(
                Set(store.points.map(\.id)),
                Set([otherDevicePoint.id, localPreviouslySyncedPoint.id])
            )
        }
    }

    @MainActor
    func testUserConfirmedLocationZoneRecoveryAbortsOnSilentAccountSwitchMismatch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-ZoneRecoverAccountMismatch-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "ShutterMap.ZoneRecoverAccountMismatch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let accountAPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_950_000),
            latitude: 31.2304,
            longitude: 121.4737,
            altitude: 10,
            horizontalAccuracy: 5,
            source: .timedGPS,
            needsUpload: true
        )
        let accountBPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_775_950_600),
            latitude: 35.6762,
            longitude: 139.6503,
            altitude: 20,
            horizontalAccuracy: 4,
            source: .timedGPS,
            needsUpload: false
        )
        let accountAScope = TrackStore.accountScopeIdentifier(
            containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
            userRecordName: "account-a-recovery",
            cloudEnvironment: CloudSyncService.cloudEnvironment
        )
        let accountBScope = TrackStore.accountScopeIdentifier(
            containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
            userRecordName: "account-b-recovery",
            cloudEnvironment: CloudSyncService.cloudEnvironment
        )
        let accountAURL = directory.appendingPathComponent("locations-\(accountAScope).sqlite")
        let accountBURL = directory.appendingPathComponent("locations-\(accountBScope).sqlite")
        do {
            let accountBDB = try LocationPointDatabase(url: accountBURL, enablesRollingBackups: false)
            try accountBDB.upsert([accountBPoint])
        }

        let backend = MutableZoneFailureCloudBackend(
            userName: "account-a-recovery",
            recordZonesFailure: CKError(.userDeletedZone),
            recordsFailure: CKError(.userDeletedZone),
            changePageFailure: CKError(.userDeletedZone),
            legacyPoints: []
        )
        backend.seedRemoteEstablishedSentinel()
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(store.append(accountAPoint))
        let settings = AppSettings(defaults: defaults, cloud: nil, notificationCenter: NotificationCenter())
        let service = CloudSyncService(
            backend: backend,
            store: store,
            settings: settings,
            defaults: defaults,
            operationArbiter: ICloudOperationArbiter(),
            enablesSystemSideEffects: false
        )

        let blocked = await service.refreshNow()
        XCTAssertFalse(blocked)
        XCTAssertTrue(service.requiresLocationZoneRecovery)
        XCTAssertEqual(store.activeCloudAccountScope, accountAScope)
        XCTAssertEqual(backend.zoneSaveCalls, 0)

        // Switch backend identity to Account B without firing CKAccountChanged.
        backend.userName = "account-b-recovery"
        backend.recordZonesFailure = nil
        backend.recordsFailure = nil
        backend.changePageFailure = nil
        backend.zoneExists = false

        let recovered = await service.reestablishLocationZone(mode: .clearLocalCacheAndReenable)
        XCTAssertFalse(recovered)
        XCTAssertEqual(backend.zoneSaveCalls, 0)
        XCTAssertEqual(backend.modifyRecordCalls, 0)
        XCTAssertFalse(service.requiresLocationZoneRecovery)
        XCTAssertEqual(store.activeCloudAccountScope, accountBScope)
        XCTAssertEqual(Set(store.points.map(\.id)), [accountBPoint.id])

        // Neither Account B nor Account A local SQLite data may have been cleared.
        let reloadedAccountBPoints = try LocationPointDatabase(url: accountBURL, enablesRollingBackups: false).loadAll()
        let reloadedAccountAPoints = try LocationPointDatabase(url: accountAURL, enablesRollingBackups: false).loadAll()
        XCTAssertEqual(reloadedAccountBPoints, [accountBPoint])
        XCTAssertEqual(reloadedAccountAPoints.map(\.id), [accountAPoint.id])
    }

    @MainActor
    func testStorageModeSwitchAbortsInsteadOfWritingEmptyLocalSnapshotWhenAccountChangesBeforeCommit() async throws {
        for startingMode in [LocationStorageMode.iCloudOnly, .localAndICloud] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-AccountChangeModeAbort-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "ShutterMap.AccountChangeModeAbort.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.set(startingMode.rawValue, forKey: LocationStorageMode.defaultsKey)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let accountAPoint1 = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_776_000_000),
                latitude: 31.2304,
                longitude: 121.4737,
                altitude: 12,
                horizontalAccuracy: 5,
                source: .timedGPS,
                needsUpload: false
            )
            let accountAPoint2 = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_776_000_600),
                latitude: 31.2404,
                longitude: 121.4837,
                altitude: 15,
                horizontalAccuracy: 6,
                source: .timedGPS,
                needsUpload: false
            )
            let accountBPoint = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_776_001_200),
                latitude: 35.6762,
                longitude: 139.6503,
                altitude: 20,
                horizontalAccuracy: 4,
                source: .timedGPS,
                needsUpload: false
            )
            let accountBScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: CloudSyncService.cloudKitContainerIdentifier,
                userRecordName: "account-b",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            let backend = SwitchableAccountCloudBackend(
                currentUserRecordName: "account-a",
                pointsByUser: [
                    "account-a": [accountAPoint1, accountAPoint2],
                    "account-b": [accountBPoint]
                ]
            )
            let accountChangeCenter = NotificationCenter()
            let arbiter = ICloudOperationArbiter(
                accountChangeNotificationCenter: accountChangeCenter
            )
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let settings = AppSettings(
                defaults: defaults,
                cloud: nil,
                notificationCenter: NotificationCenter()
            )
            let dailyGPX = DailyGPXExportService(
                defaults: defaults,
                settings: settings,
                store: store,
                localDirectoryOverride: directory.appendingPathComponent("GPX", isDirectory: true),
                hasFullAccess: { false }
            )
            let service = CloudSyncService(
                backend: backend,
                store: store,
                settings: settings,
                defaults: defaults,
                operationArbiter: arbiter,
                enablesSystemSideEffects: false,
                accountChangeNotificationCenter: accountChangeCenter
            )

            if startingMode == .localAndICloud {
                let synced = await service.refreshNow()
                XCTAssertTrue(synced)
                XCTAssertEqual(
                    Set(store.points.map(\.id)),
                    Set([accountAPoint1.id, accountAPoint2.id])
                )
            }

            let localURL = directory.appendingPathComponent("locations-local.sqlite")
            XCTAssertFalse(FileManager.default.fileExists(atPath: localURL.path))

            var hookRan = false
            service.beforeStorageModeCommitForTesting = { @MainActor in
                hookRan = true
                XCTAssertNotNil(store.activeCloudAccountScope)
                XCTAssertEqual(
                    Set(store.points.map(\.id)),
                    Set([accountAPoint1.id, accountAPoint2.id]),
                    "Cloud history must be loaded before GPX quiesce finishes (\(startingMode))"
                )
                backend.currentUserRecordName = "account-b"
                accountChangeCenter.post(name: .CKAccountChanged, object: nil)
                XCTAssertNil(store.activeCloudAccountScope)
                XCTAssertTrue(store.points.isEmpty)
            }

            let switched = await service.updateLocationStorageMode(
                .localOnly,
                dailyGPX: dailyGPX
            )
            XCTAssertTrue(hookRan)
            XCTAssertFalse(
                switched,
                "Account change between read-only pull and commit must abort \(startingMode) -> .localOnly"
            )
            XCTAssertEqual(settings.locationStorageMode, startingMode)
            XCTAssertEqual(store.storageMode, startingMode)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: localURL.path),
                "Aborted storage mode switch must not write an empty locations-local.sqlite (\(startingMode))"
            )
            XCTAssertEqual(
                service.status,
                .unavailable(
                    L10n.format(
                        "更改保存位置失败：%@",
                        TrackStore.AccountScopeError.changed.localizedDescription
                    )
                )
            )
            XCTAssertTrue(
                service.hasActiveSync,
                "Aborting on account change must schedule re-sync for the replacement account"
            )

            // Confirm the GPX transition lane was released cleanly on abort.
            let gpxLaneReleased = await dailyGPX.beginStorageModeTransition()
            XCTAssertTrue(gpxLaneReleased)
            dailyGPX.endStorageModeTransition()

            // Let the scheduled re-sync worker finish binding and loading account B.
            for _ in 0..<400 where service.hasActiveSync {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(service.hasActiveSync)
            XCTAssertEqual(store.activeCloudAccountScope, accountBScope)
            XCTAssertEqual(store.points.map(\.id), [accountBPoint.id])
        }
    }
}

private final class MutableZoneFailureCloudBackend: CloudSyncBackend {
    let containerIdentifier = CloudSyncService.cloudKitContainerIdentifier
    var userName: String
    var recordZonesFailure: Error?
    var recordsFailure: Error?
    var changePageFailure: Error?
    var saveRecordZoneFailure: Error?
    var modifyRecordsFailure: Error?
    var throwsFromRecordsLookup: Bool
    var zoneExists = false
    let legacyRecords: [CKRecord]
    private var savedRecordsByID: [CKRecord.ID: CKRecord] = [:]
    private(set) var modifyRecordCalls = 0
    private(set) var zoneSaveCalls = 0
    private(set) var legacyDefaultZoneQueryCalls = 0

    var savedLocationPointIDs: Set<UUID> {
        Set(savedRecordsByID.keys.compactMap { id in
            guard id.zoneID == CloudSyncService.locationZoneID else { return nil }
            return UUID(uuidString: id.recordName)
        })
    }

    func seedRemoteEstablishedSentinel() {
        let id = CKRecord.ID(
            recordName: CloudSyncService.zoneEstablishedSentinelRecordName,
            zoneID: CKRecordZone.default().zoneID
        )
        savedRecordsByID[id] = CKRecord(recordType: "LocationPoint", recordID: id)
    }

    func seedRemoteLegacyMigrationMarker() {
        let id = CKRecord.ID(
            recordName: CloudSyncService.legacyMigrationMarkerRecordName,
            zoneID: CloudSyncService.locationZoneID
        )
        savedRecordsByID[id] = CKRecord(recordType: "LocationPoint", recordID: id)
    }

    func seedLocationZonePoint(_ point: LocationPoint) {
        let record = CloudSyncService.makeRecord(point, zoneID: CloudSyncService.locationZoneID)
        savedRecordsByID[record.recordID] = record
    }

    init(
        userName: String = "deleted-zone-persist-user",
        recordZonesFailure: Error?,
        recordsFailure: Error?,
        changePageFailure: Error?,
        throwsFromRecordsLookup: Bool = false,
        legacyPoints: [LocationPoint]
    ) {
        self.userName = userName
        self.recordZonesFailure = recordZonesFailure
        self.recordsFailure = recordsFailure
        self.changePageFailure = changePageFailure
        self.throwsFromRecordsLookup = throwsFromRecordsLookup
        self.legacyRecords = legacyPoints.map { point in
            CloudSyncService.makeRecord(point, zoneID: CKRecordZone.default().zoneID)
        }
    }

    func accountStatus() async throws -> CKAccountStatus { .available }
    func userRecordName() async throws -> String { userName }

    func records(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        if throwsFromRecordsLookup,
           let recordsFailure,
           ids.contains(where: { $0.zoneID == CloudSyncService.locationZoneID }) {
            throw recordsFailure
        }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            if id.zoneID == CloudSyncService.locationZoneID, let recordsFailure {
                return (id, .failure(recordsFailure))
            }
            if let existing = savedRecordsByID[id] {
                return (id, .success(existing))
            }
            return (id, .failure(CKError(.unknownItem)))
        })
    }

    func modifyRecords(
        saving records: [CKRecord],
        deleting ids: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> CloudSyncRecordSaveResults {
        modifyRecordCalls += 1
        if let modifyRecordsFailure {
            throw modifyRecordsFailure
        }
        for record in records {
            savedRecordsByID[record.recordID] = record
        }
        return CloudSyncRecordSaveResults(saveResults:
            Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        )
    }

    func recordZones(for ids: [CKRecordZone.ID]) async throws -> [CKRecordZone.ID: Result<CKRecordZone, Error>] {
        if let recordZonesFailure {
            throw recordZonesFailure
        }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            if id == CloudSyncService.locationZoneID && !zoneExists {
                return (id, .failure(CKError(.zoneNotFound)))
            }
            return (id, .success(CKRecordZone(zoneID: id)))
        })
    }

    func saveRecordZone(_ zone: CKRecordZone) async throws -> CloudSyncZoneSaveResults {
        zoneSaveCalls += 1
        if let saveRecordZoneFailure {
            throw saveRecordZoneFailure
        }
        if zone.zoneID == CloudSyncService.locationZoneID {
            zoneExists = true
            recordZonesFailure = nil
            recordsFailure = nil
            changePageFailure = nil
        }
        return CloudSyncZoneSaveResults(saveResults: [zone.zoneID: .success(zone)])
    }

    func isValidChangeTokenData(_ data: Data) -> Bool { true }

    func changePage(since tokenData: Data?, limit: Int) async throws -> CloudSyncChangePage {
        if let changePageFailure {
            throw changePageFailure
        }
        let token = Data("tok-\(userName)".utf8)
        if tokenData == token {
            return CloudSyncChangePage(
                modificationResultsByID: [:],
                deletions: [],
                tokenData: token,
                moreComing: false
            )
        }
        let zoneRecords = savedRecordsByID.values.filter {
            $0.recordID.zoneID == CloudSyncService.locationZoneID
        }
        return CloudSyncChangePage(
            modificationResultsByID: Dictionary(
                uniqueKeysWithValues: zoneRecords.map { ($0.recordID, .success($0)) }
            ),
            deletions: [],
            tokenData: token,
            moreComing: false
        )
    }

    func queryPage(
        inZoneWith zoneID: CKRecordZone.ID?,
        cursorData: Data?,
        limit: Int
    ) async throws -> CloudSyncQueryPage {
        if let zoneID {
            if let changePageFailure {
                throw changePageFailure
            }
            guard zoneExists else {
                throw CKError(.zoneNotFound)
            }
            let zoneRecords = savedRecordsByID.values.filter { $0.recordID.zoneID == zoneID }
            return CloudSyncQueryPage(
                matchResults: zoneRecords.map { ($0.recordID, .success($0)) },
                cursorData: nil
            )
        }
        legacyDefaultZoneQueryCalls += 1
        return CloudSyncQueryPage(
            matchResults: legacyRecords.map { ($0.recordID, .success($0)) },
            cursorData: nil
        )
    }

    func subscriptionConfiguration() async throws -> CloudSyncService.LocationSubscriptionConfiguration? {
        CloudSyncService.requiredLocationSubscriptionConfiguration
    }

    func deleteSubscription() async throws {}
    func saveSubscription() async throws {}
}

private final class SwitchableAccountCloudBackend: CloudSyncBackend {
    let containerIdentifier = CloudSyncService.cloudKitContainerIdentifier
    var currentUserRecordName: String
    var pointsByUser: [String: [LocationPoint]]

    init(
        currentUserRecordName: String,
        pointsByUser: [String: [LocationPoint]]
    ) {
        self.currentUserRecordName = currentUserRecordName
        self.pointsByUser = pointsByUser
    }

    func accountStatus() async throws -> CKAccountStatus { .available }
    func userRecordName() async throws -> String { currentUserRecordName }

    func records(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            if (id.zoneID == CloudSyncService.locationZoneID
                    && id.recordName == CloudSyncService.legacyMigrationMarkerRecordName)
                || (id.zoneID == CKRecordZone.default().zoneID
                    && id.recordName == CloudSyncService.zoneEstablishedSentinelRecordName) {
                return (id, .success(CKRecord(recordType: "LocationPoint", recordID: id)))
            }
            return (id, .failure(CKError(.unknownItem)))
        })
    }

    func modifyRecords(
        saving records: [CKRecord],
        deleting ids: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> CloudSyncRecordSaveResults {
        CloudSyncRecordSaveResults(saveResults:
            Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        )
    }

    func recordZones(for ids: [CKRecordZone.ID]) async throws -> [CKRecordZone.ID: Result<CKRecordZone, Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, .success(CKRecordZone(zoneID: id)))
        })
    }

    func saveRecordZone(_ zone: CKRecordZone) async throws -> CloudSyncZoneSaveResults {
        CloudSyncZoneSaveResults(saveResults: [zone.zoneID: .success(zone)])
    }

    func isValidChangeTokenData(_ data: Data) -> Bool { true }

    func changePage(since tokenData: Data?, limit: Int) async throws -> CloudSyncChangePage {
        let user = currentUserRecordName
        let token = Data("token-\(user)".utf8)
        if tokenData == token {
            return CloudSyncChangePage(
                modificationResultsByID: [:],
                deletions: [],
                tokenData: token,
                moreComing: false
            )
        }
        let records = (pointsByUser[user] ?? []).map { point in
            CloudSyncService.makeRecord(point, zoneID: CloudSyncService.locationZoneID)
        }
        return CloudSyncChangePage(
            modificationResultsByID: Dictionary(
                uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) }
            ),
            deletions: [],
            tokenData: token,
            moreComing: false
        )
    }

    func queryPage(
        inZoneWith zoneID: CKRecordZone.ID?,
        cursorData: Data?,
        limit: Int
    ) async throws -> CloudSyncQueryPage {
        CloudSyncQueryPage(matchResults: [], cursorData: nil)
    }

    func subscriptionConfiguration() async throws -> CloudSyncService.LocationSubscriptionConfiguration? {
        CloudSyncService.requiredLocationSubscriptionConfiguration
    }

    func deleteSubscription() async throws {}
    func saveSubscription() async throws {}
}

private final class MissingZoneReadOnlyPullCloudBackend: CloudSyncBackend {
    let containerIdentifier = CloudSyncService.cloudKitContainerIdentifier
    let zoneFailure: CKError
    let throwsFromRecordsLookup: Bool
    let legacyRecords: [CKRecord]
    private(set) var modifyRecordCalls = 0
    private(set) var zoneSaveCalls = 0

    init(
        zoneFailure: CKError,
        throwsFromRecordsLookup: Bool,
        legacyPoints: [LocationPoint]
    ) {
        self.zoneFailure = zoneFailure
        self.throwsFromRecordsLookup = throwsFromRecordsLookup
        self.legacyRecords = legacyPoints.map { point in
            let id = CKRecord.ID(
                recordName: point.id.uuidString,
                zoneID: CKRecordZone.default().zoneID
            )
            let record = CKRecord(recordType: "LocationPoint", recordID: id)
            record["timestamp"] = point.timestamp as CKRecordValue
            record["latitude"] = point.latitude
            record["longitude"] = point.longitude
            record["altitude"] = point.altitude
            record["accuracy"] = point.horizontalAccuracy
            record["source"] = point.source.rawValue as CKRecordValue
            return record
        }
    }

    func accountStatus() async throws -> CKAccountStatus { .available }
    func userRecordName() async throws -> String { "missing-zone-exit-user" }

    func records(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        if throwsFromRecordsLookup,
           ids.contains(where: { $0.zoneID == CloudSyncService.locationZoneID }) {
            throw zoneFailure
        }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            if id.zoneID == CloudSyncService.locationZoneID {
                return (id, .failure(zoneFailure))
            }
            return (id, .failure(CKError(.unknownItem)))
        })
    }

    func modifyRecords(
        saving records: [CKRecord],
        deleting ids: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> CloudSyncRecordSaveResults {
        modifyRecordCalls += 1
        return CloudSyncRecordSaveResults(saveResults:
            Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        )
    }

    func recordZones(for ids: [CKRecordZone.ID]) async throws -> [CKRecordZone.ID: Result<CKRecordZone, Error>] {
        throw zoneFailure
    }

    func saveRecordZone(_ zone: CKRecordZone) async throws -> CloudSyncZoneSaveResults {
        zoneSaveCalls += 1
        return CloudSyncZoneSaveResults(saveResults: [zone.zoneID: .success(zone)])
    }

    func isValidChangeTokenData(_ data: Data) -> Bool { true }

    func changePage(since tokenData: Data?, limit: Int) async throws -> CloudSyncChangePage {
        throw zoneFailure
    }

    func queryPage(
        inZoneWith zoneID: CKRecordZone.ID?,
        cursorData: Data?,
        limit: Int
    ) async throws -> CloudSyncQueryPage {
        guard zoneID == nil else { throw zoneFailure }
        return CloudSyncQueryPage(
            matchResults: legacyRecords.map { ($0.recordID, .success($0)) },
            cursorData: nil
        )
    }

    func subscriptionConfiguration() async throws -> CloudSyncService.LocationSubscriptionConfiguration? {
        nil
    }

    func deleteSubscription() async throws {}
    func saveSubscription() async throws {}
}
