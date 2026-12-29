import XCTest
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import AVFoundation
@testable import ShutterMap

/// AVFoundation must read the video from the installed test bundle, not an
/// absolute source-checkout path outside the iOS test host's sandbox.
enum ReviewSampleTestResources {
    static func videoURL(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        try XCTUnwrap(
            Bundle(for: CaptureTimeZoneRegressionTests.self).url(
                forResource: "ShutterMap-Review-Sample-Video", withExtension: "mov"
            ),
            "The review sample video must be included in the ShutterMapTests resource bundle.",
            file: file, line: line
        )
    }
}

@MainActor
final class CaptureTimeZoneRegressionTests: XCTestCase {
    func testPhotosAroundCoincidentFixesWriteTheMostPreciseCoordinates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let coarse = LocationPoint(timestamp: time, latitude: 45, longitude: 126,
            horizontalAccuracy: 800, source: .importedGPX)
        let precise = LocationPoint(timestamp: time, latitude: 45, longitude: 126.01,
            horizontalAccuracy: 5, source: .timedGPS)
        let legacyZero = LocationPoint(timestamp: time, latitude: 45, longitude: 126.02,
            horizontalAccuracy: 0, source: .importedGPX)
        let unreported = LocationPoint(timestamp: time, latitude: 45, longitude: 126.03,
            horizontalAccuracy: nil, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        var urls: [URL] = []
        var captureDates: [URL: Date] = [:]
        for (index, offset) in [-0.1, 0.0, 0.1].enumerated() {
            let url = root.appendingPathComponent("capture-\(index).jpg")
            try await clockReimportImage(at: url, type: .jpeg)
            urls.append(url)
            captureDates[url] = time.addingTimeInterval(offset)
        }
        let results = await PhotoMetadataService.shared.process(urls: urls, points: [coarse, precise, legacyZero, unreported],
            profile: profile, fallbackCaptureDates: captureDates, preferFallbackCaptureDates: Set(urls),
            outputDirectory: root)
        XCTAssertEqual(results.count, urls.count)
        for result in results {
            guard case .success(let copy?, let matched, _, _, true, .photo) = result.outcome else {
                return XCTFail("Expected a geotagged JPEG: \(result.outcome)")
            }
            XCTAssertEqual(matched.id, precise.id)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let gps = try XCTUnwrap(properties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
            let longitude = try XCTUnwrap(gps[kCGImagePropertyGPSLongitude] as? NSNumber)
            XCTAssertEqual(longitude.doubleValue, precise.longitude, accuracy: 0.000001)
        }
    }

    func testCoincidentMatchingRetainsEarlierTimeRangeAndStableIdentityRules() {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let first = LocationPoint(timestamp: time, latitude: 45, longitude: 126,
            horizontalAccuracy: 50, source: .importedGPX)
        let second = LocationPoint(timestamp: time, latitude: 45, longitude: 126.01,
            horizontalAccuracy: 50, source: .timedGPS)
        let later = LocationPoint(timestamp: time.addingTimeInterval(2), latitude: 45, longitude: 126.02,
            horizontalAccuracy: 1, source: .timedGPS)
        let expected = first.id.uuidString < second.id.uuidString ? first : second
        for points in [[first, second, later], [second, first, later]] {
            for offset in [-1.0, 0, 1] {
                XCTAssertEqual(LocationPoint.nearest(to: time.addingTimeInterval(offset), in: points,
                    maximumInterval: 1)?.id, expected.id)
            }
            XCTAssertEqual(LocationPoint.nearest(to: time.addingTimeInterval(1.1), in: points,
                maximumInterval: 1)?.id, later.id)
            XCTAssertNil(LocationPoint.nearest(to: time.addingTimeInterval(-1.1), in: points, maximumInterval: 1))
        }
    }

    func testTimeZoneSelectionPreservesTrackContentWhenTheCivilDateWasSkipped() throws {
        let formatter = ISO8601DateFormatter()
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let apia = try XCTUnwrap(TimeZone(identifier: "Pacific/Apia"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var apiaCalendar = calendar
        apiaCalendar.timeZone = apia
        let selected = try XCTUnwrap(formatter.date(from: "2011-12-30T00:00:00Z"))
        let originalPoint = LocationPoint(
            timestamp: try XCTUnwrap(formatter.date(from: "2011-12-30T00:30:00Z")),
            latitude: -13.833, longitude: -171.75, horizontalAccuracy: 5, source: .importedGPX)
        let originalTrack = DayTrack(day: selected, points: [originalPoint])
        let containingDay = apiaCalendar.startOfDay(for: originalPoint.timestamp)
        let unrelatedDay = apiaCalendar.startOfDay(for:
            try XCTUnwrap(formatter.date(from: "2011-12-30T12:00:00Z")))
        XCTAssertEqual(apiaCalendar.component(.day, from: containingDay), 29)
        XCTAssertEqual(apiaCalendar.component(.day, from: unrelatedDay), 31)

        XCTAssertNil(TrackSelectionPolicy.rebasedCalendarDay(
            selected, from: utc, to: apia, calendar: calendar),
            "Apia skipped December 30 entirely; rebuilding that civil date must not choose December 31.")
        XCTAssertEqual(TrackSelectionPolicy.reconciledSelectionAfterTimeZoneChange(
            current: selected, previousTrack: originalTrack,
            trackIDs: [containingDay, unrelatedDay], previousTimeZone: utc,
            currentTimeZone: apia, calendar: calendar), containingDay,
            "The old track's actual content must win over an unrelated normalized date.")
        XCTAssertEqual(originalTrack.points, [originalPoint], "Changing selection must not rewrite observations.")
    }

    func testTimeZoneSelectionKeepsExistingCivilDatesErasAndLeapMonths() throws {
        let formatter = ISO8601DateFormatter()
        let cases: [(Calendar.Identifier, String, String, String)] = [
            (.gregorian, "UTC", "Pacific/Apia", "2011-12-31T00:00:00Z"),
            (.gregorian, "Asia/Shanghai", "America/Los_Angeles", "2026-09-01T04:00:00Z"),
            (.gregorian, "America/New_York", "Australia/Lord_Howe", "2026-11-01T12:00:00Z"),
            (.chinese, "Asia/Shanghai", "America/Los_Angeles", "2025-07-30T12:00:00Z"),
            (.japanese, "Asia/Shanghai", "America/Los_Angeles", "2019-04-30T04:00:00Z")
        ]
        let fields: Set<Calendar.Component> = [.era, .year, .month, .day, .isLeapMonth]
        for (identifier, previousZone, currentZone, timestamp) in cases {
            let previous = try XCTUnwrap(TimeZone(identifier: previousZone))
            let current = try XCTUnwrap(TimeZone(identifier: currentZone))
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = previous
            let selected = calendar.startOfDay(for: try XCTUnwrap(formatter.date(from: timestamp)))
            let before = calendar.dateComponents(fields, from: selected)
            var currentCalendar = calendar
            currentCalendar.timeZone = current
            let rebased = try XCTUnwrap(TrackSelectionPolicy.rebasedCalendarDay(
                selected, from: previous, to: current, calendar: calendar), timestamp)
            let after = currentCalendar.dateComponents(fields, from: rebased)
            XCTAssertEqual(after.era, before.era, timestamp)
            XCTAssertEqual(after.year, before.year, timestamp)
            XCTAssertEqual(after.month, before.month, timestamp)
            XCTAssertEqual(after.day, before.day, timestamp)
            XCTAssertEqual(after.isLeapMonth ?? false, before.isLeapMonth ?? false, timestamp)
            XCTAssertEqual(TrackSelectionPolicy.reconciledSelectionAfterTimeZoneChange(
                current: selected, previousTrack: nil, trackIDs: [rebased],
                previousTimeZone: previous, currentTimeZone: current, calendar: calendar), rebased)
        }
    }

    func testCameraTimeZoneSearchAcceptsKeyboardAndDisplayMinusForOffsets() {
        let winterDate = Date(timeIntervalSince1970: 1_704_067_200)
        let identifiers = ["America/Bogota", "America/St_Johns", "Asia/Kathmandu"]
        for query in ["UTC-5", "UTC−5", " utc-5 "] {
            XCTAssertEqual(identifiers.filter {
                TimeZoneDisplay.matchesSearchQuery(query, for: $0, at: winterDate)
            }, ["America/Bogota"], "A keyboard minus must find the displayed negative offset")
        }
        for query in ["UTC-3:30", "UTC−3:30"] {
            XCTAssertEqual(identifiers.filter {
                TimeZoneDisplay.matchesSearchQuery(query, for: $0, at: winterDate)
            }, ["America/St_Johns"], "Minute offsets must retain their sign and minutes")
        }
        XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
            "UTC-5:30", for: "America/Bogota", at: winterDate
        ))
        XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
            "UTC+3:30", for: "America/St_Johns", at: winterDate
        ))
    }

    func testCameraTimeZoneSearchKeepsNamesIdentifiersAndPositiveOffsets() {
        let winterDate = Date(timeIntervalSince1970: 1_704_067_200)
        for query in ["bogota", "america/bogota"] {
            XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
                query, for: "America/Bogota", at: winterDate
            ))
        }
        XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
            "port-au-prince", for: "America/Port-au-Prince", at: winterDate
        ), "Hyphens in city names must not be treated as offset signs")
        let standardName = TimeZoneDisplay.standardName(for: "Asia/Kathmandu")
        XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
            standardName, for: "Asia/Kathmandu", at: winterDate
        ))
        XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
            "UTC+5:45", for: "Asia/Kathmandu", at: winterDate
        ))
        XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
            "UTC-5:45", for: "Asia/Kathmandu", at: winterDate
        ))
        XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
            "UTC-5", for: "America/Bogota", stableSearchText: "Cached city name", at: winterDate
        ), "The picker's cached city text must still fall through to offset matching")
    }

    func testCameraTimeZoneSearchAcceptsFullOffsetWithoutIncludingFractionalNeighbours() {
        let winter = Date(timeIntervalSince1970: 1_704_067_200)
        let summer = Date(timeIntervalSince1970: 1_719_792_000)
        func matches(_ query: String, _ zone: String, _ date: Date) -> Bool {
            TimeZoneDisplay.matchesSearchQuery(query, for: zone, stableSearchText: "Cached city", at: date)
        }
        XCTAssertTrue(matches(" utc+08:00 ", "Asia/Shanghai", winter))
        XCTAssertTrue(matches("UTC+8:00", "Asia/Shanghai", winter))
        XCTAssertFalse(matches("UTC+08:00", "Australia/Eucla", winter))
        XCTAssertTrue(matches("UTC+０５:４５", "Asia/Kathmandu", winter))
        XCTAssertFalse(matches("UTC+05:00", "Asia/Kathmandu", winter))
        XCTAssertTrue(matches("UTC-03:30", "America/St_Johns", winter))
        XCTAssertFalse(matches("UTC-03:30", "America/St_Johns", summer))
    }

    func testCameraTimeZoneSearchAcceptsUnicodeDecimalDigitsInOffsets() {
        let winterDate = Date(timeIntervalSince1970: 1_704_067_200)
        let digitSets = [
            "0123456789", "٠١٢٣٤٥٦٧٨٩", "۰۱۲۳۴۵۶۷۸۹", "０１２３４５６７８９",
            "०१२३४५६७८९", "๐๑๒๓๔๕๖๗๘๙", "𝟘𝟙𝟚𝟛𝟜𝟝𝟞𝟟𝟠𝟡"
        ]
        let samples = [
            ("UTC+3", "Asia/Riyadh"),
            ("UTC-5", "America/Bogota"),
            ("UTC−5", "America/Bogota"),
            ("UTC+3:30", "Asia/Tehran"),
            ("UTC-3:30", "America/St_Johns"),
            ("UTC+5:45", "Asia/Kathmandu")
        ]
        for digitSet in digitSets {
            let digits = Array(digitSet)
            for (asciiQuery, identifier) in samples {
                let query = String(asciiQuery.map { character in
                    character.wholeNumberValue.map { digits[$0] } ?? character
                })
                XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
                    query, for: identifier, stableSearchText: "Cached city name", at: winterDate
                ), "Offset search must accept decimal digits in \(query)")
            }
        }
        for query in ["UTC-٣", "UTC−۳", "UTC+٣:٣٠", "UTC+۳:۳۰", "UTC+３:３０"] {
            XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
                query, for: "Asia/Riyadh", at: winterDate
            ), "Digit normalization must preserve the offset's sign and minutes")
        }
    }

    func testCameraTimeZoneDigitNormalizationDoesNotRewriteNamesOrOtherNumbers() {
        let winterDate = Date(timeIntervalSince1970: 1_704_067_200)
        XCTAssertTrue(TimeZoneDisplay.matchesSearchQuery(
            "地区٣", for: "Asia/Riyadh", stableSearchText: "地区٣", at: winterDate
        ))
        XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
            "地区٣", for: "Asia/Riyadh", stableSearchText: "地区3", at: winterDate
        ), "Only offset matching may normalize digits in a search query")
        for query in ["UTC+³", "UTC+Ⅲ", "UTC+③", "UTC+三", "UTC+½"] {
            XCTAssertFalse(TimeZoneDisplay.matchesSearchQuery(
                query, for: "Asia/Riyadh", at: winterDate
            ), "An offset may use decimal digits, not every Unicode numeric character")
        }
    }

    func testPhotoFilesystemDatesDoNotAccumulateClockCorrectionOnReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        for type in [UTType.jpeg, .png] {
            for clock in [-3_600, 0, 3_600] {
                let source = root.appendingPathComponent("filesystem-\(clock)." + (type.preferredFilenameExtension ?? "jpg"))
                try await clockReimportImage(at: source, type: type)
                try FileManager.default.setAttributes([.creationDate: sourceDate, .modificationDate: sourceDate],
                    ofItemAtPath: source.path)
                try assertMissingEmbeddedPhotoDate(at: source)
                try await assertStableClockCorrectionOnReimport(source, sourceDate: sourceDate,
                    clock: clock, kind: .photo, output: root)
            }
        }
    }

    func testClearedPhotoCopiesKeepFilesystemDatesThroughClockCorrectedReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        for type in [UTType.jpeg, .png, .heic, .tiff] {
            for clock in [-3_600, 3_600] {
                let source = root.appendingPathComponent("clear-filesystem-\(clock)."
                    + (type.preferredFilenameExtension ?? "jpg"))
                try await clockReimportImage(at: source, type: type)
                try FileManager.default.setAttributes([.creationDate: sourceDate, .modificationDate: sourceDate],
                    ofItemAtPath: source.path)
                try assertMissingEmbeddedPhotoDate(at: source)
                try await assertStableClockCorrectionAfterClearing(source, sourceDate: sourceDate,
                    clock: clock, kind: .photo, output: root)
            }
        }
    }

    func testClearedPhotoCopiesPreserveEmbeddedCaptureDateAndOffset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        for clock in [-3_600, 3_600] {
            let source = root.appendingPathComponent("clear-embedded-\(clock).jpg")
            try await clockReimportImage(at: source, type: .jpeg, properties: [
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: "2023:11:14 22:13:20",
                    kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
                ]
            ])
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                ofItemAtPath: source.path)
            try await assertStableClockCorrectionAfterClearing(source, sourceDate: sourceDate,
                clock: clock, kind: .photo, output: root, expectsEmbeddedPhotoDate: true)
        }
    }

    func testEmbeddedAndLibraryCaptureDatesRemainUncorrectedInExportedCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        let temporaryFileDate = Date(timeIntervalSince1970: 1_600_000_000)
        for clock in [-3_600, 3_600] {
            let embedded = root.appendingPathComponent("embedded-\(clock).jpg")
            try await clockReimportImage(at: embedded, type: .jpeg, properties: [
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: "2023:11:14 22:13:20",
                    kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
                ]
            ])
            try FileManager.default.setAttributes([.creationDate: temporaryFileDate], ofItemAtPath: embedded.path)
            try await assertStableClockCorrectionOnReimport(embedded, sourceDate: sourceDate,
                clock: clock, kind: .photo, output: root, expectsEmbeddedPhotoDate: true)

            // A Photos provider's temporary file has a different filesystem
            // date. Its absolute library date must survive the first export.
            let provider = root.appendingPathComponent("provider-\(clock).jpg")
            try await clockReimportImage(at: provider, type: .jpeg)
            try FileManager.default.setAttributes([.creationDate: temporaryFileDate], ofItemAtPath: provider.path)
            try await assertStableClockCorrectionOnReimport(provider, sourceDate: sourceDate,
                clock: clock, kind: .photo, output: root, preferredFallbackDate: sourceDate)

            // Resource exports receive an already absolute Photos date, not
            // the corrected matching date. Do not subtract the offset here.
            let profile = clockReimportProfile(clock)
            let point = LocationPoint(timestamp: sourceDate.addingTimeInterval(Double(clock)),
                latitude: 31.2, longitude: 121.4, horizontalAccuracy: 8, source: .importedGPX)
            let libraryCopy = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: provider, originalFilename: "library-\(clock).jpg", point: point,
                captureDate: sourceDate, profile: profile, outputDirectory: root)
            try await assertStableClockCorrectionOnReimport(libraryCopy, sourceDate: sourceDate,
                clock: clock, kind: .photo, output: root)
        }
    }

    func testVideoFilesystemDatesDoNotAccumulateClockCorrectionOnReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (type, ext) in [(AVFileType.mov, "mov"), (.mp4, "mp4")] {
            let source = root.appendingPathComponent("filesystem-video.\(ext)")
            try await clockReimportVideo(from: sample, to: source, type: type)
            let commonMetadata = try await AVURLAsset(url: source).load(.commonMetadata)
            XCTAssertTrue(AVMetadataItem.metadataItems(from: commonMetadata,
                filteredByIdentifier: .commonIdentifierCreationDate).isEmpty,
                "The video must exercise filesystem-date fallback")
            let embeddedCreation = try await AVURLAsset(url: source).load(.creationDate)
            XCTAssertNil(embeddedCreation, "Filesystem-only fixtures must also have no movie-header date")
            try FileManager.default.setAttributes([.creationDate: sourceDate, .modificationDate: sourceDate],
                ofItemAtPath: source.path)
            for clock in [-3_600, 0, 3_600] {
                try await assertStableClockCorrectionOnReimport(source, sourceDate: sourceDate,
                    clock: clock, kind: .video, output: root)
            }
        }
    }

    func testClearedVideoCopiesKeepFilesystemDatesThroughClockCorrectedReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (type, ext) in [(AVFileType.mov, "mov"), (.mp4, "mp4")] {
            let source = root.appendingPathComponent("clear-filesystem-video.\(ext)")
            try await clockReimportVideo(from: sample, to: source, type: type)
            let commonMetadata = try await AVURLAsset(url: source).load(.commonMetadata)
            XCTAssertTrue(AVMetadataItem.metadataItems(from: commonMetadata,
                filteredByIdentifier: .commonIdentifierCreationDate).isEmpty,
                "The video must exercise filesystem-date fallback")
            let embeddedCreation = try await AVURLAsset(url: source).load(.creationDate)
            XCTAssertNil(embeddedCreation, "Filesystem-only fixtures must also have no movie-header date")
            try FileManager.default.setAttributes([.creationDate: sourceDate, .modificationDate: sourceDate],
                ofItemAtPath: source.path)
            for clock in [-3_600, 3_600] {
                try await assertStableClockCorrectionAfterClearing(source, sourceDate: sourceDate,
                    clock: clock, kind: .video, output: root)
            }
        }
    }

    func testMixedCaptureDateSourcesKeepTheirOwnTimesThroughReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["embedded", "filesystem", "provider"].map { root.appendingPathComponent($0 + ".jpg") }
        let dates = (0..<3).map { Date(timeIntervalSince1970: 1_700_000_000 + Double($0) * 86_400) }
        try await clockReimportImage(at: urls[0], type: .jpeg, properties: [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2023:11:14 22:13:20",
                kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
            ]
        ])
        try await clockReimportImage(at: urls[1], type: .jpeg)
        try await clockReimportImage(at: urls[2], type: .jpeg)
        for (index, url) in urls.enumerated() {
            try FileManager.default.setAttributes([.creationDate: index == 1 ? dates[index]
                : Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: url.path)
        }
        let originals = try urls.map { try Data(contentsOf: $0) }
        let clock = 3_600
        let points = dates.enumerated().map { index, date in
            LocationPoint(timestamp: date.addingTimeInterval(Double(clock)),
                latitude: Double(30 + index), longitude: 120, horizontalAccuracy: 8, source: .importedGPX)
        }
        var inputs = urls
        for round in 0..<2 {
            let results = await PhotoMetadataService.shared.process(urls: inputs, points: points,
                profile: clockReimportProfile(clock),
                fallbackCaptureDates: round == 0 ? [urls[2]: dates[2]] : [:],
                preferFallbackCaptureDates: round == 0 ? [urls[2]] : [], outputDirectory: root)
            XCTAssertEqual(results.count, 3)
            var copies: [URL] = []
            for (index, result) in results.enumerated() {
                guard case .success(let copy?, let matched, let captured, _, true, .photo) = result.outcome else {
                    return XCTFail("Mixed batch round \(round): \(result.outcome)")
                }
                XCTAssertEqual(matched.id, points[index].id)
                XCTAssertEqual(captured, points[index].timestamp)
                let fileDate = try XCTUnwrap(copy.resourceValues(forKeys: [.creationDateKey]).creationDate)
                XCTAssertEqual(fileDate.timeIntervalSince1970, dates[index].timeIntervalSince1970, accuracy: 0.001)
                copies.append(copy)
            }
            inputs = copies
        }
        for (url, bytes) in zip(urls, originals) { XCTAssertEqual(try Data(contentsOf: url), bytes) }
    }

    func testClockCorrectionKeepsCameraDateButUsesCorrectedCopyrightYear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("new-year.jpg")
        try await clockReimportImage(at: source, type: .jpeg, properties: [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2023:12:31 23:30:00",
                kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
            ]
        ])
        let originalDate = Date(timeIntervalSince1970: 1_704_065_400)
        let correctedDate = originalDate.addingTimeInterval(3_600)
        let point = LocationPoint(timestamp: correctedDate, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 3_600, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, outputDirectory: root)
        let result = try XCTUnwrap(results.first)
        guard case .success(let copy?, _, let captured, _, true, .photo) = result.outcome else {
            return XCTFail("Clock-corrected copyright: \(result.outcome)")
        }
        XCTAssertEqual(captured, correctedDate)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
        let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2023:12:31 23:30:00")
        let tiff = try XCTUnwrap(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        XCTAssertEqual(tiff[kCGImagePropertyTIFFCopyright] as? String, profile.copyrightNotice(for: correctedDate))
        let fileDate = try XCTUnwrap(copy.resourceValues(forKeys: [.creationDateKey]).creationDate)
        XCTAssertEqual(fileDate, originalDate)
    }

    func testLibraryResourceClockCorrectionUsesSameCopyrightYearAndPreservesCaptureTime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        for (name, epoch, clock, exifDate) in [
            ("positive", 1_704_065_400.0, 3_600, "2023:12:31 23:30:00"),
            ("negative", 1_704_069_000.0, -3_600, "2024:01:01 00:30:00"),
            ("zero", 1_704_065_400.0, 0, "2023:12:31 23:30:00")
        ] {
            let sourceDate = Date(timeIntervalSince1970: epoch)
            let correctedDate = sourceDate.addingTimeInterval(Double(clock))
            let point = LocationPoint(timestamp: correctedDate, latitude: 31.2, longitude: 121.4,
                horizontalAccuracy: 8, source: .importedGPX)
            let profile = MetadataProfile(author: "QA", email: "", website: "", copyrightOverride: "",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: clock, maxMatchInterval: 1)
            let expectedCopyright = profile.copyrightNotice(for: correctedDate)
            for ext in ["jpg", "mov", "mp4"] {
                let source = root.appendingPathComponent("\(name).\(ext)")
                if ext == "jpg" {
                    try await clockReimportImage(at: source, type: .jpeg, properties: [
                        kCGImagePropertyExifDictionary: [
                            kCGImagePropertyExifDateTimeOriginal: exifDate,
                            kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
                        ]
                    ])
                } else {
                    try await clockReimportVideo(from: sample, to: source, type: ext == "mov" ? .mov : .mp4)
                }
                try FileManager.default.setAttributes([.creationDate: sourceDate], ofItemAtPath: source.path)
                let originalBytes = try Data(contentsOf: source)
                let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                    profile: profile, outputDirectory: root)
                let result = try XCTUnwrap(results.first)
                guard case .success(let fileCopy?, _, let captured, _, true, _) = result.outcome else {
                    return XCTFail("File copyright \(name) \(ext): \(result.outcome)")
                }
                XCTAssertEqual(captured, correctedDate)
                // The library resource API receives Photos' uncorrected
                // absolute date, independent of its provider file's date.
                let libraryCopy = try await PhotoMetadataService.shared.writeLibraryResource(
                    sourceURL: source, originalFilename: "library-\(name).\(ext)", point: point,
                    captureDate: sourceDate, profile: profile, outputDirectory: root)
                for copy in [fileCopy, libraryCopy] {
                    let fileDate = try XCTUnwrap(copy.resourceValues(forKeys: [.creationDateKey]).creationDate)
                    XCTAssertEqual(fileDate, sourceDate, "Copyright correction must not change file time")
                    if ext == "jpg" {
                        let image = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
                        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
                        let tiff = try XCTUnwrap(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
                        XCTAssertEqual(tiff[kCGImagePropertyTIFFCopyright] as? String, expectedCopyright)
                        let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
                        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, exifDate)
                        XCTAssertEqual(exif[kCGImagePropertyExifOffsetTimeOriginal] as? String, "+00:00")
                    } else {
                        let metadata = try await AVURLAsset(url: copy).load(.metadata)
                        var copyrightValues: [String] = []
                        for item in metadata where VideoWrittenMetadata.field(for: item.identifier) == .copyright {
                            if let value = try await item.load(.stringValue) { copyrightValues.append(value) }
                        }
                        XCTAssertEqual(copyrightValues, [expectedCopyright])
                    }
                }
                let reimported = await PhotoMetadataService.shared.process(urls: [libraryCopy], points: [point],
                    profile: profile, outputDirectory: root)
                let reimportedResult = try XCTUnwrap(reimported.first)
                guard case .success(_, let matched, let date, let difference, true, _) = reimportedResult.outcome else {
                    return XCTFail("Library copyright reimport \(name) \(ext): \(reimportedResult.outcome)")
                }
                XCTAssertEqual(matched.id, point.id)
                XCTAssertEqual(date, correctedDate)
                XCTAssertEqual(difference, 0, accuracy: 0.001)
                XCTAssertEqual(try Data(contentsOf: source), originalBytes)
            }
        }
    }

    func testGPSOnlyMOVCanClearLocationAndAllWithoutChangingVideo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        let source = root.appendingPathComponent("gps-only-source.mov")
        try await clockReimportVideo(from: sample, to: source, type: .mov)
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.creationDate: sourceDate], ofItemAtPath: source.path)
        let originalBytes = try Data(contentsOf: source)
        let originalSamples = try await compressedVideoSignature(at: source)
        XCTAssertGreaterThan(originalSamples.sampleCount, 0, "The source must contain actual compressed video samples")
        let point = LocationPoint(timestamp: sourceDate, latitude: 30, longitude: 120,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = clockReimportProfile(0)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, outputDirectory: root)
        let result = try XCTUnwrap(results.first)
        guard case .success(let tagged?, _, _, _, true, .video) = result.outcome else {
            return XCTFail("GPS-only MOV write: \(result.outcome)")
        }
        let writtenMetadata = try await AVURLAsset(url: tagged).load(.metadata)
        XCTAssertEqual(writtenMetadata.count, 1, "This must exercise clearing to an empty metadata array")
        XCTAssertTrue(writtenMetadata.allSatisfy { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) })
        let taggedSamples = try await compressedVideoSignature(at: tagged)
        XCTAssertEqual(taggedSamples, originalSamples)
        for withXMP in [false, true] {
            for scope in [PhotoMetadataClearScope.location, .all] {
                let input = root.appendingPathComponent("clear-\(withXMP)-\(scope.rawValue).mov")
                try FileManager.default.copyItem(at: tagged, to: input)
                try FileManager.default.setAttributes([.creationDate: sourceDate], ofItemAtPath: input.path)
                if withXMP {
                    let packet = Data("""
                    <x:xmpmeta xmlns:x="adobe:ns:meta/">
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/audit/"
                      xmlns:exif="http://ns.adobe.com/exif/1.0/" audit:Marker="keep this camera field"
                      exif:GPSLatitude="30,0N" exif:GPSLongitude="120,0E"/>
                    </rdf:RDF></x:xmpmeta>
                    """.utf8)
                    try VideoXMPBox.install(packet, at: input)
                }
                let inputBytes = try Data(contentsOf: input)
                let cleared = await PhotoMetadataService.shared.clearLocations(urls: [input], scope: scope,
                    fileReplacementURLs: [input], outputDirectory: root)
                let clearedResult = try XCTUnwrap(cleared.first)
                guard case .success(let output, .video) = clearedResult.outcome else {
                    return XCTFail("GPS-only MOV clear \(scope) XMP=\(withXMP): \(clearedResult.outcome)")
                }
                XCTAssertEqual(clearedResult.clearSummary?.hadLocation, true)
                XCTAssertEqual(clearedResult.clearSummary?.hadWrittenInformation, false)
                let remaining = try await AVURLAsset(url: output).load(.metadata)
                XCTAssertTrue(remaining.isEmpty)
                let clearedSamples = try await compressedVideoSignature(at: output)
                XCTAssertEqual(clearedSamples, originalSamples)
                XCTAssertEqual(try Data(contentsOf: input), inputBytes, "Verification must not change the input")
                if withXMP {
                    let packet = try XCTUnwrap(VideoXMPBox.read(at: output))
                    let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "audit:Marker" as CFString) as String?,
                        "keep this camera field")
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(metadata, nil, "exif:GPSLatitude" as CFString))
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(metadata, nil, "exif:GPSLongitude" as CFString))
                }
                // Exercise the same verified replacement as the file UI,
                // which preserves the original filesystem capture date.
                try await PhotoMetadataService.shared.replaceOriginalFile(at: input, with: output,
                    expectedFingerprint: clearedResult.sourceFingerprint)
                let date = try XCTUnwrap(input.resourceValues(forKeys: [.creationDateKey]).creationDate)
                XCTAssertEqual(date, sourceDate)
                let reimported = await PhotoMetadataService.shared.process(urls: [input], points: [point],
                    profile: profile, outputDirectory: root)
                let reimportedResult = try XCTUnwrap(reimported.first)
                guard case .success(_, let matched, let captured, _, true, .video) = reimportedResult.outcome else {
                    return XCTFail("Cleared MOV reimport: \(reimportedResult.outcome)")
                }
                XCTAssertEqual(matched.id, point.id)
                XCTAssertEqual(captured, sourceDate)
            }
        }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testEmbeddedOffsetsMatchGPXWithoutLibraryDateHints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let cases: [(String, CFString, CFString, String?, String, Int)] = [
            ("west", kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, "-05:00", "2021-04-11T20:47:53Z", 0),
            ("east", kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, "+05:45", "2021-04-11T10:02:53Z", 0),
            ("digitized", kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized, "+09:00", "2021-04-11T06:47:53Z", 0),
            ("tiff", kCGImagePropertyTIFFDateTime, kCGImagePropertyExifOffsetTime, "-03:30", "2021-04-11T19:17:53Z", 0),
            ("missing", kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, nil, "2021-04-11T07:47:53Z", 0),
            ("invalid", kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, "+99:99", "2021-04-11T07:47:53Z", 0),
            ("clock", kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, "-05:00", "2021-04-11T20:49:53Z", 120)
        ]
        for (name, dateKey, offsetKey, offset, expected, clock) in cases {
            // ImageIO omits TIFF DateTime when creating a JPEG. Use an actual
            // TIFF for that fallback so the fixture contains the date we test.
            let type = dateKey == kCGImagePropertyTIFFDateTime ? UTType.tiff : UTType.jpeg
            let url = root.appendingPathComponent(name + "." + (type.preferredFilenameExtension ?? "jpg"))
            var exif: [CFString: Any] = [:]
            var tiff: [CFString: Any] = [:]
            if dateKey == kCGImagePropertyTIFFDateTime { tiff[dateKey] = "2021:04:11 15:47:53" }
            else { exif[dateKey] = "2021:04:11 15:47:53" }
            if let offset { exif[offsetKey] = offset }
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                [kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let fixtureSource = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let fixtureProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(fixtureSource, 0, nil) as? [CFString: Any])
            let dictionaryKey = type == .tiff ? kCGImagePropertyTIFFDictionary : kCGImagePropertyExifDictionary
            let fixtureDates = try XCTUnwrap(fixtureProperties[dictionaryKey] as? [CFString: Any])
            XCTAssertEqual(fixtureDates[dateKey] as? String, "2021:04:11 15:47:53")
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: expected))
            try await assertExactMatch(url, date: date, clock: clock, output: root)
        }
    }

    func testXMPOnlyHEICExplicitOffsetAndFractionsSurviveRepeatedClockCorrectedMatching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "2026-09-12T10:00:00.49+02:00"
        let absolute = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T08:00:00Z"))
            .addingTimeInterval(0.49)
        for asAttributes in [false, true] {
            let source = root.appendingPathComponent("xmp-only-\(asAttributes).heic")
            try await writeXMPCaptureDateHEIC(at: source,
                packet: xmpCaptureDatePacket(text, asAttributes: asAttributes))
            // Verify real item allocations as well as the date reader: an
            // empty reader result alone does not prove that HEIF has no EXIF.
            XCTAssertTrue(try ExifNumericPreservation.exifRanges(Data(contentsOf: source)).isEmpty)
            XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(at: source).isEmpty)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
            let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
            XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:09:12 10:00:00")
            XCTAssertEqual(exif[kCGImagePropertyExifDateTimeDigitized] as? String, "2026:09:12 10:00:00")
            XCTAssertNil(exif[kCGImagePropertyExifOffsetTimeOriginal], "ImageIO's projected date loses the XMP zone")
            XCTAssertNil(exif[kCGImagePropertyExifOffsetTimeDigitized])
            XCTAssertNotNil(exif[kCGImagePropertyExifSubsecTimeOriginal])
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            for path in ["exif:DateTimeOriginal", "xmp:CreateDate", "photoshop:DateCreated"] {
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString)
                    as String?, text, "The full XMP date must retain its fraction and explicit offset")
            }
            for clock in [0, 3_600] {
                try await assertEmbeddedClockMatchingOnRepeatedReimport(
                    source, sourceDate: absolute, clock: clock, output: root)
            }
        }
    }

    func testXMPOnlyHEICSeparateSubsecondsUseTheirOwnDateFieldAcrossRepeatedMatching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T08:00:00Z"))
        let cases: [(name: String, text: String, originalSubsecond: String?, fraction: Double)] = [
            ("separate", "2026-09-12T10:00:00+02:00", "49", 0.49),
            ("embedded", "2026-09-12T10:00:00.49+02:00", "49", 0.49),
            ("whole", "2026-09-12T10:00:00+02:00", nil, 0)
        ]
        for asAttributes in [false, true] {
            for item in cases {
                let source = root.appendingPathComponent("separate-original-\(item.name)-\(asAttributes).heic")
                // The other fields deliberately carry different fractions.
                // Original must neither borrow them nor add its own fraction
                // again when the ISO string already contains it.
                var additional = [("exif:SubsecTimeDigitized", "777"), ("exif:SubsecTime", "888")]
                if let value = item.originalSubsecond { additional.append(("exif:SubsecTimeOriginal", value)) }
                try await writeXMPCaptureDateHEIC(at: source,
                    packet: xmpCaptureDatePacket(item.text, asAttributes: asAttributes,
                        additionalFields: additional))
                XCTAssertTrue(try ExifNumericPreservation.exifRanges(Data(contentsOf: source)).isEmpty)
                XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(at: source).isEmpty)
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil)
                    as? [CFString: Any])
                let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
                XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:09:12 10:00:00")
                XCTAssertNil(exif[kCGImagePropertyExifOffsetTimeOriginal])
                XCTAssertEqual(exif[kCGImagePropertyExifSubsecTimeOriginal] as? String, item.originalSubsecond)
                let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil,
                    "exif:DateTimeOriginal" as CFString) as String?, item.text,
                    "The fixture must retain the independent Original ISO value instead of only a normalized alias")
                for (path, value) in additional {
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString)
                        as String?, value, "The fixture must retain each date field's separate fraction")
                }
                for clock in [0, 3_600] {
                    try await assertEmbeddedClockMatchingOnRepeatedReimport(source,
                        sourceDate: whole.addingTimeInterval(item.fraction), clock: clock, output: root)
                }
            }
        }
    }

    func testHEICNativeOriginalDateWinsOverConflictingExplicitOffsetXMP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeJPEG = root.appendingPathComponent("native-directory.jpg")
        try writeNativeCaptureDateFixture(at: nativeJPEG, blocks: [(little: true, fields: [
            NativeCaptureDateFixtureField(index: 0, date: "2026:09:12 07:00:00",
                                          offset: "+00:00", subsecond: "125")
        ])])
        let jpegData = try Data(contentsOf: nativeJPEG)
        let nativeRange = try XCTUnwrap(try ExifNumericPreservation.exifRanges(jpegData).first)
        let nativeTIFF = jpegData.subdata(in: nativeRange)
        let nativeDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T07:00:00Z"))
            .addingTimeInterval(0.125)
        let conflictingXMP = "2026-09-12T10:00:00.49+02:00"
        for asAttributes in [false, true] {
            let source = root.appendingPathComponent("native-with-conflicting-xmp-\(asAttributes).heic")
            try await writeXMPCaptureDateHEIC(at: source,
                packet: xmpCaptureDatePacket(conflictingXMP, asAttributes: asAttributes),
                nativeTIFF: nativeTIFF)
            let data = try Data(contentsOf: source)
            let ranges = try ExifNumericPreservation.exifRanges(data)
            XCTAssertEqual(ranges.count, 1)
            XCTAssertEqual(data.subdata(in: try XCTUnwrap(ranges.first)), nativeTIFF)
            let dates = try EXIFOriginalDirectoryPreservation.captureDates(at: source)
            XCTAssertEqual(dates.count, 3)
            let original = try XCTUnwrap(dates.first)
            XCTAssertEqual(original.0, "2026:09:12 07:00:00")
            XCTAssertEqual(original.1, "+00:00")
            XCTAssertEqual(original.2, "125")
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil,
                "exif:DateTimeOriginal" as CFString) as String?, conflictingXMP,
                "The fixture must contain a genuinely conflicting XMP Original date")
            for clock in [0, 3_600] {
                try await assertEmbeddedClockMatchingOnRepeatedReimport(
                    source, sourceDate: nativeDate, clock: clock, output: root)
            }
        }
    }

    private func xmpCaptureDatePacket(
        _ date: String, asAttributes: Bool,
        dateFields: [String] = ["exif:DateTimeOriginal", "xmp:CreateDate", "photoshop:DateCreated"],
        additionalFields: [(String, String)] = []
    ) -> Data {
        let fields = dateFields.map { ($0, date) } + additionalFields
        let header = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
          xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
        """
        let contents = asAttributes
            ? fields.map { " \($0.0)=\"\($0.1)\"" }.joined() + ">"
            : ">" + fields.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        return Data((header + contents + "</rdf:Description></rdf:RDF></x:xmpmeta>").utf8)
    }

    private nonisolated func writeXMPCaptureDateHEIC(at url: URL, packet: Data, nativeTIFF: Data? = nil) async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24,
            bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let container = try Data(contentsOf: url)
        // The container override constructs the fixture only. Matching below
        // must use the normal process entry point without media/date hints.
        try HEIFOriginalContainerPreservation.transplant(source: container, donor: container,
            mergedTIFF: nativeTIFF, primaryXMP: packet).write(to: url)
    }

    private func assertEmbeddedClockMatchingOnRepeatedReimport(
        _ source: URL, sourceDate: Date, clock: Int, output: URL
    ) async throws {
        let sourceHash = SHA256.hash(data: try Data(contentsOf: source))
        let corrected = sourceDate.addingTimeInterval(Double(clock))
        let expected = LocationPoint(timestamp: corrected, latitude: 31.24, longitude: 121.48,
            horizontalAccuracy: 5, source: .importedGPX)
        let wrongZone = LocationPoint(timestamp: corrected.addingTimeInterval(7_200),
            latitude: 40, longitude: 130, horizontalAccuracy: 5, source: .importedGPX)
        let clockTwice = LocationPoint(timestamp: corrected.addingTimeInterval(3_600),
            latitude: 42, longitude: 132, horizontalAccuracy: 5, source: .importedGPX)
        var candidates = [expected, wrongZone, clockTwice]
        let wholeSecond = Date(timeIntervalSince1970: floor(corrected.timeIntervalSince1970))
        if abs(corrected.timeIntervalSince(wholeSecond)) > 0.000001 {
            candidates.append(LocationPoint(timestamp: wholeSecond, latitude: 38, longitude: 128,
                horizontalAccuracy: 5, source: .importedGPX))
        }
        let points = candidates.sorted { $0.timestamp < $1.timestamp }
        var input = source
        for round in 0..<2 {
            let results = await PhotoMetadataService.shared.process(urls: [input], points: points,
                profile: clockReimportProfile(clock), outputDirectory: output)
            let result = try XCTUnwrap(results.first)
            guard case .success(let copy?, let matched, let captured, let difference, true, .photo) = result.outcome else {
                return XCTFail("\(source.lastPathComponent), clock \(clock), round \(round): \(result.outcome)")
            }
            XCTAssertEqual(matched.id, expected.id, "A lossy ImageIO date or repeated clock correction must not choose a decoy")
            XCTAssertEqual(captured.timeIntervalSince1970, corrected.timeIntervalSince1970, accuracy: 0.000001)
            XCTAssertEqual(difference, 0, accuracy: 0.000001)
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), sourceHash)
            input = copy
        }
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), sourceHash)
    }

    func testRealHEICOffsetMatchesGPXWithoutLibraryDateHints() async throws {
        guard let corpus = ProcessInfo.processInfo.environment["SHUTTERMAP_CAMERA_CORPUS"] else {
            throw XCTSkip("Requires downloaded camera corpus")
        }
        let source = URL(fileURLWithPath: corpus).appendingPathComponent("heic__IMG_5195.HEIC")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The original camera EXIF contains SubsecTimeOriginal=054.
        try await assertExactMatch(source,
            date: XCTUnwrap(ISO8601DateFormatter().date(from: "2021-04-11T20:47:53Z"))
                .addingTimeInterval(0.054), clock: 0, output: root)
    }

    func testRealHasselbladISODateMatchesGPXWithoutLibraryDateHints() async throws {
        guard let corpus = ProcessInfo.processInfo.environment["SHUTTERMAP_CAMERA_CORPUS"] else {
            throw XCTSkip("Requires downloaded Hasselblad original")
        }
        let source = URL(fileURLWithPath: corpus).appendingPathComponent("hasselblad-official-x2dii-hdr__b_6612.jpg")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dates = try EXIFOriginalDirectoryPreservation.captureDates(at: source)
        XCTAssertEqual(dates.first?.0, "2025-08-04T16:00:15")
        try await assertExactMatch(source,
            date: XCTUnwrap(ISO8601DateFormatter().date(from: "2025-08-04T08:00:15Z")), clock: 0, output: root)
    }

    func testNativeISODateRetainsExplicitOffsetAndCameraClockCorrection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let original = root.appendingPathComponent("original.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var jpeg = try Data(contentsOf: original)
        // ImageIO may add its own EXIF even with nil properties. The fixture
        // must contain one native EXIF segment, not two competing directories.
        var cursor = 2
        while cursor + 4 <= jpeg.count {
            let marker = jpeg[cursor + 1]
            if marker == 0xda || marker == 0xd9 { break }
            let size = Int(jpeg[cursor + 2]) * 256 + Int(jpeg[cursor + 3])
            let end = cursor + 2 + size
            if marker == 0xe1, size >= 8,
               jpeg[(cursor + 4)..<(cursor + 10)].elementsEqual(Data("Exif\0\0".utf8)) {
                jpeg.removeSubrange(cursor..<end)
            } else { cursor = end }
        }
        for little in [false, true] {
            for (value, offset, expected, clock) in [
                ("2025-08-04T16:00:15", "+05:45", "2025-08-04T10:15:15Z", 0),
                ("2025-08-04T16:00:15", "", "2025-08-04T08:02:15Z", 120),
                ("2025-08-04T16:00:15+02:00", "", "2025-08-04T14:00:15Z", 0),
                ("2025-08-04T16:00:15Z", "+05:45", "2025-08-04T16:00:15Z", 0)
            ] {
                func word(_ n: Int, _ size: Int) -> Data {
                    Data((0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : size - 1 - $0))) })
                }
                func entry(_ tag: Int, _ type: Int, _ count: Int, _ pointer: Int) -> Data {
                    word(tag,2) + word(type,2) + word(count,4) + word(pointer,4)
                }
                // Root IFD at 8, EXIF IFD at 26, ASCII values after its table.
                let dateBytes = Data((value + "\0").utf8), zoneBytes = Data((offset + "\0").utf8)
                let n = offset.isEmpty ? 1 : 2, values = 26 + 2 + n * 12 + 4
                var native = Data(little ? [0x49,0x49,42,0] : [0x4d,0x4d,0,42]) + word(8,4)
                native += word(1,2) + entry(0x8769,4,1,26) + word(0,4)
                native += word(n,2) + entry(0x9003,2,dateBytes.count,values)
                if n == 2 { native += entry(0x9011,2,zoneBytes.count,values + dateBytes.count) }
                native += word(0,4) + dateBytes
                if n == 2 { native += zoneBytes }
                let payload = Data("Exif\0\0".utf8) + native, length = payload.count + 2
                let bytes = jpeg.prefix(2) + Data([0xff,0xe1,UInt8(length >> 8),UInt8(length & 255)]) + payload + jpeg.dropFirst(2)
                let source = root.appendingPathComponent(UUID().uuidString + ".jpg")
                try bytes.write(to: source)
                let dates = try EXIFOriginalDirectoryPreservation.captureDates(at: source)
                XCTAssertEqual(dates.first?.0, value)
                try await assertExactMatch(source,
                    date: XCTUnwrap(ISO8601DateFormatter().date(from: expected)), clock: clock, output: root)
                var invalid = bytes
                invalid[16] = 0xff; invalid[17] = 0xff; invalid[18] = 0xff; invalid[19] = 0x7f
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in: invalid))
                XCTAssertEqual(try Data(contentsOf: source), bytes)
            }
        }
    }

    func testSecondNativeEXIFDatePrecedesFallbackAndFilesystemDates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let original = root.appendingPathComponent("date-fixture.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var jpeg = try Data(contentsOf: original)
        var cursor = 2
        while cursor + 4 <= jpeg.count {
            let marker = jpeg[cursor + 1]
            if marker == 0xda || marker == 0xd9 { break }
            let size = Int(jpeg[cursor + 2]) * 256 + Int(jpeg[cursor + 3])
            let end = cursor + 2 + size
            if marker == 0xe1, size >= 8,
               jpeg[(cursor + 4)..<(cursor + 10)].elementsEqual(Data("Exif\0\0".utf8)) {
                jpeg.removeSubrange(cursor..<end)
            } else { cursor = end }
        }
        let fallback = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-01-01T00:00:00Z"))
        let filesystemDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-02-01T00:00:00Z"))
        let cases = [
            ("standard-offset", "2025:08:04 16:00:15", "+05:45", "UTC", "2025-08-04T10:15:15Z"),
            ("iso-offset", "2025-08-04T16:00:15", "+05:45", "UTC", "2025-08-04T10:15:15Z"),
            ("iso-embedded-offset", "2025-08-04T16:00:15+02:00", "", "Asia/Shanghai", "2025-08-04T14:00:15Z"),
            ("iso-camera-zone", "2025-08-04T16:00:15", "", "Asia/Shanghai", "2025-08-04T08:00:15Z")
        ]
        for little in [false, true] {
            for (name, value, offset, cameraZone, expected) in cases {
                func word(_ n: Int, _ size: Int) -> Data {
                    Data((0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : size - 1 - $0))) })
                }
                func entry(_ tag: Int, _ type: Int, _ count: Int, _ pointer: Int) -> Data {
                    word(tag, 2) + word(type, 2) + word(count, 4) + word(pointer, 4)
                }
                func segment(_ tiff: Data) -> Data {
                    let payload = Data("Exif\0\0".utf8) + tiff, length = payload.count + 2
                    return Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]) + payload
                }
                let header = Data(little ? [0x49, 0x49, 42, 0] : [0x4d, 0x4d, 0, 42]) + word(8, 4)
                let emptyFirst = header + word(0, 2) + word(0, 4)
                // Use the same native root/EXIF/ASCII layout as the single-block
                // ISO-date regression, with the only camera date in block two.
                let dateBytes = Data((value + "\0").utf8), zoneBytes = Data((offset + "\0").utf8)
                let count = offset.isEmpty ? 1 : 2, values = 26 + 2 + count * 12 + 4
                var datedSecond = header + word(1, 2) + entry(0x8769, 4, 1, 26) + word(0, 4)
                datedSecond += word(count, 2) + entry(0x9003, 2, dateBytes.count, values)
                if count == 2 { datedSecond += entry(0x9011, 2, zoneBytes.count, values + dateBytes.count) }
                datedSecond += word(0, 4) + dateBytes
                if count == 2 { datedSecond += zoneBytes }
                let bytes = Data(jpeg.prefix(2)) + segment(emptyFirst) + segment(datedSecond) + jpeg.dropFirst(2)
                let source = root.appendingPathComponent("\(name)-\(little ? "little" : "big").jpg")
                try bytes.write(to: source)
                try FileManager.default.setAttributes([.creationDate: filesystemDate, .modificationDate: filesystemDate],
                    ofItemAtPath: source.path)
                let nativeDates = try EXIFOriginalDirectoryPreservation.captureDates(at: source)
                XCTAssertEqual(nativeDates.count, 6)
                XCTAssertNil(nativeDates[0].0)
                XCTAssertEqual(nativeDates[3].0, value)
                XCTAssertEqual(nativeDates[3].1, offset.isEmpty ? nil : offset)
                let date = try XCTUnwrap(ISO8601DateFormatter().date(from: expected))
                try await assertExactMatch(source, date: date, clock: 0, output: root,
                    cameraTimeZoneIdentifier: cameraZone, fallbackDate: fallback)
            }
        }
    }

    func testNativeEXIFSubsecondsStayWithTheirOwnBlockAndDateField() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let original = root.appendingPathComponent("subsecond-fixture.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(original as CFURL,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var jpeg = try Data(contentsOf: original)
        var cursor = 2
        while cursor + 4 <= jpeg.count {
            let marker = jpeg[cursor + 1]
            if marker == 0xda || marker == 0xd9 { break }
            let size = Int(jpeg[cursor + 2]) * 256 + Int(jpeg[cursor + 3])
            let end = cursor + 2 + size
            if marker == 0xe1, size >= 8,
               jpeg[(cursor + 4)..<(cursor + 10)].elementsEqual(Data("Exif\0\0".utf8)) {
                jpeg.removeSubrange(cursor..<end)
            } else { cursor = end }
        }
        struct Fields {
            let dateTag: Int, offsetTag: Int, subsecondTag: Int
            let date: String, subsecond: String
        }
        func fields(_ dateTag: Int, _ offsetTag: Int, _ subsecondTag: Int,
                    _ subsecond: String, date: String = "2025:08:04 16:00:15") -> Fields {
            Fields(dateTag: dateTag, offsetTag: offsetTag, subsecondTag: subsecondTag,
                date: date, subsecond: subsecond)
        }
        func nativeBlock(_ fields: Fields?, little: Bool) -> Data {
            func word(_ n: Int, _ size: Int) -> Data {
                Data((0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : size - 1 - $0))) })
            }
            let header = Data(little ? [0x49, 0x49, 42, 0] : [0x4d, 0x4d, 0, 42]) + word(8, 4)
            guard let fields else { return header + word(0, 2) + word(0, 4) }
            let dateIsInRoot = fields.dateTag == 0x0132
            let rootCount = dateIsInRoot ? 2 : 1, exifCount = dateIsInRoot ? 2 : 3
            let exifOffset = 8 + 2 + rootCount * 12 + 4
            let valuesOffset = exifOffset + 2 + exifCount * 12 + 4
            var values = Data()
            func asciiEntry(_ tag: Int, _ text: String) -> (Int, Data) {
                let payload = Data((text + "\0").utf8)
                let slot: Data
                if payload.count <= 4 {
                    // Short ASCII values live in the entry, independently of
                    // TIFF byte order; this exercises inline SubsecTime tags.
                    slot = payload + Data(count: 4 - payload.count)
                } else {
                    if values.count % 2 != 0 { values.append(0) }
                    slot = word(valuesOffset + values.count, 4)
                    values.append(payload)
                }
                return (tag, word(tag, 2) + word(2, 2) + word(payload.count, 4) + slot)
            }
            var rootEntries = [(0x8769, word(0x8769, 2) + word(4, 2) + word(1, 4) + word(exifOffset, 4))]
            var exifEntries: [(Int, Data)] = []
            if dateIsInRoot { rootEntries.append(asciiEntry(fields.dateTag, fields.date)) }
            else { exifEntries.append(asciiEntry(fields.dateTag, fields.date)) }
            exifEntries.append(asciiEntry(fields.offsetTag, "+05:45"))
            exifEntries.append(asciiEntry(fields.subsecondTag, fields.subsecond))
            func table(_ entries: [(Int, Data)]) -> Data {
                var data = word(entries.count, 2)
                for entry in entries.sorted(by: { $0.0 < $1.0 }) { data.append(entry.1) }
                data.append(word(0, 4))
                return data
            }
            return header + table(rootEntries) + table(exifEntries) + values
        }
        func segment(_ tiff: Data) -> Data {
            let payload = Data("Exif\0\0".utf8) + tiff, length = payload.count + 2
            return Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]) + payload
        }
        let cases: [(String, Fields?, Fields?, TimeInterval)] = [
            ("original-repeated", fields(0x9003, 0x9011, 0x9291, "125"),
             fields(0x9003, 0x9011, 0x9291, "875000"), 0.125),
            ("original-second-only", nil, fields(0x9003, 0x9011, 0x9291, "625000"), 0.625),
            ("iso-embedded-fraction", fields(0x9003, 0x9011, 0x9291, "875",
                date: "2025-08-04T16:00:15.125"), nil, 0.125),
            ("digitized-repeated", fields(0x9004, 0x9012, 0x9292, "375"),
             fields(0x9004, 0x9012, 0x9292, "875000"), 0.375),
            ("tiff-repeated", fields(0x0132, 0x9010, 0x9290, "625"),
             fields(0x0132, 0x9010, 0x9290, "875000"), 0.625)
        ]
        let wholeDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2025-08-04T10:15:15Z"))
        let fallback = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-01-01T00:00:00Z"))
        for firstLittle in [false, true] {
            for secondLittle in [false, true] {
                for (name, first, second, fraction) in cases {
                    let bytes = Data(jpeg.prefix(2)) + segment(nativeBlock(first, little: firstLittle))
                        + segment(nativeBlock(second, little: secondLittle)) + jpeg.dropFirst(2)
                    let source = root.appendingPathComponent("\(name)-\(firstLittle)-\(secondLittle).jpg")
                    try bytes.write(to: source)
                    let nativeDates = try EXIFOriginalDirectoryPreservation.captureDates(at: source)
                    XCTAssertEqual(nativeDates.count, 6)
                    let fieldIndex = (first ?? second)!.dateTag == 0x9003 ? 0
                        : (first ?? second)!.dateTag == 0x9004 ? 1 : 2
                    XCTAssertEqual(nativeDates[fieldIndex].0, first?.date)
                    XCTAssertEqual(nativeDates[fieldIndex + 3].0, second?.date)
                    XCTAssertEqual(nativeDates[fieldIndex].2, first?.subsecond)
                    XCTAssertEqual(nativeDates[fieldIndex + 3].2, second?.subsecond)
                    try await assertExactMatch(source, date: wholeDate.addingTimeInterval(fraction),
                        clock: 0, output: root, cameraTimeZoneIdentifier: "UTC", fallbackDate: fallback)
                }
            }
        }
    }

    func testInvalidNativeCaptureDatesSkipToLaterFieldsBlocksAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let valid = NativeCaptureDateFixtureField(index: 0, date: "2025:08:04 16:00:15", subsecond: "625")
        let digitized = NativeCaptureDateFixtureField(index: 1, date: "2025:08:04 16:00:15", subsecond: "375")
        let invalid = NativeCaptureDateFixtureField(index: 0, date: "2025:02:30 16:00:15", subsecond: "125")
        let invalidISO = NativeCaptureDateFixtureField(index: 0, date: "2025-02-30T16:00:15Z", subsecond: "125")
        let invalidHour = NativeCaptureDateFixtureField(index: 0, date: "2025:08:04 24:00:00", subsecond: "125")
        let wholeDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2025-08-04T10:15:15Z"))
        let fallback = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-01-01T00:00:00Z"))
        let filesystemDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-02-01T00:00:00Z"))
        let cases: [(String, [[NativeCaptureDateFixtureField]], Date)] = [
            ("invalid-original-valid-digitized", [[invalid, digitized]], wholeDate.addingTimeInterval(0.375)),
            ("invalid-first-valid-second", [[invalid], [valid]], wholeDate.addingTimeInterval(0.625)),
            ("invalid-iso-first-valid-second", [[invalidISO], [valid]], wholeDate.addingTimeInterval(0.625)),
            ("invalid-hour-valid-second", [[invalidHour], [valid]], wholeDate.addingTimeInterval(0.625)),
            ("invalid-only-fallback", [[invalid]], fallback)
        ]
        for little in [false, true] {
            for (name, fields, expected) in cases {
                let source = root.appendingPathComponent("\(name)-\(little).jpg")
                try writeNativeCaptureDateFixture(at: source, blocks: fields.enumerated().map {
                    (little: $0.offset == 0 ? little : !little, fields: $0.element)
                })
                try FileManager.default.setAttributes([.creationDate: filesystemDate, .modificationDate: filesystemDate],
                    ofItemAtPath: source.path)
                try await assertExactMatch(source, date: expected, clock: 0, output: root,
                    cameraTimeZoneIdentifier: "UTC", fallbackDate: fallback)
            }
        }
    }

    func testNonexistentCameraWallTimesUseAbsoluteFallbackInsteadOfMovingAcrossDSTGap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fallback = try XCTUnwrap(ISO8601DateFormatter().date(from: "2020-01-01T00:00:00Z"))
        let cases = [
            ("new-york", "America/New_York", "2026:03:08 02:30:00"),
            ("lord-howe", "Australia/Lord_Howe", "2026:10:04 02:15:00")
        ]
        for (name, zone, date) in cases {
            for little in [false, true] {
                let source = root.appendingPathComponent("\(name)-gap-\(little).jpg")
                let field = NativeCaptureDateFixtureField(index: 0, date: date, offset: nil)
                try writeNativeCaptureDateFixture(at: source, blocks: [(little: little, fields: [field])])
                try await assertExactMatch(source, date: fallback, clock: 0, output: root,
                    cameraTimeZoneIdentifier: zone, fallbackDate: fallback)
            }
        }
    }

    func testExistingCameraWallTimesAndExplicitOffsetsRemainValidAcrossDSTTransitions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(String, String, String, String?, String)] = [
            ("new-york-before", "America/New_York", "2026:03:08 01:59:59", nil, "2026-03-08T06:59:59Z"),
            ("new-york-after", "America/New_York", "2026:03:08 03:00:00", nil, "2026-03-08T07:00:00Z"),
            ("lord-howe-before", "Australia/Lord_Howe", "2026:10:04 01:59:59", nil, "2026-10-03T15:29:59Z"),
            ("lord-howe-after", "Australia/Lord_Howe", "2026:10:04 02:30:00", nil, "2026-10-03T15:30:00Z"),
            ("gap-iso-offset", "America/New_York", "2026-03-08T02:30:00-05:00", nil, "2026-03-08T07:30:00Z"),
            ("gap-exif-offset", "America/New_York", "2026:03:08 02:30:00", "-05:00", "2026-03-08T07:30:00Z"),
            ("fall-first", "America/New_York", "2026:11:01 01:30:00", "-04:00", "2026-11-01T05:30:00Z"),
            ("fall-second", "America/New_York", "2026:11:01 01:30:00", "-05:00", "2026-11-01T06:30:00Z"),
            ("fall-first-iso", "America/New_York", "2026-11-01T01:30:00-04:00", nil, "2026-11-01T05:30:00Z"),
            ("fall-second-iso", "America/New_York", "2026-11-01T01:30:00-05:00", nil, "2026-11-01T06:30:00Z")
        ]
        for (name, zone, date, offset, expectedText) in cases {
            let source = root.appendingPathComponent("\(name).jpg")
            let field = NativeCaptureDateFixtureField(index: 0, date: date, offset: offset)
            try writeNativeCaptureDateFixture(at: source, blocks: [(little: true, fields: [field])])
            let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: expectedText))
            try await assertExactMatch(source, date: expected, clock: 0, output: root,
                cameraTimeZoneIdentifier: zone)
        }
    }

    func testNativeEmbeddedFractionsRetainPrecisionWithoutDoubleCounting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(String, String, String, TimeInterval)] = [
            ("iso-six", "2025-08-04T16:00:15.123456", "2025-08-04T10:15:15Z", 0.123456),
            ("iso-nine", "2025-08-04T16:00:15.123456789", "2025-08-04T10:15:15Z", 0.123456789),
            ("exif-six", "2025:08:04 16:00:15.123456", "2025-08-04T10:15:15Z", 0.123456),
            ("exif-nine", "2025:08:04 16:00:15.123456789", "2025-08-04T10:15:15Z", 0.123456789),
            ("iso-offset-six", "2025-08-04T16:00:15.123456+02:00", "2025-08-04T14:00:15Z", 0.123456),
            ("iso-utc-nine", "2025-08-04T16:00:15.123456789Z", "2025-08-04T16:00:15Z", 0.123456789)
        ]
        for little in [false, true] {
            for (name, date, wholeUTC, fraction) in cases {
                let source = root.appendingPathComponent("\(name)-\(little).jpg")
                // This independent tag must not be added to an embedded fraction.
                let field = NativeCaptureDateFixtureField(index: 0, date: date, subsecond: "875")
                try writeNativeCaptureDateFixture(at: source, blocks: [(little: little, fields: [field])])
                let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: wholeUTC)).addingTimeInterval(fraction)
                try await assertExactMatch(source, date: expected, clock: 0, output: root,
                    cameraTimeZoneIdentifier: "UTC", differenceAccuracy: 0.000001)
            }
        }
    }

    func testFinalNanosecondOfYearKeepsCaptureAndExportCopyrightInThatYear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = root.appendingPathComponent("exif.jpg"), xmp = root.appendingPathComponent("xmp.jpg")
        let field = NativeCaptureDateFixtureField(index: 0, date: "2026:12:31 23:59:59",
            offset: "+00:00", subsecond: "999999999")
        try writeNativeCaptureDateFixture(at: native, blocks: [(little: true, fields: [field])])
        try writeCaptureDateJPEG(at: xmp, packet: xmpCaptureDatePacket(
            "2026-12-31T23:59:59.999999999Z", asAttributes: true))
        let midnight = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z"))
        let point = LocationPoint(timestamp: midnight, latitude: 31, longitude: 121,
            horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for source in [native, xmp] {
            let before = try Data(contentsOf: source)
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                profile: profile, outputDirectory: root)
            let result = try XCTUnwrap(results.first)
            guard case let .success(output?, _, captured, _, true, .photo) = result.outcome else {
                return XCTFail("\(source.lastPathComponent): \(result.outcome)")
            }
            XCTAssertLessThan(captured, midnight)
            XCTAssertLessThan(midnight.timeIntervalSince(captured), 0.000001)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
            let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            XCTAssertEqual(tiff[kCGImagePropertyTIFFCopyright] as? String, "© 2026 QA")
            XCTAssertEqual(try Data(contentsOf: source), before)
        }
    }

    func testFractionalUTCJPEGKeepsOriginalXMPThroughGPSWriteAndClear() async throws {
        try await verifyFractionalUTCJPEGEdits(dateFields: [
            "exif:DateTimeOriginal", "xmp:CreateDate", "photoshop:DateCreated"
        ])
    }

    func testFractionalUTCJPEGWithOnlyDigitizedDateKeepsTimeThroughGPSWriteAndClear() async throws {
        try await verifyFractionalUTCJPEGEdits(dateFields: ["exif:DateTimeDigitized"])
    }

    func testJPEGKeepsFractionalModificationTimeWithoutOverridingCaptureTime() async throws {
        for path in ["tiff:DateTime", "xmp:ModifyDate"] {
            try await verifyFractionalUTCJPEGEdits(dateFields: [path], separateCaptureTime: "2026-04-02T09:10:00Z")
        }
    }

    private func verifyFractionalUTCJPEGEdits(dateFields: [String], separateCaptureTime: String? = nil) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("utc.jpg")
        let date = "2026-04-02T09:15:32.490Z"
        var additionalFields = [("xmp:Label", "Camera label")]
        if let separateCaptureTime { additionalFields.append(("exif:DateTimeOriginal", separateCaptureTime)) }
        let packet = xmpCaptureDatePacket(date, asAttributes: false, dateFields: dateFields,
            additionalFields: additionalFields)
        try writeCaptureDateJPEG(at: source, packet: packet)
        let original = try Data(contentsOf: source)
        let pixels = try PhotoLibraryImagePreservation.jpegImageData(at: source)
        let timestamp = try XCTUnwrap(ISO8601DateFormatter().date(from: separateCaptureTime ?? "2026-04-02T09:15:32Z"))
            .addingTimeInterval(separateCaptureTime == nil ? 0.49 : 0)
        let point = LocationPoint(timestamp: timestamp, latitude: 31, longitude: 121,
            horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "America/Los_Angeles", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let writes = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, outputDirectory: root)
        guard case let .success(tagged?, _, captured, _, true, .photo) = try XCTUnwrap(writes.first).outcome else {
            return XCTFail("Unable to export JPEG with a fractional UTC timestamp")
        }
        XCTAssertEqual(captured.timeIntervalSince(timestamp), 0, accuracy: 0.000001)
        let clears = await PhotoMetadataService.shared.clearLocations(urls: [tagged], scope: .location,
            outputDirectory: root)
        guard case let .success(cleared, .photo) = try XCTUnwrap(clears.first).outcome else {
            return XCTFail("Unable to clear GPS from exported JPEG")
        }
        let retagged = await PhotoMetadataService.shared.process(urls: [tagged], points: [point],
            profile: profile, outputDirectory: root)
        guard case let .success(repeated?, _, secondCapture, _, true, .photo) = try XCTUnwrap(retagged.first).outcome else {
            return XCTFail("Unable to reimport exported JPEG")
        }
        XCTAssertEqual(secondCapture, captured)
        let firstPackets = try JPEGCopiedXMPPreservation.sourceXMPPackets(in: Data(contentsOf: tagged))
        let repeatedPackets = try JPEGCopiedXMPPreservation.sourceXMPPackets(in: Data(contentsOf: repeated))
        XCTAssertEqual(repeatedPackets.map(\.count), firstPackets.map(\.count),
            "A repeat write with identical edits must not accumulate metadata")
        for url in [tagged, cleared, repeated] {
            let packets = try JPEGCopiedXMPPreservation.sourceXMPPackets(in: Data(contentsOf: url))
            XCTAssertEqual(packets.count, 1)
            let xmp = try XCTUnwrap(packets.first)
            XCTAssertEqual(String(decoding: xmp, as: UTF8.self).components(separatedBy: "<rdf:Description").count - 1,
                1, "A repeated edit must reuse the same RDF subject")
            let fields = try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: xmp)
            for path in dateFields {
                XCTAssertEqual(fields[path], date, path)
            }
            if let separateCaptureTime { XCTAssertEqual(fields["exif:DateTimeOriginal"], separateCaptureTime) }
            let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(xmp as CFData))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Label" as CFString) as String?,
                "Camera label")
            XCTAssertEqual(try PhotoLibraryImagePreservation.jpegImageData(at: url), pixels)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testComplexJPEGWithFractionalUTCDateCanUseOrdinaryWriter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("complex.jpg")
        let expected = "2026-04-02T09:15:32.490Z"
        let packet = xmpCaptureDatePacket(expected, asAttributes: true,
            additionalFields: [("exif:SubsecTimeOriginal", "490"), ("exif:SubsecTimeDigitized", "490")])
        let second = "<rdf:Description rdf:about=\"\" xmlns:qa=\"urn:shuttermap:date-test\" qa:Marker=\"Camera note\"/>"
        let xml = String(decoding: packet, as: UTF8.self).replacingOccurrences(of: "</rdf:RDF>", with: second + "</rdf:RDF>")
        try writeCaptureDateJPEG(at: source, packet: Data(xml.utf8))
        let original = try Data(contentsOf: source)
        let timestamp = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-04-02T09:15:32Z"))
            .addingTimeInterval(0.49)
        let point = LocationPoint(timestamp: timestamp, latitude: 31, longitude: 121,
            horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "America/Los_Angeles", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let result = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            outputDirectory: root)
        guard case let .success(tagged?, _, capture, _, true, .photo) = try XCTUnwrap(result.first).outcome else {
            return XCTFail("A multi-description JPEG supported by the ordinary writer must remain exportable")
        }
        XCTAssertEqual(capture.timeIntervalSince(timestamp), 0, accuracy: 0.000001)
        let packets = try JPEGCopiedXMPPreservation.sourceXMPPackets(in: Data(contentsOf: tagged))
        var raw = try XCTUnwrap(packets.first)
        while raw.last == 0 { raw.removeLast() }
        let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(raw as CFData))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "qa:Marker" as CFString) as String?,
            "Camera note")
        let fields = try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: raw)
        let expectedFields = try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: packet)
        XCTAssertTrue(JPEGCopiedXMPPreservation.preservesCaptureFields(expectedFields, in: fields,
            allowingEquivalentUTCSpelling: true))
        for altered in ["2026-04-02T09:15:32.490+01:00", "2026-04-02T09:15:32.491+00:00",
                        "2026-04-02T09:15:32.49+00:00", "2026-04-02T09:15:33.490+00:00"] {
            var changed = fields
            changed["xmp:CreateDate"] = altered
            XCTAssertFalse(JPEGCopiedXMPPreservation.preservesCaptureFields(expectedFields, in: changed,
                allowingEquivalentUTCSpelling: true), altered)
        }
        XCTAssertEqual(try PhotoLibraryImagePreservation.jpegImageData(at: source),
            try PhotoLibraryImagePreservation.jpegImageData(at: tagged))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private struct NativeCaptureDateFixtureField {
        let index: Int
        let date: String
        var offset: String? = "+05:45"
        var subsecond: String? = nil
    }

    private func writeNativeCaptureDateFixture(at url: URL,
        blocks: [(little: Bool, fields: [NativeCaptureDateFixtureField])]) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var jpeg = try Data(contentsOf: url)
        var cursor = 2
        while cursor + 4 <= jpeg.count {
            let marker = jpeg[cursor + 1]
            if marker == 0xda || marker == 0xd9 { break }
            let size = Int(jpeg[cursor + 2]) * 256 + Int(jpeg[cursor + 3])
            let end = cursor + 2 + size
            if marker == 0xe1, size >= 8,
               jpeg[(cursor + 4)..<(cursor + 10)].elementsEqual(Data("Exif\0\0".utf8)) {
                jpeg.removeSubrange(cursor..<end)
            } else { cursor = end }
        }
        func nativeBlock(little: Bool, fields: [NativeCaptureDateFixtureField]) -> Data {
            func word(_ n: Int, _ size: Int) -> Data {
                Data((0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : size - 1 - $0))) })
            }
            let header = Data(little ? [0x49, 0x49, 42, 0] : [0x4d, 0x4d, 0, 42]) + word(8, 4)
            guard !fields.isEmpty else { return header + word(0, 2) + word(0, 4) }
            let tags = [(0x9003, 0x9011, 0x9291), (0x9004, 0x9012, 0x9292), (0x0132, 0x9010, 0x9290)]
            var rootTexts: [(Int, String)] = [], exifTexts: [(Int, String)] = []
            for field in fields {
                let group = tags[field.index]
                if field.index == 2 { rootTexts.append((group.0, field.date)) }
                else { exifTexts.append((group.0, field.date)) }
                if let offset = field.offset { exifTexts.append((group.1, offset)) }
                if let subsecond = field.subsecond { exifTexts.append((group.2, subsecond)) }
            }
            let exifOffset = 8 + 2 + (rootTexts.count + 1) * 12 + 4
            let valuesOffset = exifOffset + 2 + exifTexts.count * 12 + 4
            var values = Data()
            func asciiEntry(_ tag: Int, _ text: String) -> (Int, Data) {
                let payload = Data((text + "\0").utf8)
                let slot: Data
                if payload.count <= 4 { slot = payload + Data(count: 4 - payload.count) }
                else {
                    if values.count % 2 != 0 { values.append(0) }
                    slot = word(valuesOffset + values.count, 4)
                    values.append(payload)
                }
                return (tag, word(tag, 2) + word(2, 2) + word(payload.count, 4) + slot)
            }
            var rootEntries = [(0x8769, word(0x8769, 2) + word(4, 2) + word(1, 4) + word(exifOffset, 4))]
            for text in rootTexts { rootEntries.append(asciiEntry(text.0, text.1)) }
            let exifEntries = exifTexts.map { asciiEntry($0.0, $0.1) }
            func table(_ entries: [(Int, Data)]) -> Data {
                var data = word(entries.count, 2)
                for entry in entries.sorted(by: { $0.0 < $1.0 }) { data.append(entry.1) }
                data.append(word(0, 4))
                return data
            }
            return header + table(rootEntries) + table(exifEntries) + values
        }
        var nativeSegments = Data()
        for block in blocks {
            let payload = Data("Exif\0\0".utf8) + nativeBlock(little: block.little, fields: block.fields)
            let length = payload.count + 2
            nativeSegments.append(Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]) + payload)
        }
        try (Data(jpeg.prefix(2)) + nativeSegments + jpeg.dropFirst(2)).write(to: url)
    }

    private func clockReimportVideo(from sample: URL, to outputURL: URL, type: AVFileType) async throws {
        // Passthrough export retains the sample's creation-date metadata even
        // when exporter.metadata is empty. Repackage only compressed video
        // samples into a new container with no global or track metadata.
        let asset = AVURLAsset(url: sample)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        XCTAssertTrue(reader.canAdd(output))
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: type)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        input.metadata = []
        writer.metadata = []
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting(), reader.startReading() else {
            throw writer.error ?? reader.error ?? NSError(domain: "ClockReimportVideoFixture", code: 1)
        }
        writer.startSession(atSourceTime: .zero)
        let deadline = Date().addingTimeInterval(15)
        var bufferCount = 0
        while let buffer = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else {
                    throw writer.error ?? NSError(domain: "ClockReimportVideoFixture", code: 2)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.append(buffer) else {
                throw writer.error ?? NSError(domain: "ClockReimportVideoFixture", code: 3)
            }
            bufferCount += 1
            if bufferCount == 4 { break }
        }
        XCTAssertEqual(bufferCount, 4, "The fixture must receive four actual compressed video buffers")
        reader.cancelReading()
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "ClockReimportVideoFixture", code: 4)
        }
        // Empty metadata does not omit AVAssetWriter's current mvhd creation
        // time. Clear that independent field so this is a filesystem-only input.
        var bytes = try Data(contentsOf: outputURL)
        func number(_ start: Int, width: Int) -> UInt64 {
            bytes[start..<(start + width)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        func payload(_ kind: String, in range: Range<Int>) throws -> Range<Int> {
            var cursor = range.lowerBound, matches: [Range<Int>] = []
            while cursor < range.upperBound {
                guard range.upperBound - cursor >= 8 else { throw CocoaError(.fileReadCorruptFile) }
                let short = number(cursor, width: 4)
                let header = short == 1 ? 16 : 8
                guard range.upperBound - cursor >= header else { throw CocoaError(.fileReadCorruptFile) }
                let size = short == 0 ? UInt64(range.upperBound - cursor)
                    : short == 1 ? number(cursor + 8, width: 8) : short
                guard size >= UInt64(header), size <= UInt64(range.upperBound - cursor) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let end = cursor + Int(size)
                if String(decoding: bytes[(cursor + 4)..<(cursor + 8)], as: UTF8.self) == kind {
                    matches.append((cursor + header)..<end)
                }
                cursor = end
            }
            return try XCTUnwrap(matches.count == 1 ? matches.first : nil)
        }
        let movie = try payload("moov", in: 0..<bytes.count)
        let header = try payload("mvhd", in: movie)
        guard header.count >= 100, bytes[header.lowerBound] <= 1 else { throw CocoaError(.fileReadCorruptFile) }
        let width = bytes[header.lowerBound] == 0 ? 4 : 8
        guard header.count >= (width == 4 ? 100 : 112) else { throw CocoaError(.fileReadCorruptFile) }
        bytes.replaceSubrange((header.lowerBound + 4)..<(header.lowerBound + 4 + width),
            with: repeatElement(UInt8(0), count: width))
        try bytes.write(to: outputURL)
    }

    private struct CompressedVideoSignature: Equatable {
        let sampleCount: Int
        let digest: Data
    }

    private func compressedVideoSignature(at url: URL) async throws -> CompressedVideoSignature {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        XCTAssertTrue(reader.canAdd(output))
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "CompressedVideoDigest", code: 1)
        }
        var digest = SHA256()
        var sampleCount = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else {
                if CMSampleBufferGetNumSamples(sample) == 0 { continue }
                throw NSError(domain: "CompressedVideoDigest", code: 2)
            }
            var bytes = Data(count: CMBlockBufferGetDataLength(block))
            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw NSError(domain: "CompressedVideoDigest", code: 3) }
            digest.update(data: bytes)
            sampleCount += CMSampleBufferGetNumSamples(sample)
        }
        guard reader.status == .completed else {
            throw reader.error ?? NSError(domain: "CompressedVideoDigest", code: 4)
        }
        // The source container's readable samples are the baseline; an input
        // buffer count is not a guarantee of the remuxed container's count.
        // Compare both count and encoded bytes before and after every edit.
        return CompressedVideoSignature(sampleCount: sampleCount, digest: Data(digest.finalize()))
    }

    private nonisolated func clockReimportImage(at url: URL, type: UTType,
                                                properties: [CFString: Any]? = nil) async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8,
            bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
            properties.map { $0 as CFDictionary })
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func clockReimportProfile(_ clock: Int) -> MetadataProfile {
        MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false,
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: clock, maxMatchInterval: 1)
    }

    private func assertMissingEmbeddedPhotoDate(at url: URL) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeDigitized])
        XCTAssertNil(tiff?[kCGImagePropertyTIFFDateTime])
    }

    private func assertStableClockCorrectionOnReimport(
        _ source: URL, sourceDate: Date, clock: Int, kind: TaggedMediaKind, output: URL,
        preferredFallbackDate: Date? = nil, expectsEmbeddedPhotoDate: Bool = false
    ) async throws {
        let originalBytes = try Data(contentsOf: source)
        let expectedDate = sourceDate.addingTimeInterval(Double(clock))
        let expected = LocationPoint(timestamp: expectedDate, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let drift = LocationPoint(timestamp: expectedDate.addingTimeInterval(Double(clock == 0 ? 3_600 : clock)),
            latitude: 40, longitude: 130, horizontalAccuracy: 8, source: .importedGPX)
        let points = [expected, drift].sorted { $0.timestamp < $1.timestamp }
        var input = source
        for round in 0..<2 {
            let fallback = round == 0 ? preferredFallbackDate : nil
            let results = await PhotoMetadataService.shared.process(urls: [input], points: points,
                profile: clockReimportProfile(clock),
                fallbackCaptureDates: fallback.map { [input: $0] } ?? [:],
                knownMediaKinds: [input: kind],
                preferFallbackCaptureDates: fallback == nil ? [] : [input], outputDirectory: output)
            let result = try XCTUnwrap(results.first)
            guard case .success(let copy?, let matched, let captured, let difference, true, let actualKind) = result.outcome else {
                return XCTFail("\(source.lastPathComponent), clock \(clock), round \(round): \(result.outcome)")
            }
            XCTAssertEqual(actualKind, kind)
            XCTAssertEqual(matched.id, expected.id, "Reimport must not select the clock-drift track point")
            XCTAssertEqual(captured, expectedDate)
            XCTAssertEqual(difference, 0, accuracy: 0.001)
            let fileDate = try XCTUnwrap(copy.resourceValues(forKeys: [.creationDateKey]).creationDate)
            XCTAssertEqual(fileDate.timeIntervalSince1970, sourceDate.timeIntervalSince1970, accuracy: 0.001)
            if kind == .photo {
                if expectsEmbeddedPhotoDate {
                    let image = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
                    let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
                    let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
                    XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2023:11:14 22:13:20")
                    XCTAssertEqual(exif[kCGImagePropertyExifOffsetTimeOriginal] as? String, "+00:00")
                } else { try assertMissingEmbeddedPhotoDate(at: copy) }
            } else {
                let commonMetadata = try await AVURLAsset(url: copy).load(.commonMetadata)
                XCTAssertTrue(AVMetadataItem.metadataItems(from: commonMetadata,
                    filteredByIdentifier: .commonIdentifierCreationDate).isEmpty)
            }
            input = copy
        }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes, "The selected source must stay unchanged")
    }

    private func assertStableClockCorrectionAfterClearing(
        _ source: URL, sourceDate: Date, clock: Int, kind: TaggedMediaKind, output: URL,
        expectsEmbeddedPhotoDate: Bool = false
    ) async throws {
        let originalBytes = try Data(contentsOf: source)
        let originalFileDate = try XCTUnwrap(source.resourceValues(forKeys: [.creationDateKey]).creationDate)
        let correctedDate = sourceDate.addingTimeInterval(Double(clock))
        let point = LocationPoint(timestamp: correctedDate, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Clock QA", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: clock, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, knownMediaKinds: [source: kind], outputDirectory: output)
        let result = try XCTUnwrap(results.first)
        guard case .success(let tagged?, let matched, let captured, _, true, let taggedKind) = result.outcome else {
            return XCTFail("Prepare clear/reimport \(source.lastPathComponent): \(result.outcome)")
        }
        XCTAssertEqual(taggedKind, kind)
        XCTAssertEqual(matched.id, point.id)
        XCTAssertEqual(captured, correctedDate)
        let taggedBytes = try Data(contentsOf: tagged)
        let videoSignature = kind == .video ? try await compressedVideoSignature(at: tagged) : nil
        if kind == .photo {
            let taggedSummary = try PhotoMetadataClearSummary.inspect(at: tagged, scope: .all)
            XCTAssertTrue(taggedSummary.hadLocation)
            XCTAssertTrue(taggedSummary.hadWrittenInformation)
        }
        for scope in PhotoMetadataClearScope.allCases {
            let cleared = await PhotoMetadataService.shared.clearLocations(urls: [tagged], scope: scope,
                knownMediaKinds: [tagged: kind], outputDirectory: output)
            let clearResult = try XCTUnwrap(cleared.first)
            guard case .success(let copy, let clearedKind) = clearResult.outcome else {
                return XCTFail("Clear/reimport \(source.lastPathComponent), \(scope): \(clearResult.outcome)")
            }
            XCTAssertEqual(clearedKind, kind)
            XCTAssertEqual(clearResult.clearSummary?.hadLocation, true)
            if scope.removesWrittenInformation {
                XCTAssertEqual(clearResult.clearSummary?.hadWrittenInformation, true)
            }
            let fileDate = try XCTUnwrap(copy.resourceValues(forKeys: [.creationDateKey]).creationDate)
            XCTAssertEqual(fileDate.timeIntervalSince1970, sourceDate.timeIntervalSince1970, accuracy: 0.001,
                "Clearing an independent copy must preserve its uncorrected capture-date fallback")
            if let videoSignature {
                let clearedSignature = try await compressedVideoSignature(at: copy)
                XCTAssertEqual(clearedSignature, videoSignature)
            }
            // Import the independent cleared copy directly, without replacing
            // its source or borrowing a Photos-library fallback capture date.
            try await assertStableClockCorrectionOnReimport(copy, sourceDate: sourceDate,
                clock: clock, kind: kind, output: output, expectsEmbeddedPhotoDate: expectsEmbeddedPhotoDate)
            XCTAssertEqual(try Data(contentsOf: tagged), taggedBytes, "Clearing must leave the tagged source unchanged")
        }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
        let finalFileDate = try XCTUnwrap(source.resourceValues(forKeys: [.creationDateKey]).creationDate)
        XCTAssertEqual(finalFileDate, originalFileDate)
    }

    private func assertExactMatch(_ source: URL, date: Date, clock: Int, output: URL,
                                  cameraTimeZoneIdentifier: String = "Asia/Shanghai",
                                  fallbackDate: Date? = nil, differenceAccuracy: TimeInterval = 0.001) async throws {
        let before = SHA256.hash(data: try Data(contentsOf: source))
        let point = LocationPoint(timestamp: date, latitude: 31.24, longitude: 121.48,
            horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "qa@example.invalid", website: "https://example.invalid",
            copyrightOverride: "QA", cameraTimeZoneIdentifier: cameraTimeZoneIdentifier,
            cameraClockOffsetSeconds: clock, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, fallbackCaptureDates: fallbackDate.map { [source: $0] } ?? [:],
            outputDirectory: output)
        let result = try XCTUnwrap(results.first)
        guard case .success(_, let matched, let captured, let difference, _, .photo) = result.outcome else {
            return XCTFail("\(source.lastPathComponent): \(result.outcome)")
        }
        XCTAssertEqual(matched.id, point.id)
        XCTAssertEqual(captured, date)
        XCTAssertEqual(difference, 0, accuracy: differenceAccuracy)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), before)
    }
}

extension CaptureTimeZoneRegressionTests {
    private func primaryCaptureTIFF(little: Bool = true,
                                    originalFields: [(Int, String)] = [],
                                    modified: String? = nil, xmp: Data? = nil,
                                    exifRootOnly: Bool = false) -> Data {
        func word(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * (little ? $0 : size - 1 - $0))) })
        }
        typealias Field = (tag: Int, type: Int, count: Int, value: Data)
        let exif: [Field] = originalFields.map { ($0.0, 2, $0.1.utf8.count + 1, Data(($0.1 + "\0").utf8)) }
        if exifRootOnly {
            let valuesOffset = 8 + 2 + exif.count * 12 + 4
            var values = Data(), entries = Data()
            for field in exif {
                let slot: Data
                if field.value.count <= 4 { slot = field.value + Data(repeating: 0, count: 4 - field.value.count) }
                else { slot = word(valuesOffset + values.count, 4); values += field.value }
                entries += word(field.tag, 2) + word(field.type, 2) + word(field.count, 4) + slot
            }
            return Data(little ? [0x49,0x49,42,0] : [0x4d,0x4d,0,42]) + word(8,4)
                + word(exif.count,2) + entries + word(0,4) + values
        }
        var root: [Field] = [
            (0x0100,4,1,word(1,4)), (0x0101,4,1,word(1,4)),
            (0x0102,3,1,word(8,2)), (0x0103,3,1,word(1,2)),
            (0x0106,3,1,word(1,2)), (0x0111,4,1,word(0,4)),
            (0x0115,3,1,word(1,2)), (0x0116,4,1,word(1,4)), (0x0117,4,1,word(1,4))
        ]
        if let modified { root.append((0x0132,2,modified.utf8.count + 1,Data((modified + "\0").utf8))) }
        if let xmp { root.append((0x02bc,1,xmp.count,xmp)) }
        if !exif.isEmpty { root.append((0x8769,4,1,word(0,4))) }
        root.sort { $0.tag < $1.tag }
        let exifOffset = 8 + 2 + root.count * 12 + 4
        let valuesOffset = exifOffset + (exif.isEmpty ? 0 : 2 + exif.count * 12 + 4)
        var values = Data()
        func encode(_ fields: [Field], rootDirectory: Bool) -> Data {
            var table = word(fields.count,2)
            for field in fields {
                let slot: Data
                if rootDirectory, field.tag == 0x8769 { slot = word(exifOffset,4) }
                else if field.value.count <= 4 { slot = field.value + Data(repeating: 0, count: 4 - field.value.count) }
                else { slot = word(valuesOffset + values.count,4); values += field.value }
                table += word(field.tag,2) + word(field.type,2) + word(field.count,4) + slot
            }
            return table + word(0,4)
        }
        let primary = encode(root, rootDirectory: true)
        let camera = exif.isEmpty ? Data() : encode(exif, rootDirectory: false)
        var bytes = Data(little ? [0x49,0x49,42,0] : [0x4d,0x4d,0,42]) + word(8,4)
            + primary + camera + values
        let stripIndex = root.firstIndex { $0.tag == 0x0111 }!
        let stripSlot = 8 + 2 + stripIndex * 12 + 8
        bytes.replaceSubrange(stripSlot..<stripSlot + 4, with: word(bytes.count,4))
        bytes.append(0x7f)
        return bytes
    }

    private func captureDateBox(_ type: String, _ payload: Data) -> Data {
        let length = payload.count + 8
        return Data((0..<4).map { UInt8(truncatingIfNeeded: length >> ((3 - $0) * 8)) })
            + Data(type.utf8) + payload
    }

    private func captureDateCR3(_ tables: Data, duplicateGroup: Bool = false) -> Data {
        let uuid = Data([0x85,0xc0,0xb6,0x87,0x82,0x0f,0x11,0xe0,
                         0x81,0x11,0xf4,0xce,0x46,0x2b,0x6a,0x48])
        let group = captureDateBox("uuid", uuid + tables)
        let ftyp = captureDateBox("ftyp", Data("crx ".utf8) + Data([0,0,0,1]) + Data("crx ".utf8))
        return ftyp + captureDateBox("moov", group + (duplicateGroup ? group : Data()))
    }

    func testClassicTIFFCaptureDatesKeepPrimaryFieldPairsAndRejectAmbiguousPointers() throws {
        for little in [false, true] {
            let fields = [(0x9003,"2025:08:04 16:00:15"), (0x9011,"+05:45"), (0x9291,"012345678"),
                          (0x9004,"2025:08:05 01:02:03"), (0x9012,"-03:30"), (0x9292,"98"),
                          (0x9010,"+01:00"), (0x9290,"7")]
            let bytes = primaryCaptureTIFF(little: little, originalFields: fields, modified: "2025:08:06 12:34:56")
            let dates = try EXIFOriginalDirectoryPreservation.captureDates(in: bytes)
            XCTAssertEqual(dates.count,3)
            XCTAssertEqual(dates[0].0,"2025:08:04 16:00:15")
            XCTAssertEqual(dates[0].1,"+05:45"); XCTAssertEqual(dates[0].2,"012345678")
            XCTAssertEqual(dates[1].1,"-03:30"); XCTAssertEqual(dates[1].2,"98")
            XCTAssertEqual(dates[2].1,"+01:00"); XCTAssertEqual(dates[2].2,"7")
            var invalid = bytes
            invalid.replaceSubrange(4..<8,with:Data([0xff,0xff,0xff,0x7f]))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in: invalid))
            let duplicate = primaryCaptureTIFF(little: little,
                originalFields: [(0x9003,"2025:08:04 16:00:15"),(0x9003,"2030:01:01 00:00:00")])
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in: duplicate))
        }
        // RW2 and ORF have vendor TIFF variants, not the classic magic-42 layout.
        XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(in: Data([0x49,0x49,85,0,8,0,0,0])).isEmpty)
        XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(in: Data([0x49,0x49,0x52,0x4f,8,0,0,0])).isEmpty)
        var aliased = primaryCaptureTIFF(originalFields: [(0x9003,"2025:08:04 16:00:15")])
        let rootCount = Int(aliased[8]) | Int(aliased[9]) << 8
        let exifOffset = 8 + 2 + rootCount * 12 + 4
        // An ExifIFD ASCII value may not reinterpret bytes in the primary IFD table.
        aliased.replaceSubrange(exifOffset + 10..<exifOffset + 14,with:Data([8,0,0,0]))
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:aliased))
    }

    func testCR3CaptureDatesUseCanonicalCMT2ExifRootAndKeepFieldOffsets() throws {
        for little in [false, true] {
            let exif = primaryCaptureTIFF(little: little,
                originalFields: [(0x9003,"2021:05:10 20:11:06"),(0x9011,"+00:00"),(0x9291,"29"),
                                 (0x9004,"2021:05:10 20:12:07"),(0x9012,"-04:00"),(0x9292,"50"),
                                 (0x9010,"+02:00"),(0x9290,"03")], exifRootOnly:true)
            let primary = primaryCaptureTIFF(little:little, modified:"2021:05:10 20:13:08")
            let bytes = captureDateCR3(captureDateBox("CMT1",primary) + captureDateBox("CMT2",exif))
            let dates = try EXIFOriginalDirectoryPreservation.captureDates(in:bytes)
            XCTAssertEqual(dates[0].0,"2021:05:10 20:11:06")
            XCTAssertEqual(dates[0].1,"+00:00"); XCTAssertEqual(dates[0].2,"29")
            XCTAssertEqual(dates[1].1,"-04:00"); XCTAssertEqual(dates[1].2,"50")
            XCTAssertEqual(dates[2].0,"2021:05:10 20:13:08")
            XCTAssertEqual(dates[2].1,"+02:00"); XCTAssertEqual(dates[2].2,"03")
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:
                captureDateCR3(captureDateBox("CMT2",exif) + captureDateBox("CMT2",exif))))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:
                captureDateCR3(captureDateBox("CMT2",exif),duplicateGroup:true)))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:Data(bytes.dropLast())))
            // A CMT2-looking payload in mdat has no camera-container authority.
            let falseContainer = captureDateBox("ftyp",Data("crx ".utf8)+Data([0,0,0,1]))
                + captureDateBox("moov",Data()) + captureDateBox("mdat",captureDateBox("CMT2",exif))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:falseContainer))
        }
    }

    func testTIFFNativeOriginalDateWinsOverConflictingPrimaryXMPWithoutBorrowingSubseconds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        for little in [false,true] {
            for offset in [true,false] {
                var fields = [(0x9003,"2025:08:04 16:00:15")]
                if offset { fields += [(0x9011,"+01:00"),(0x9291,"123")] }
                let packet = xmpCaptureDatePacket("2030-01-01T01:02:03.999-07:00",asAttributes:true,
                    additionalFields:[("exif:SubsecTimeOriginal","999")])
                let bytes = primaryCaptureTIFF(little:little,originalFields:fields,xmp:packet)
                let source = root.appendingPathComponent(UUID().uuidString+".tif")
                try bytes.write(to:source)
                let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:
                    offset ? "2025-08-04T15:00:15Z" : "2025-08-04T08:00:15Z"))
                    .addingTimeInterval(offset ? 0.123 : 0)
                try await assertExactMatch(source,date:expected,clock:0,output:root)
            }
        }
    }

    func testTIFFPrimaryXMPKeepsExplicitZoneWhenNativeDatesAreAbsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        for little in [false,true] {
            for attributes in [false,true] {
                let packet = xmpCaptureDatePacket("2009-03-06T22:15:00+01:00",asAttributes:attributes)
                let bytes = primaryCaptureTIFF(little:little,xmp:packet)
                let source = root.appendingPathComponent(UUID().uuidString+".tif")
                try bytes.write(to:source)
                XCTAssertEqual(try EXIFOriginalDirectoryPreservation.primaryCaptureXMP(at:source),packet)
                try await assertExactMatch(source,date:XCTUnwrap(ISO8601DateFormatter().date(from:
                    "2009-03-06T21:15:00Z")),clock:0,output:root)
            }
        }
    }

    func testPrimaryCaptureXMPRejectsAuxiliarySubjectsScopeLeaksAndEntities() throws {
        let packet = xmpCaptureDatePacket("2009-03-06T22:15:00+01:00",asAttributes:true)
        let text = try XCTUnwrap(String(data:packet,encoding:.utf8))
        let named = Data(text.replacingOccurrences(of:"rdf:about=\"\"",
            with:"rdf:about=\"uuid:903dad89-0c2e-11de-aa32-f3694bed6de0\"").utf8)
        XCTAssertEqual(try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in:named)["xmp:CreateDate"],
            "2009-03-06T22:15:00+01:00")
        for attribute in ["rdf:nodeID=\"aux\"", "rdf:ID=\"aux\""] {
            let auxiliary = Data(text.replacingOccurrences(of:"rdf:about=\"\"",with:attribute).utf8)
            XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in:auxiliary).isEmpty)
        }
        let outsideRDF = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
          xmlns:xmp="http://ns.adobe.com/xap/1.0/"><rdf:RDF></rdf:RDF><other>
          <rdf:Description rdf:about="" xmp:CreateDate="2030-01-01T00:00:00Z"/>
        </other></x:xmpmeta>
        """.utf8)
        XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in:outsideRDF).isEmpty)
        let entity = Data(("<!DOCTYPE x:xmpmeta [<!ENTITY date '2030-01-01T00:00:00Z'>]>"
            + text.replacingOccurrences(of:"2009-03-06T22:15:00+01:00",with:"&date;")).utf8)
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in:entity))
        let conflict = xmpCaptureDatePacket("2009-03-06T22:15:00+01:00",asAttributes:false,
            additionalFields:[("xmp:CreateDate","2030-01-01T00:00:00Z")])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in:conflict))
    }
}

extension CaptureTimeZoneRegressionTests {
    private func writeCaptureDatePNG(at url: URL, packet: Data, nativeTIFFs: [Data] = []) throws {
        let context = try XCTUnwrap(CGContext(data:nil,width:8,height:8,bitsPerComponent:8,
            bytesPerRow:32,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red:0.2,green:0.55,blue:0.8,alpha:1))
        context.fill(CGRect(x:0,y:0,width:8,height:8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,try XCTUnwrap(context.makeImage()),nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let encoded = try Data(contentsOf:url)
        // The SDK base is entirely synthetic and can include dimension-only
        // EXIF. Remove that default block before adding the exact native
        // groups requested by this fixture; retain every other chunk byte.
        XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(in:encoded)
            .allSatisfy { $0.0 == nil && $0.1 == nil && $0.2 == nil })
        var original = Data(encoded.prefix(8)), cursor = 8
        while cursor < encoded.count {
            guard encoded.count-cursor >= 12 else { return XCTFail("Invalid synthetic PNG chunk") }
            let length = encoded[cursor..<cursor+4].reduce(0) { ($0<<8)|Int($1) }
            guard length <= encoded.count-cursor-12 else { return XCTFail("Invalid synthetic PNG length") }
            let end = cursor+12+length
            if !encoded[cursor+4..<cursor+8].elementsEqual(Data("eXIf".utf8)) {
                original.append(encoded[cursor..<end])
            }
            cursor = end
        }
        // Insert independently encoded metadata after the required 13-byte IHDR.
        func chunk(_ type: String, _ payload: Data) -> Data {
            func big(_ n:UInt32)->Data { Data([UInt8(n>>24),UInt8((n>>16)&255),UInt8((n>>8)&255),UInt8(n&255)]) }
            let body = Data(type.utf8)+payload
            var crc:UInt32 = 0xffff_ffff
            for byte in body {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? (crc>>1)^0xedb8_8320 : crc>>1 }
            }
            return big(UInt32(payload.count))+body+big(crc^0xffff_ffff)
        }
        var additions = Data()
        for native in nativeTIFFs { additions += chunk("eXIf",native) }
        additions += chunk("iTXt",Data("XML:com.adobe.xmp".utf8)+Data([0,0,0,0,0])+packet)
        let fixture = original.prefix(33)+additions+original.dropFirst(33)
        var nativeCount = 0
        cursor = 8
        while cursor < fixture.count {
            let length = fixture[cursor..<cursor+4].reduce(0) { ($0<<8)|Int($1) }
            if fixture[cursor+4..<cursor+8].elementsEqual(Data("eXIf".utf8)) { nativeCount += 1 }
            cursor += length+12
        }
        XCTAssertEqual(nativeCount,nativeTIFFs.count)
        try fixture.write(to:url)
    }

    func testPNGXMPOriginalZoneAndFractionSurviveGPSCopyAndReimport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        for attributes in [false,true] {
            for zone in ["+05:45", ""] {
                let text = "2026-01-07T14:27:24.029"+zone
                let source = root.appendingPathComponent(UUID().uuidString+".png")
                try writeCaptureDatePNG(at:source,packet:xmpCaptureDatePacket(text,asAttributes:attributes))
                let originalHash = SHA256.hash(data:try Data(contentsOf:source))
                XCTAssertTrue(try EXIFOriginalDirectoryPreservation.captureDates(at:source).isEmpty)
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL,nil))
                let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image,0,nil))
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata,nil,
                    "photoshop:DateCreated" as CFString) as String?,text)
                let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:
                    zone.isEmpty ? "2026-01-07T22:27:24Z" : "2026-01-07T08:42:24Z"))
                    .addingTimeInterval(0.029)
                let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
                    horizontalAccuracy:5,source:.importedGPX)
                let profile = MetadataProfile(author:"QA",email:"qa@example.invalid",website:"https://example.invalid",
                    copyrightOverride:"QA",cameraTimeZoneIdentifier:"America/Los_Angeles",
                    cameraClockOffsetSeconds:0,maxMatchInterval:1)
                var input = source
                for _ in 0..<2 {
                    let results = await PhotoMetadataService.shared.process(urls:[input],points:[point],
                        profile:profile,outputDirectory:root)
                    guard case .success(let copy?, let matched, let captured, let difference, true, .photo)
                        = try XCTUnwrap(results.first).outcome else {
                        return XCTFail("PNG must preserve its independent capture date through GPS copy and reimport")
                    }
                    XCTAssertEqual(matched.id,point.id)
                    XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
                    XCTAssertEqual(difference,0,accuracy:0.001)
                    input = copy
                }
                XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),originalHash)
            }
        }
    }

    func testPNGNativeOriginalDatePrecedesConflictingXMPWithoutBorrowingSubseconds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        for offset in [false,true] {
            var fields = [(0x9003,"2026:01:07 14:27:24")]
            if offset { fields += [(0x9011,"+01:00"),(0x9291,"123")] }
            let native = primaryCaptureTIFF(originalFields:fields)
            let source = root.appendingPathComponent(UUID().uuidString+".png")
            try writeCaptureDatePNG(at:source,
                packet:xmpCaptureDatePacket("2030-01-01T01:02:03.999-07:00",asAttributes:true,
                    additionalFields:[("exif:SubsecTimeOriginal","999")]),nativeTIFFs:[native])
            let dates = try EXIFOriginalDirectoryPreservation.captureDates(at:source)
            XCTAssertEqual(dates.first?.0,"2026:01:07 14:27:24")
            let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:
                offset ? "2026-01-07T13:27:24Z" : "2026-01-07T22:27:24Z"))
                .addingTimeInterval(offset ? 0.123 : 0)
            let originalHash = SHA256.hash(data:try Data(contentsOf:source))
            let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
                horizontalAccuracy:5,source:.importedGPX)
            let profile = MetadataProfile(author:"QA",email:"qa@example.invalid",website:"https://example.invalid",
                copyrightOverride:"QA",cameraTimeZoneIdentifier:"America/Los_Angeles",
                cameraClockOffsetSeconds:0,maxMatchInterval:1)
            let results = await PhotoMetadataService.shared.process(urls:[source],points:[point],
                profile:profile,outputDirectory:root)
            switch try XCTUnwrap(results.first).outcome {
            case .success(_,let matched,let captured,let difference,_,.photo),
                 .matchedOnly(let matched,let captured,let difference,.photo,_):
                // A conflicting XMP tree may be rejected by the write gate;
                // the native capture group must still produce the exact match.
                XCTAssertEqual(matched.id,point.id)
                XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
                XCTAssertEqual(difference,0,accuracy:0.001)
            default: XCTFail("PNG native capture date must not borrow conflicting XMP zone or fraction")
            }
            XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),originalHash)
        }
    }

    func testPNGCaptureDateReaderRejectsBrokenCRCAndDuplicateNativeEXIF() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let packet = xmpCaptureDatePacket("2026-01-07T14:27:24.029+05:45",asAttributes:true)
        let source = root.appendingPathComponent("dates.png")
        let native = primaryCaptureTIFF(originalFields:[(0x9003,"2026:01:07 14:27:24")])
        try writeCaptureDatePNG(at:source,packet:packet,nativeTIFFs:[native])
        var damaged = try Data(contentsOf:source)
        damaged[damaged.count-1] ^= 1
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(in:damaged))
        try writeCaptureDatePNG(at:source,packet:packet,nativeTIFFs:[native,native])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.captureDates(at:source))
    }

    func testPNGSingleQuotedXMPKeepsPrivateTextAndDateThroughTwoGPSCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let packet = Data("""
        <?xpacket begin='﻿' id='W5M0MpCehiHzreSzNTczkc9d'?>
        <x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
        <!-- &#x27; here is literal --><?qa literal='&#x27;'?>
        <rdf:Description rdf:about='' xmlns:exif='http://ns.adobe.com/exif/1.0/'
          xmlns:qa='urn:shuttermap:date-test' qa:Memo='旅途 "镜头" — Bob&apos;s camera'>
        <exif:DateTimeOriginal>2026-01-07T14:27:24.029+05:45</exif:DateTimeOriginal>
        <qa:Opaque><![CDATA[旅途 "镜头" — Bob's camera]]></qa:Opaque>
        </rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end='r'?>
        """.utf8)
        let source = root.appendingPathComponent("single-quoted.png")
        try writeCaptureDatePNG(at:source,packet:packet)
        let originalHash = SHA256.hash(data:try Data(contentsOf:source))
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-01-07T08:42:24Z"))
            .addingTimeInterval(0.029)
        let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
            horizontalAccuracy:5,source:.importedGPX)
        let profile = MetadataProfile(author:"QA",email:"qa@example.invalid",website:"https://example.invalid",
            copyrightOverride:"QA",cameraTimeZoneIdentifier:"America/Los_Angeles",
            cameraClockOffsetSeconds:0,maxMatchInterval:1)
        var input = source
        for _ in 0..<2 {
            let results = await PhotoMetadataService.shared.process(urls:[input],points:[point],
                profile:profile,outputDirectory:root)
            guard case .success(let copy?,let matched,let captured,let difference,true,.photo)
                = try XCTUnwrap(results.first).outcome else {
                return XCTFail("A losslessly recognized single-quoted XMP wrapper must support GPS copies")
            }
            XCTAssertEqual(matched.id,point.id)
            XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
            XCTAssertEqual(difference,0,accuracy:0.001)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL,nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image,0,nil))
            for (name,value) in [("Memo","旅途 \"镜头\" — Bob's camera"),("Opaque","旅途 \"镜头\" — Bob's camera")] {
                let tag = ((CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]) ?? []).first {
                    CGImageMetadataTagCopyNamespace($0) as String? == "urn:shuttermap:date-test"
                        && CGImageMetadataTagCopyName($0) as String? == name
                }
                XCTAssertEqual(tag.flatMap { CGImageMetadataTagCopyValue($0) as? String },value)
            }
            input = copy
        }
        let inputHash = SHA256.hash(data:try Data(contentsOf:input))
        let clearResults = await PhotoMetadataService.shared.clearLocations(urls:[input],
            scope:.location,outputDirectory:root)
        guard case .success(let cleared,.photo) = try XCTUnwrap(clearResults.first).outcome else {
            return XCTFail("Clearing GPS must retain the complete XMP capture time and private text")
        }
        let reimport = await PhotoMetadataService.shared.process(urls:[cleared],points:[point],
            profile:profile,outputDirectory:root)
        guard case .success(_,let matched,let captured,let difference,true,.photo)
            = try XCTUnwrap(reimport.first).outcome else {
            return XCTFail("A GPS-cleared PNG must reimport at the same absolute capture time")
        }
        XCTAssertEqual(matched.id,point.id)
        XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
        XCTAssertEqual(difference,0,accuracy:0.001)
        let clearedImage = try XCTUnwrap(CGImageSourceCreateWithURL(cleared as CFURL,nil))
        let clearedMetadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(clearedImage,0,nil))
        for (name,value) in [("Memo","旅途 \"镜头\" — Bob's camera"),("Opaque","旅途 \"镜头\" — Bob's camera")] {
            let tag = ((CGImageMetadataCopyTags(clearedMetadata) as? [CGImageMetadataTag]) ?? []).first {
                CGImageMetadataTagCopyNamespace($0) as String? == "urn:shuttermap:date-test"
                    && CGImageMetadataTagCopyName($0) as String? == name
            }
            XCTAssertEqual(tag.flatMap { CGImageMetadataTagCopyValue($0) as? String },value)
        }
        XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:input)),inputHash)
        XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),originalHash)
    }

    func testPNGUnsafeNumericAndCDATALiteralsFailClosedWithoutOutputOrSourceChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:qa="urn:shuttermap:date-test"
          qa:NumericReference="Bob&#x27;s camera">
        <exif:DateTimeOriginal>2026-01-07T14:27:24.029+05:45</exif:DateTimeOriginal>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        for cdata in [false,true] {
        let source = root.appendingPathComponent(cdata ? "cdata-literal.png" : "numeric-reference.png")
        let sourcePacket = cdata ? Data(String(decoding:packet,as:UTF8.self)
            .replacingOccurrences(of:"qa:NumericReference=\"Bob&#x27;s camera\"",with:"")
            .replacingOccurrences(of:"</rdf:Description>",
                with:"<qa:Opaque><![CDATA[literal &#x27;]]></qa:Opaque></rdf:Description>").utf8) : packet
        try writeCaptureDatePNG(at:source,packet:sourcePacket)
        let originalHash = SHA256.hash(data:try Data(contentsOf:source))
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL,nil))
        XCTAssertTrue(try PNGEmbeddedXMPPolicy.requiresFailClosed(at:source,
            sourceMetadata:CGImageSourceCopyMetadataAtIndex(image,0,nil)))
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-01-07T08:42:24Z"))
            .addingTimeInterval(0.029)
        let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
            horizontalAccuracy:5,source:.importedGPX)
        let profile = MetadataProfile(author:"QA",email:"qa@example.invalid",website:"https://example.invalid",
            copyrightOverride:"QA",cameraTimeZoneIdentifier:"America/Los_Angeles",
            cameraClockOffsetSeconds:0,maxMatchInterval:1)
        let before = try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
        let results = await PhotoMetadataService.shared.process(urls:[source],points:[point],
            profile:profile,outputDirectory:root)
        guard case .matchedOnly(_,let captured,let difference,.photo,_)
            = try XCTUnwrap(results.first).outcome else {
            return XCTFail("XMP the SDK cannot preserve must retain the original and create no output")
        }
        XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
        XCTAssertEqual(difference,0,accuracy:0.001)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path).sorted(),before)
        XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),originalHash)
        }
    }

    func testXMPExactLineFeedReferencePreservesTextAndAttributeValues() throws {
        let expected = "Field notes\nsecond line"
        for attribute in [false,true] {
            let value = "Field notes&#xA;second line"
            let body = attribute ? " qa:Memo=\"\(value)\"/>"
                : "><qa:Memo>\(value)</qa:Memo></rdf:Description>"
            let packet = Data(("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
                + "<rdf:Description rdf:about=\"\" xmlns:qa=\"urn:shuttermap:date-test\""+body
                + "</rdf:RDF></x:xmpmeta>").utf8)
            XCTAssertNoThrow(try XMPPacketReadWriteSafety.validate(packet))
            let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata,nil,"qa:Memo" as CFString) as String?,expected)
            let serialized = try XCTUnwrap(CGImageMetadataCreateXMPData(metadata,nil) as Data?)
            XCTAssertNoThrow(try XMPPacketReadWriteSafety.validate(serialized))
            let restored = try XCTUnwrap(CGImageMetadataCreateFromXMPData(serialized as CFData))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(restored,nil,"qa:Memo" as CFString) as String?,expected)
        }
        for unsafe in ["<r>Bob&#x27;s camera</r>","<r a=\"Bob&#x27;s camera\"/>",
                       "<r><![CDATA[literal &#xA;]]></r>","<r a=&#xA;/>","<r>missing &#xA</r>",
                       "&#xA;<r/>","<r/>&#xA;","<r 'not-an-attribute&#xA;'/>"] {
            XCTAssertThrowsError(try XMPPacketReadWriteSafety.validate(Data(unsafe.utf8)))
        }
    }

    private func writeCaptureDateJPEG(at source: URL, packet: Data) throws {
        let context = try XCTUnwrap(CGContext(data:nil,width:8,height:8,
            bitsPerComponent:8,bytesPerRow:32,space:CGColorSpaceCreateDeviceRGB(),
            bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL,
            UTType.jpeg.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,try XCTUnwrap(context.makeImage()),nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let base = try Data(contentsOf:source)
        let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8)+packet
        let size = payload.count+2
        let app1 = Data([0xff,0xe1,UInt8(size>>8),UInt8(size&255)])+payload
        try (base.prefix(2)+app1+base.dropFirst(2)).write(to:source)
    }

    func testJPEGAndHEIFRejectXMPValuesTheSDKCannotPreserveDuringGPSWriteAndClear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-01-07T08:42:24Z"))
            .addingTimeInterval(0.029)
        let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
            horizontalAccuracy:5,source:.importedGPX)
        let profile = MetadataProfile(author:"QA",email:"",website:"",copyrightOverride:"",
            cameraTimeZoneIdentifier:"America/Los_Angeles",cameraClockOffsetSeconds:0,maxMatchInterval:1)
        for heif in [false,true] {
            for cdata in [false,true] {
                let attribute = cdata ? "" : "qa:NumericReference=\"Bob&#x27;s camera\""
                let leaf = cdata ? "<qa:Opaque><![CDATA[literal &#x27;]]></qa:Opaque>" : ""
                let packet = Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
                  xmlns:qa="urn:shuttermap:date-test" \(attribute)>
                <exif:DateTimeOriginal>2026-01-07T14:27:24.029+05:45</exif:DateTimeOriginal>
                <exif:GPSLatitude>31,14.4N</exif:GPSLatitude><exif:GPSLongitude>121,28.8E</exif:GPSLongitude>
                \(leaf)</rdf:Description></rdf:RDF></x:xmpmeta>
                """.utf8)
                let source = root.appendingPathComponent(UUID().uuidString+(heif ? ".heic" : ".jpg"))
                if heif {
                    try await writeXMPCaptureDateHEIC(at:source,packet:packet)
                    XCTAssertEqual(try HEIFOriginalContainerPreservation.primaryXMPPackets(
                        in:Data(contentsOf:source)),[packet])
                } else {
                    try writeCaptureDateJPEG(at:source,packet:packet)
                    XCTAssertEqual(try JPEGCopiedXMPPreservation.standardXMPPackets(
                        in:Data(contentsOf:source)),[packet])
                }
                let hash = SHA256.hash(data:try Data(contentsOf:source))
                let before = try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
                let rendered = root.appendingPathComponent("unsafe-render.\(heif ? "heic" : "jpg")")
                XCTAssertThrowsError(try PhotoLibraryRenderedPhotoWriter.write(sourceURL:source,
                    destinationURL:rendered,outputType:heif ? .heic : .jpeg))
                let tagged = await PhotoMetadataService.shared.process(urls:[source],points:[point],
                    profile:profile,outputDirectory:root)
                guard case .matchedOnly(_,let captured,let difference,.photo,_)
                    = try XCTUnwrap(tagged.first).outcome else {
                    return XCTFail("Unsafe source XMP must never produce a lossy GPS copy")
                }
                XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
                XCTAssertEqual(difference,0,accuracy:0.001)
                let cleared = await PhotoMetadataService.shared.clearLocations(urls:[source],
                    scope:.location,outputDirectory:root)
                guard case .failure = try XCTUnwrap(cleared.first).outcome else {
                    return XCTFail("Unsafe source XMP must never produce a lossy cleared copy")
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path).sorted(),before)
                XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),hash)
            }
        }
    }

    func testJPEGAndHEIFKeepSafePrivateXMPTextDuringGPSWriteAndClear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <r:Description r:about='' xmlns:exif='http://ns.adobe.com/exif/1.0/'
          xmlns:qa='urn:shuttermap:date-test' qa:Memo='旅途 "镜头" — Bob&apos;s camera'>
        <!-- &#x27; is literal here --><?qa literal='&#x27;'?>
        <exif:DateTimeOriginal>2026-01-07T14:27:24.029+05:45</exif:DateTimeOriginal>
        <qa:Opaque><![CDATA[旅途 "镜头" — Bob's camera]]></qa:Opaque>
        </r:Description></r:RDF></x:xmpmeta>
        """.utf8)
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-01-07T08:42:24Z"))
            .addingTimeInterval(0.029)
        let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,
            horizontalAccuracy:5,source:.importedGPX)
        let profile = MetadataProfile(author:"QA",email:"",website:"",copyrightOverride:"",
            cameraTimeZoneIdentifier:"America/Los_Angeles",cameraClockOffsetSeconds:0,maxMatchInterval:1)
        for heif in [false,true] {
            let source = root.appendingPathComponent(UUID().uuidString+(heif ? ".heic" : ".jpg"))
            if heif { try await writeXMPCaptureDateHEIC(at:source,packet:packet) }
            else { try writeCaptureDateJPEG(at:source,packet:packet) }
            let hash = SHA256.hash(data:try Data(contentsOf:source))
            let tagged = await PhotoMetadataService.shared.process(urls:[source],points:[point],
                profile:profile,outputDirectory:root)
            guard case .success(let output?,_,let captured,let difference,true,.photo)
                = try XCTUnwrap(tagged.first).outcome else { return XCTFail("Safe private XMP must support GPS writes") }
            XCTAssertEqual(captured.timeIntervalSince(expected),0,accuracy:0.001)
            XCTAssertEqual(difference,0,accuracy:0.001)
            let clear = await PhotoMetadataService.shared.clearLocations(urls:[output],scope:.location,outputDirectory:root)
            guard case .success(let cleared,.photo) = try XCTUnwrap(clear.first).outcome else {
                return XCTFail("Safe private XMP must support GPS clearing")
            }
            for url in [output,cleared] {
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL,nil))
                let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image,0,nil))
                let tags = ((CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]) ?? [])
                for name in ["Memo","Opaque"] {
                    let tag = tags.first { CGImageMetadataTagCopyNamespace($0) as String? == "urn:shuttermap:date-test"
                        && CGImageMetadataTagCopyName($0) as String? == name }
                    XCTAssertEqual(tag.flatMap { CGImageMetadataTagCopyValue($0) as? String },"旅途 \"镜头\" — Bob's camera")
                }
            }
            let reimport = await PhotoMetadataService.shared.process(urls:[cleared],points:[point],profile:profile,outputDirectory:root)
            guard case .success(_,_,let clearedDate,_,true,.photo) = try XCTUnwrap(reimport.first).outcome else {
                return XCTFail("Safe private XMP must reimport after clearing")
            }
            XCTAssertEqual(clearedDate.timeIntervalSince(expected),0,accuracy:0.001)
            XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),hash)
        }
    }

    private func extendedXMPFixture(_ packet: Data) -> (reference: Data, guid: String, payloads: [Data]) {
        let guid = Insecure.MD5.hash(data:packet).map { String(format:"%02X",$0) }.joined()
        let reference = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmpNote="http://ns.adobe.com/xmp/note/" xmpNote:HasExtendedXMP="\(guid)"/>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        func big(_ n:Int)->Data { Data((0..<4).map { UInt8(truncatingIfNeeded:n>>(24-8*$0)) }) }
        let payloads = stride(from:0,to:packet.count,by:64_000).map { start in
            Data("http://ns.adobe.com/xmp/extension/\0".utf8)+Data(guid.utf8)+big(packet.count)+big(start)
                + packet.subdata(in:start..<min(start+64_000,packet.count))
        }
        return (reference,guid,payloads)
    }

    func testExtendedJPEGXMPReassemblyRejectsGapsOverlapsAndInvalidBounds() throws {
        let packet = Data(("<root>"+String(repeating:"a",count:140_000)+"</root>").utf8)
        let fixture = extendedXMPFixture(packet)
        XCTAssertEqual(try JPEGCopiedXMPPreservation.extensionReference(in:fixture.reference),fixture.guid)
        XCTAssertEqual(try JPEGCopiedXMPPreservation.extensionReference(in:fixture.reference+Data([0,0])),fixture.guid)
        XCTAssertThrowsError(try JPEGCopiedXMPPreservation.extensionReference(
            in:fixture.reference+Data([0])+Data("<hidden/>".utf8)))
        let alternate = Data("""
        <m:xmpmeta xmlns:m='adobe:ns:meta/'><r:RDF xmlns:r='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
        <r:Description r:about='' xmlns:n='http://ns.adobe.com/xmp/note/'><n:HasExtendedXMP>\(fixture.guid)</n:HasExtendedXMP>
        </r:Description></r:RDF></m:xmpmeta>
        """.utf8)
        XCTAssertEqual(try JPEGCopiedXMPPreservation.extensionReference(in:alternate),fixture.guid)
        XCTAssertEqual(try JPEGExtendedXMPPacketReader.reassemble(app1Payloads:Array(fixture.payloads.reversed()),
            referencedGUID:fixture.guid),packet)
        let header = Data("http://ns.adobe.com/xmp/extension/\0".utf8).count
        func replacing(_ payload:Data,at offset:Int,with value:Int)->Data {
            var result = payload
            result.replaceSubrange(offset..<offset+4,with:Data((0..<4).map { UInt8(truncatingIfNeeded:value>>(24-8*$0)) }))
            return result
        }
        var invalid: [[Data]] = [[],fixture.payloads+[fixture.payloads[0]],Array(fixture.payloads.dropLast())]
        for offset in [63_999,64_001,packet.count+1] {
            var parts = fixture.payloads
            parts[1] = replacing(parts[1],at:header+36,with:offset); invalid.append(parts)
        }
        var oversized = fixture.payloads
        oversized[0] = replacing(oversized[0],at:header+32,with:16*1024*1024+1); invalid.append(oversized)
        var mismatch = fixture.payloads
        mismatch[0][header] = mismatch[0][header] == 65 ? 66 : 65; invalid.append(mismatch)
        for parts in invalid {
            XCTAssertThrowsError(try JPEGExtendedXMPPacketReader.reassemble(app1Payloads:parts,referencedGUID:fixture.guid))
        }
        XCTAssertThrowsError(try JPEGExtendedXMPPacketReader.reassemble(app1Payloads:fixture.payloads,referencedGUID:nil))
        var changed = fixture.payloads
        changed[0][changed[0].count-1] ^= 1
        XCTAssertThrowsError(try JPEGExtendedXMPPacketReader.reassemble(app1Payloads:changed,referencedGUID:fixture.guid))
    }

    func testExtendedJPEGXMPKeepsNormalLargeTextAndRejectsRisksAcrossFragmentBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-01-07T08:42:24Z"))
            .addingTimeInterval(0.029)
        let point = LocationPoint(timestamp:expected,latitude:31.24,longitude:121.48,horizontalAccuracy:5,source:.importedGPX)
        let profile = MetadataProfile(author:"QA",email:"",website:"",copyrightOverride:"",
            cameraTimeZoneIdentifier:"America/Los_Angeles",cameraClockOffsetSeconds:0,maxMatchInterval:1)
        for mode in ["normal","numeric","cdata"] {
            let opening = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:qa="urn:shuttermap:date-test" xmlns:exif="http://ns.adobe.com/exif/1.0/">
            <exif:DateTimeOriginal>2026-01-07T14:27:24.029+05:45</exif:DateTimeOriginal>
            <exif:GPSLatitude>31,14.4N</exif:GPSLatitude><exif:GPSLongitude>121,28.8E</exif:GPSLongitude><qa:PrivateText>
            """ + (mode == "cdata" ? "<![CDATA[" : "")
            let token = mode == "normal" ? "safe camera" : "&#x27;"
            let padding = String(repeating:"a",count:63_999-opening.utf8.count)
            let value = padding+token+String(repeating:"b",count:76_000)
            let closing = (mode == "cdata" ? "]]>" : "")+"</qa:PrivateText></rdf:Description></rdf:RDF></x:xmpmeta>"
            let packet = Data((opening+value+closing).utf8)
            let fixture = extendedXMPFixture(packet)
            if mode != "normal" {
                XCTAssertEqual(packet[63_999],38); XCTAssertEqual(packet[64_000],35)
            }
            let source = root.appendingPathComponent("extended-\(mode).jpg")
            try writeCaptureDateJPEG(at:source,packet:fixture.reference)
            let base = try Data(contentsOf:source)
            var extensions = Data()
            for payload in fixture.payloads {
                let length = payload.count+2
                extensions += Data([0xff,0xe1,UInt8(length>>8),UInt8(length&255)])+payload
            }
            try (base.prefix(2)+extensions+base.dropFirst(2)).write(to:source)
            let hash = SHA256.hash(data:try Data(contentsOf:source))
            let packets = try JPEGCopiedXMPPreservation.sourceXMPPackets(in:Data(contentsOf:source))
            XCTAssertEqual(packets.last,packet)
            let before = try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
            let tagged = await PhotoMetadataService.shared.process(urls:[source],points:[point],profile:profile,outputDirectory:root)
            let cleared = await PhotoMetadataService.shared.clearLocations(urls:[source],scope:.location,outputDirectory:root)
            if mode == "normal" {
                guard case .success(let output?,_,let date,_,true,.photo) = try XCTUnwrap(tagged.first).outcome,
                      case .success(let clearedURL,.photo) = try XCTUnwrap(cleared.first).outcome else {
                    return XCTFail("A valid 140 KB extension must retain normal GPS write and clear support")
                }
                XCTAssertEqual(date.timeIntervalSince(expected),0,accuracy:0.001)
                for url in [output,clearedURL] {
                    let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL,nil))
                    let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image,0,nil))
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata,nil,"qa:PrivateText" as CFString) as String?,value)
                }
            } else {
                guard case .matchedOnly = try XCTUnwrap(tagged.first).outcome,
                      case .failure = try XCTUnwrap(cleared.first).outcome else {
                    return XCTFail("Unsafe original XML split across APP1 fragments must produce no output")
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path).sorted(),before)
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL,nil))
                let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image,0,nil))
                let donor = root.appendingPathComponent("restore-donor.jpg")
                try Data(contentsOf:source).write(to:donor)
                let donorHash = SHA256.hash(data:try Data(contentsOf:donor))
                XCTAssertThrowsError(try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL:source,
                    metadataURL:donor,replacingXMPWith:metadata))
                XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:donor)),donorHash)
            }
            XCTAssertEqual(SHA256.hash(data:try Data(contentsOf:source)),hash)
        }
    }
}

extension CaptureTimeZoneRegressionTests {
    func testDownloadedTenBitHIFMatchesGPXWithoutLibraryHints() async throws {
        guard let corpus = ProcessInfo.processInfo.environment["SHUTTERMAP_TEN_BIT_HIF_CORPUS"] else {
            throw XCTSkip("Requires downloaded 10-bit HLG and PQ HIF samples")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Sony has an explicit -07:00 offset. Canon has none, so the configured
        // Asia/Shanghai camera time zone determines its independent GPX time.
        // The Sony original EXIF contains SubsecTimeOriginal=994.
        for (name, utc, subsecond) in [("DSC00013.HIF", "2026-05-30T01:40:32Z", 0.994),
                                       ("IMG_5499cpq.HIF", "2026-01-07T06:27:24Z", 0.0)] {
            try await assertExactMatch(URL(fileURLWithPath: corpus).appendingPathComponent(name),
                date: XCTUnwrap(ISO8601DateFormatter().date(from: utc)).addingTimeInterval(subsecond),
                clock: 0, output: root)
        }
    }
}

extension CaptureTimeZoneRegressionTests {
    func testHEIFNativeExifRelocationPreservesImageBytesAndRejectsInvalidBounds() throws {
        guard let corpus = ProcessInfo.processInfo.environment["SHUTTERMAP_TEN_BIT_HIF_CORPUS"] else {
            throw XCTSkip("Requires downloaded 10-bit HIF samples")
        }
        for name in ["DSC00013.HIF", "IMG_5499cpq.HIF"] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: corpus).appendingPathComponent(name))
            let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(bytes).first)
            let tiff = bytes.subdata(in: range)
            let result = try HEIFOriginalContainerPreservation.transplant(source: bytes, donor: bytes, mergedTIFF: tiff)
            XCTAssertTrue(result[range].allSatisfy { $0 == 0 }, "Superseded EXIF must be erased")
            let relocated = try XCTUnwrap(ExifNumericPreservation.exifRanges(result).first)
            XCTAssertEqual(result.subdata(in: relocated), tiff)
            try ExifNumericPreservation.verifyHEIFImageConfiguration(source: bytes, output: result)
            XCTAssertEqual(try HEIFOriginalContainerPreservation.transplant(source: result, donor: result, mergedTIFF: tiff).subdata(in: range), Data(count: range.count))
            for length in [0, 7, 12, bytes.count-1] {
                XCTAssertThrowsError(try HEIFOriginalContainerPreservation.transplant(source: Data(bytes.prefix(length)),
                    donor: bytes, mergedTIFF: tiff))
            }
        }
    }
}

extension CaptureTimeZoneRegressionTests {
    func testHEIFNativeExifPreservesLargeCameraBlocksWithoutRelaxingJPEGCapacity() throws {
        func word(_ n: Int, _ size: Int) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded: n >> ($0*8)) })
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ slot: Data) -> Data {
            word(tag,2)+word(type,2)+word(count,4)+slot
        }
        let header = Data([0x49,0x49,42,0,8,0,0,0])
        let cameraData = Data(repeating: 0xa7, count: 70_000)
        let source = header+word(2,2)
            + entry(0x013b,2,4,Data("OLD\0".utf8))
            + entry(0xc4a5,7,cameraData.count,word(38,4))
            + word(0,4)+cameraData
        let donor = header+word(1,2)+entry(0x013b,2,4,Data("NEW\0".utf8))+word(0,4)
        let merged = try EXIFOriginalDirectoryPreservation.mergeTIFF(source: source, donor: donor)
        XCTAssertEqual(merged.subdata(in: 38..<source.count), cameraData)
        XCTAssertNil(merged.range(of: Data("OLD\0".utf8)))
        XCTAssertNotNil(merged.range(of: Data("NEW\0".utf8)))
        let cleared = try EXIFOriginalDirectoryPreservation.mergeTIFF(source: merged,
            donor: header+word(0,2)+word(0,4))
        XCTAssertEqual(cleared.subdata(in: 38..<source.count), cameraData)
        XCTAssertNil(cleared.range(of: Data("NEW\0".utf8)))
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.mergeTIFF(source: source,
            donor: donor, capacity: 65_527))
    }
}

extension CaptureTimeZoneRegressionTests {
    func testTenBitHEICHEIFAndHIFAliasesRetainHDRAndOriginalExtension() async throws {
        guard let corpus = ProcessInfo.processInfo.environment["SHUTTERMAP_TEN_BIT_HIF_CORPUS"] else {
            throw XCTSkip("Requires downloaded 10-bit HIF samples")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.24, longitude: 121.48,
            horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "QA", email: "qa@example.invalid", website: "https://example.invalid",
            copyrightOverride: "QA", cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for name in ["DSC00013.HIF", "IMG_5499cpq.HIF"] {
            let original = try Data(contentsOf: URL(fileURLWithPath: corpus).appendingPathComponent(name))
            for ext in ["heic", "heif", "hif"] {
                // The same original bytes test filename routing, not extra camera samples.
                let input = root.appendingPathComponent(UUID().uuidString+"."+ext)
                try original.write(to: input)
                let output = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: input,
                    originalFilename: input.lastPathComponent, point: point, captureDate: date,
                    profile: profile, outputDirectory: root)
                XCTAssertEqual(output.pathExtension, ext)
                try ExifNumericPreservation.verifyHEIFImageConfiguration(source: original,
                    output: Data(contentsOf: output))
                let cleared = await PhotoMetadataService.shared.clearLocations(urls: [output], scope: .all, outputDirectory: root)
                guard let result = cleared.first, case .success(let url, _) = result.outcome else {
                    XCTFail("\(name) \(ext): \(cleared)"); continue
                }
                XCTAssertEqual(url.pathExtension, ext)
                try ExifNumericPreservation.verifyHEIFImageConfiguration(source: original,
                    output: Data(contentsOf: url))
                XCTAssertEqual(try Data(contentsOf: input), original)
            }
        }
    }
}
