import XCTest
import AVFoundation
import CryptoKit
import CoreGraphics
import CoreLocation
import CoreVideo
import Photos
import ImageIO
import UniformTypeIdentifiers
@testable import ShutterMap

private final class PhotoAuthorizationTestRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (PHAuthorizationStatus) -> Void)?
    private var starts = 0

    func start(_ callback: @escaping @Sendable (PHAuthorizationStatus) -> Void) {
        lock.withLock {
            starts += 1
            self.callback = callback
        }
    }

    func deliver(_ status: PHAuthorizationStatus) {
        let callback = lock.withLock { self.callback }
        callback?(status)
    }

    var requestCount: Int { lock.withLock { starts } }
}

extension MediaAuditRegressionTests {
    func testPhotoAuthorizationWaitPreservesSDKResult() async throws {
        for status: PHAuthorizationStatus in [.authorized, .limited, .denied, .restricted] {
            let request = PhotoAuthorizationTestRequest()
            let actual = try await PhotoLibrarySaver.waitForAuthorization { completion in
                request.start(completion)
                request.deliver(status)
            }
            XCTAssertEqual(actual, status)
            XCTAssertEqual(request.requestCount, 1)
        }
    }

    func testPhotoAuthorizationWaitPreexistingCancellationDoesNotRequestAccess() async {
        let request = PhotoAuthorizationTestRequest()
        let task = Task {
            do {
                _ = try await PhotoLibrarySaver.waitForAuthorization { completion in
                    request.start(completion)
                    request.deliver(.authorized)
                }
                XCTFail("A cancelled batch must not request access or continue")
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Expected cancellation, received \(error)")
                return false
            }
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(request.requestCount, 0)
    }

    func testPhotoAuthorizationPendingCancellationFinishesBeforeLateSDKCallbacks() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("must-not-save-after-cancellation")
        let request = PhotoAuthorizationTestRequest()
        let started = expectation(description: "Authorization SDK request started")
        let stopped = expectation(description: "Cancellation finishes without an SDK answer")
        stopped.assertForOverFulfill = true
        let task = Task {
            do {
                _ = try await PhotoLibrarySaver.waitForAuthorization { completion in
                    request.start(completion)
                    started.fulfill()
                }
                try Data("unexpected save".utf8).write(to: marker)
                XCTFail("A cancelled authorization wait must not continue to a save")
                return false
            } catch is CancellationError {
                stopped.fulfill()
                return true
            } catch {
                XCTFail("Expected cancellation, received \(error)")
                return false
            }
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        // This must complete while the SDK callback remains deliberately held.
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        request.deliver(.authorized)
        request.deliver(.denied)
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        request.deliver(.authorized)
        XCTAssertEqual(request.requestCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testPhotoAuthorizationRepeatedSDKCallbacksContinueSaveOnlyOnce() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("saved-after-authorization")
        let request = PhotoAuthorizationTestRequest()
        let started = expectation(description: "Authorization callback installed")
        var writes = 0
        let task = Task {
            let status = try await PhotoLibrarySaver.waitForAuthorization { completion in
                request.start(completion)
                started.fulfill()
            }
            writes += 1
            try Data("one save".utf8).write(to: marker)
            return status
        }
        await fulfillment(of: [started], timeout: 3)
        request.deliver(.authorized)
        request.deliver(.denied)
        let status = try await task.value
        XCTAssertEqual(status, .authorized)
        request.deliver(.limited)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try Data(contentsOf: marker), Data("one save".utf8))
    }

    func testPhotoAuthorizationCancellationAfterSDKAnswerStillPreventsSave() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("must-not-save-after-answer-race")
        let task = Task {
            do {
                _ = try await PhotoLibrarySaver.waitForAuthorization { completion in
                    completion(.authorized)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                try Data("unexpected save".utf8).write(to: marker)
                XCTFail("Cancellation after the SDK answer must still stop the batch")
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Expected cancellation, received \(error)")
                return false
            }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}

private final class PhotoBatchReplacementTestRecorder: @unchecked Sendable {
    struct Record: Equatable, Sendable { let item: Int; let identifier: String }
    private let lock = NSLock()
    private var commits: [[Int]] = []
    private var records: [Record] = []
    func submit(_ items: [Int]) { lock.withLock { commits.append(items) } }
    func record(_ item: Int, _ identifier: String) {
        lock.withLock { records.append(Record(item: item, identifier: identifier)) }
    }
    var snapshot: (commits: [[Int]], records: [Record]) { lock.withLock { (commits, records) } }
}

private final class PhotoBatchReplacementTestCommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String], Error>?
    func wait(started: @Sendable () -> Void) async throws -> [String] {
        try await withCheckedThrowingContinuation { waiting in
            lock.withLock { continuation = waiting }
            started()
        }
    }
    func finish(_ result: Result<[String], Error>) {
        let waiting = lock.withLock {
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume(with: result)
    }
}

extension MediaAuditRegressionTests {
    func testShareAllIncludesBothResourcesForTwoLivePhotosAndAStillInResultOrder() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.5,
                                  horizontalAccuracy: 5, source: .importedGPX)
        let firstImage = URL(fileURLWithPath: "/tmp/share-first.heic")
        let firstVideo = URL(fileURLWithPath: "/tmp/share-first.mov")
        let secondImage = URL(fileURLWithPath: "/tmp/share-second.jpg")
        let secondVideo = URL(fileURLWithPath: "/tmp/share-second.mov")
        let stillImage = URL(fileURLWithPath: "/tmp/share-still.png")
        let results = [
            TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/source-first.heic"), sourceName: "first.heic",
                outcome: .success(outputURL: firstImage, point: point, captureDate: date,
                    timeDifference: 0, embeddedGPS: true, mediaKind: .photo), pairedVideoURL: firstVideo),
            TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/source-second.jpg"), sourceName: "second.jpg",
                outcome: .success(outputURL: secondImage, point: point, captureDate: date,
                    timeDifference: 0, embeddedGPS: true, mediaKind: .photo), pairedVideoURL: secondVideo),
            TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/source-still.png"), sourceName: "still.png",
                outcome: .success(outputURL: stillImage, point: point, captureDate: date,
                    timeDifference: 0, embeddedGPS: true, mediaKind: .photo))
        ]
        let selection = PhotoTaggerShareSelectionPolicy.selection(results: results, mode: .copy)
        XCTAssertEqual(selection.resultCount, 3)
        XCTAssertTrue(selection.canShareAll)
        XCTAssertEqual(selection.urls, [firstImage, firstVideo, secondImage, secondVideo, stillImage],
                       "Bulk export must include each Live Photo's image and paired video together in result order")
    }

    func testShareAllExcludesUnavailableAndReplacementResultsWhileRAWExportsOnlyXMP() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.5,
                                  horizontalAccuracy: 5, source: .importedGPX)
        func success(_ name: String, output: URL?, embeddedGPS: Bool = true,
                     mediaKind: TaggedMediaKind = .photo) -> TaggedPhotoResult {
            TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/\(name)"), sourceName: name,
                outcome: .success(outputURL: output, point: point, captureDate: date,
                    timeDifference: 0, embeddedGPS: embeddedGPS, mediaKind: mediaKind))
        }
        let xmp = URL(fileURLWithPath: "/tmp/exported-original.xmp")
        let raw = success("original.dng", output: xmp, embeddedGPS: false, mediaKind: .rawPhoto)
        let replacement = success("replacement.jpg", output: URL(fileURLWithPath: "/tmp/replaced.jpg"))
        let nilOutput = success("missing.jpg", output: nil)
        let unembedded = success("unembedded.png", output: URL(fileURLWithPath: "/tmp/unembedded-copy.png"), embeddedGPS: false)
        let failed = TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/failed.jpg"), sourceName: "failed.jpg",
            outcome: .failure(message: "No matching point"))
        let matchedOnly = TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/matched.jpg"), sourceName: "matched.jpg",
            outcome: .matchedOnly(point: point, captureDate: date, timeDifference: 0,
                mediaKind: .photo, outputMessage: "No output"))
        let selection = PhotoTaggerShareSelectionPolicy.selection(
            results: [failed, replacement, matchedOnly, nilOutput, unembedded, raw], mode: .copy,
            modeByURL: [replacement.sourceURL: .replace]
        )
        XCTAssertEqual(selection.resultCount, 1, "Only completed, shareable copy results count toward Export All")
        XCTAssertEqual(selection.urls, [xmp], "A RAW export shares its XMP without adding the original RAW file")
        XCTAssertFalse(selection.canShareAll, "Excluded rows must not turn one exportable result into a bulk export")
        XCTAssertTrue(PhotoTaggerShareSelectionPolicy.selection(results: [raw], mode: .replace).urls.isEmpty)
        XCTAssertEqual(PhotoTaggerShareSelectionPolicy.selection(
            results: [raw], mode: .replace, modeByURL: [raw.sourceURL: .copy]
        ).urls, [xmp], "Each result must use its processed output mode")
    }

    func testOneLivePhotoRemainsOneResultForShareAllAvailability() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.5,
                                  horizontalAccuracy: 5, source: .importedGPX)
        let image = URL(fileURLWithPath: "/tmp/single-live.heic")
        let video = URL(fileURLWithPath: "/tmp/single-live.mov")
        let result = TaggedPhotoResult(sourceURL: URL(fileURLWithPath: "/tmp/source-live.heic"), sourceName: "live.heic",
            outcome: .success(outputURL: image, point: point, captureDate: date,
                timeDifference: 0, embeddedGPS: true, mediaKind: .photo), pairedVideoURL: video)
        let selection = PhotoTaggerShareSelectionPolicy.selection(results: [result], mode: .copy)
        XCTAssertEqual(selection.urls, [image, video])
        XCTAssertEqual(selection.resultCount, 1, "A Live Photo's two resources are one user result")
        XCTAssertFalse(selection.canShareAll, "One Live Photo must keep the existing single-result button behavior")
    }

    func testPhotoBatchAlbumInsertionsPreserveAdjacentAndSeparatedCustomOrder() throws {
        let cases: [([String], [Int], [String], [String])] = [
            (["head", "old-a", "old-b", "tail"], [1, 2], ["new-a", "new-b"],
             ["head", "new-a", "new-b", "tail"]),
            (["head", "old-a", "middle", "old-b", "tail"], [1, 3], ["new-a", "new-b"],
             ["head", "new-a", "middle", "new-b", "tail"]),
            (["old-a", "middle", "old-b"], [0, 2], ["new-a", "new-b"],
             ["new-a", "middle", "new-b"])
        ]
        for (original, indices, replacements, expected) in cases {
            let insertionIndices = try PhotoLibraryAssetReplacement.albumInsertionIndexes(indices)
            let album = NSMutableArray(array: original)
            album.insert(replacements, at: IndexSet(insertionIndices))
            let originals = Set(indices.map { original[$0] })
            let afterDeletion = try XCTUnwrap(album as? [String]).filter { !originals.contains($0) }
            XCTAssertEqual(afterDeletion, expected,
                "One batch insertion followed by deleting originals must preserve album order")
        }
        let originals = (0..<32).map { "old-\($0)" }, replacements = (0..<32).map { "new-\($0)" }
        let album = NSMutableArray(array: ["head"] + originals + ["tail"])
        album.insert(replacements, at: IndexSet(try PhotoLibraryAssetReplacement.albumInsertionIndexes(Array(1...32))))
        XCTAssertEqual(try XCTUnwrap(album as? [String]).filter { !$0.hasPrefix("old-") },
            ["head"] + replacements + ["tail"])
    }

    func testPhotoBatchAlbumInsertionIndexesRejectAmbiguityAndOverflow() throws {
        XCTAssertEqual(try PhotoLibraryAssetReplacement.albumInsertionIndexes([]), [])
        XCTAssertEqual(try PhotoLibraryAssetReplacement.albumInsertionIndexes([0]), [0])
        XCTAssertEqual(try PhotoLibraryAssetReplacement.albumInsertionIndexes([Int.max]), [Int.max])
        for indices in [[-1], [1, 1], [2, 1], [Int.max - 1, Int.max]] {
            XCTAssertThrowsError(try PhotoLibraryAssetReplacement.albumInsertionIndexes(indices))
        }
    }

    func testPhotoBatchCommitSubmitsOnceAndRecordsEveryMappedOutcome() async throws {
        let recorder = PhotoBatchReplacementTestRecorder()
        let identifiers = try await PhotoLibraryAssetReplacement.commitAndRecordBatch([17, 4], commit: { items in
            recorder.submit(items)
            return ["created-17", "created-4"]
        }, record: { item, identifier in recorder.record(item, identifier) })
        XCTAssertEqual(identifiers, ["created-17", "created-4"])
        XCTAssertEqual(recorder.snapshot.commits, [[17, 4]])
        XCTAssertEqual(recorder.snapshot.records, [
            .init(item: 17, identifier: "created-17"), .init(item: 4, identifier: "created-4")
        ])
    }

    func testPhotoBatchCommitFailureRecordsNoUncommittedItems() async throws {
        let recorder = PhotoBatchReplacementTestRecorder()
        let started = expectation(description: "batch submitted once")
        let gate = PhotoBatchReplacementTestCommitGate()
        let task = Task {
            try await PhotoLibraryAssetReplacement.commitAndRecordBatch([17, 4], commit: { items in
                recorder.submit(items)
                return try await gate.wait { started.fulfill() }
            }, record: { item, identifier in recorder.record(item, identifier) })
        }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertTrue(recorder.snapshot.records.isEmpty)
        gate.finish(.failure(NSError(domain: "PhotoBatchReplacementTest", code: 1)))
        do { _ = try await task.value; XCTFail("A declined transaction must fail") }
        catch { XCTAssertEqual((error as NSError).domain, "PhotoBatchReplacementTest") }
        XCTAssertEqual(recorder.snapshot.commits, [[17, 4]])
        XCTAssertTrue(recorder.snapshot.records.isEmpty)
    }

    func testPhotoBatchCancellationBeforeSubmissionCallsNoBackendOrRecorder() async throws {
        let recorder = PhotoBatchReplacementTestRecorder()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhotoLibraryAssetReplacement.commitAndRecordBatch([17, 4], commit: { items in
                recorder.submit(items)
                return ["created-17", "created-4"]
            }, record: { item, identifier in recorder.record(item, identifier) })
        }
        do { _ = try await task.value; XCTFail("Cancellation must prevent submission") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(recorder.snapshot.commits.isEmpty)
        XCTAssertTrue(recorder.snapshot.records.isEmpty)
    }

    func testPhotoBatchCancellationDuringCommitStillRecordsTheWholeCommittedBatch() async throws {
        let recorder = PhotoBatchReplacementTestRecorder()
        let started = expectation(description: "batch is waiting for transaction completion")
        let gate = PhotoBatchReplacementTestCommitGate()
        let task = Task {
            try await PhotoLibraryAssetReplacement.commitAndRecordBatch([17, 4], commit: { items in
                recorder.submit(items)
                return try await gate.wait { started.fulfill() }
            }, record: { item, identifier in recorder.record(item, identifier) })
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        XCTAssertTrue(recorder.snapshot.records.isEmpty,
            "A pending transaction is not a committed result")
        gate.finish(.success(["created-17", "created-4"]))
        let identifiers = try await task.value
        XCTAssertEqual(identifiers, ["created-17", "created-4"])
        XCTAssertEqual(recorder.snapshot.commits, [[17, 4]])
        XCTAssertEqual(recorder.snapshot.records, [
            .init(item: 17, identifier: "created-17"), .init(item: 4, identifier: "created-4")
        ], "Cancellation after submission must not hide committed IDs or undo entries")
    }

    func testPhotoBatchEmptyInputSkipsSubmissionAndInvalidMappingRecordsNothing() async throws {
        let emptyRecorder = PhotoBatchReplacementTestRecorder()
        let empty = try await PhotoLibraryAssetReplacement.commitAndRecordBatch([Int](), commit: { items in
            emptyRecorder.submit(items)
            return [String]()
        }, record: { item, identifier in emptyRecorder.record(item, identifier) })
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(emptyRecorder.snapshot.commits.isEmpty)
        XCTAssertTrue(emptyRecorder.snapshot.records.isEmpty)
        let invalidRecorder = PhotoBatchReplacementTestRecorder()
        do {
            _ = try await PhotoLibraryAssetReplacement.commitAndRecordBatch([17, 4], commit: { items in
                invalidRecorder.submit(items)
                return ["created-17"]
            }, record: { item, identifier in invalidRecorder.record(item, identifier) })
            XCTFail("A transaction must return one outcome per item")
        } catch { XCTAssertTrue(error is PhotoLibraryAssetReplacement.ReplacementError) }
        XCTAssertEqual(invalidRecorder.snapshot.commits, [[17, 4]])
        XCTAssertTrue(invalidRecorder.snapshot.records.isEmpty)
    }

    func testPhotoBatchSupplementalOnlyMutationStillSubmitsOnce() async throws {
        let recorder = PhotoBatchReplacementTestRecorder()
        let identifiers = try await PhotoLibraryAssetReplacement.commitAndRecordBatch([Int](),
            commitWhenEmpty: true, commit: { items in
                recorder.submit(items)
                return [String]()
            }, record: { item, identifier in recorder.record(item, identifier) })
        XCTAssertTrue(identifiers.isEmpty)
        XCTAssertEqual(recorder.snapshot.commits, [[]],
            "A location-only batch can commit supplemental changes without any replacement placeholders")
        XCTAssertTrue(recorder.snapshot.records.isEmpty)
        let failedRecorder = PhotoBatchReplacementTestRecorder()
        do {
            _ = try await PhotoLibraryAssetReplacement.commitAndRecordBatch([Int](),
                commitWhenEmpty: true, commit: { items in
                    failedRecorder.submit(items)
                    throw NSError(domain: "PhotoBatchSupplementalTest", code: 1)
                }, record: { item, identifier in failedRecorder.record(item, identifier) })
            XCTFail("A failed supplemental mutation must fail the transaction")
        } catch { XCTAssertEqual((error as NSError).domain, "PhotoBatchSupplementalTest") }
        XCTAssertEqual(failedRecorder.snapshot.commits, [[]])
        XCTAssertTrue(failedRecorder.snapshot.records.isEmpty)
    }
}

extension MediaAuditRegressionTests {
    private func movWithOriginalXMP(in root: URL) throws -> (URL, CGImageMetadata) {
        let fixture = try ReviewSampleTestResources.videoURL()
        let source = root.appendingPathComponent("original-xmp.mov")
        try FileManager.default.copyItem(at: fixture, to: source)
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/shuttermap/audit/"
          xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
          xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
          exif:GPSLatitude="31,12N" exif:GPSLongitude="121,24E"
          xmpRights:WebStatement="https://example.invalid/original">
          <audit:Marker>keep original camera metadata</audit:Marker>
          <audit:Sequence><rdf:Seq><rdf:li>first</rdf:li><rdf:li>second</rdf:li></rdf:Seq></audit:Sequence>
          <audit:Details rdf:parseType="Resource"><audit:Device>Camera</audit:Device><audit:Note>kept</audit:Note></audit:Details>
          <dc:creator><rdf:Seq><rdf:li>Original XMP Author</rdf:li></rdf:Seq></dc:creator>
          <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">Original XMP Copyright</rdf:li></rdf:Alt></dc:rights>
          <Iptc4xmpCore:CreatorContactInfo><rdf:Description
            Iptc4xmpCore:CiEmailWork="original@example.invalid"
            Iptc4xmpCore:CiUrlWork="https://example.invalid/original"/></Iptc4xmpCore:CreatorContactInfo>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        try VideoXMPBox.install(packet, at: source)
        let readback = try XCTUnwrap(VideoXMPBox.read(at: source))
        return (source, try XCTUnwrap(CGImageMetadataCreateFromXMPData(readback as CFData)))
    }

    func testMOVMetadataWritesPreserveCustomXMPAndRespectDisabledFields() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, originalXMP) = try movWithOriginalXMP(in: root)
        let originalBytes = try Data(contentsOf: source)
        let baseline = try await downloadedVideoContent(source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        for enabled in [false, true] {
            let profile = MetadataProfile(author: "Updated MOV Author", email: "updated@example.invalid",
                website: "https://example.invalid/updated", copyrightOverride: "Updated MOV Copyright",
                isAuthorEnabled: enabled, isEmailEnabled: enabled, isWebsiteEnabled: enabled,
                isCopyrightEnabled: enabled, cameraTimeZoneIdentifier: "UTC",
                cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            let packet = try XCTUnwrap(VideoXMPBox.read(at: written), "MOV must retain its original XMP container")
            let actual = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
            for path in ["audit:Marker", "audit:Sequence", "audit:Details"] {
                let expectedTag = try XCTUnwrap(CGImageMetadataCopyTagWithPath(originalXMP, nil, path as CFString))
                let actualTag = try XCTUnwrap(CGImageMetadataCopyTagWithPath(actual, nil, path as CFString))
                XCTAssertEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: expectedTag),
                    PNGEmbeddedXMPPolicy.semanticSignature(of: actualTag), "Unrelated XMP must survive")
            }
            for (path, oldValue, newValue) in [
                ("dc:creator[0]", "Original XMP Author", profile.author),
                ("dc:rights[x-default]", "Original XMP Copyright", profile.copyrightOverride),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", "original@example.invalid", profile.email),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", "https://example.invalid/original", profile.website),
                ("xmpRights:WebStatement", "https://example.invalid/original", profile.website)
            ] {
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(actual, nil, path as CFString) as String?,
                    enabled ? newValue : oldValue, "\(path) must follow its write switch")
            }
            try await requireDownloadedVideoContent(written, matches: baseline)
        }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testMOVXMPInformationClearingPreservesUnselectedFieldsAndEncodedSamples() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, originalXMP) = try movWithOriginalXMP(in: root)
        let originalBytes = try Data(contentsOf: source)
        let baseline = try await downloadedVideoContent(source)
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let (output, summary) = try await PhotoMetadataService.shared.clearVideoInformation(
                sourceURL: source, scope: scope, outputDirectory: root)
            XCTAssertTrue(summary.hadLocation)
            XCTAssertTrue(summary.hadWrittenInformation)
            let packet = try XCTUnwrap(VideoXMPBox.read(at: output), "Custom XMP must remain after scoped clearing")
            let actual = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
            for path in ["audit:Marker", "audit:Sequence", "audit:Details"] {
                let before = try XCTUnwrap(CGImageMetadataCopyTagWithPath(originalXMP, nil, path as CFString))
                let after = try XCTUnwrap(CGImageMetadataCopyTagWithPath(actual, nil, path as CFString))
                XCTAssertEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: before),
                    PNGEmbeddedXMPPolicy.semanticSignature(of: after))
            }
            for path in ["exif:GPSLatitude", "exif:GPSLongitude"] {
                XCTAssertEqual(CGImageMetadataCopyTagWithPath(actual, nil, path as CFString) != nil,
                    !scope.removesLocation, "GPS must follow only the selected clear scope")
            }
            for path in ["dc:creator[0]", "dc:rights[x-default]",
                "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork",
                "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", "xmpRights:WebStatement"] {
                let expected = scope.removesWrittenInformation ? nil
                    : CGImageMetadataCopyStringValueWithPath(originalXMP, nil, path as CFString) as String?
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(actual, nil, path as CFString) as String?, expected)
            }
            try await requireDownloadedVideoContent(output, matches: baseline)
        }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testEXIFIndependentSubsecondsChooseTheNearestTrackPoint() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-03T12:00:00Z"))
        let before = LocationPoint(timestamp: base, latitude: 10, longitude: 20,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let after = LocationPoint(timestamp: base.addingTimeInterval(1), latitude: 30, longitude: 40,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 2)
        let cases: [(CFString, CFString, String, String?, Double)] = [
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, "2026:10:03 12:00:00", "900", 0.9),
            (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifSubsecTimeDigitized, "2026:10:03 12:00:00", "123456", 0.123456),
            (kCGImagePropertyTIFFDateTime, kCGImagePropertyExifSubsecTime, "2026:10:03 12:00:00", "09", 0.09),
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, "2026:10:03 12:00:00.750", "750", 0.75),
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, "2026:10:03 12:00:00", "900x", 0),
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, "2026:10:03 12:00:00", nil, 0)
        ]
        for (index, entry) in cases.enumerated() {
            let (dateKey, subsecondKey, dateText, subsecond, fraction) = entry
            let isTIFF = dateKey == kCGImagePropertyTIFFDateTime
            let type = isTIFF ? UTType.tiff : UTType.jpeg
            let source = root.appendingPathComponent("subsecond-\(index).\(type.preferredFilenameExtension!)")
            let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            var exif: [CFString: Any] = [kCGImagePropertyExifOffsetTimeOriginal: "+00:00",
                kCGImagePropertyExifOffsetTimeDigitized: "+00:00", kCGImagePropertyExifOffsetTime: "+00:00"]
            if !isTIFF { exif[dateKey] = dateText }
            if let subsecond { exif[subsecondKey] = subsecond }
            var properties: [CFString: Any] = [kCGImagePropertyExifDictionary: exif]
            if isTIFF { properties[kCGImagePropertyTIFFDictionary] = [dateKey: dateText] }
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let sourceImage = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            let readback = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(sourceImage, 0, nil) as? [CFString: Any])
            if let subsecond {
                XCTAssertEqual((readback[kCGImagePropertyExifDictionary] as? [CFString: Any])?[subsecondKey] as? String, subsecond)
            }
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [before, after],
                profile: profile, outputDirectory: root)
            let result = try XCTUnwrap(results.first)
            guard case .success(_, let point, let date, let difference, _, .photo) = result.outcome else {
                return XCTFail("Subsecond fixture failed: \(result.outcome)")
            }
            XCTAssertEqual(date.timeIntervalSince(base), fraction, accuracy: 0.000001, "\(subsecondKey)")
            XCTAssertEqual(point.timestamp, fraction > 0.5 ? after.timestamp : before.timestamp)
            XCTAssertEqual(difference, min(fraction, 1 - fraction), accuracy: 0.000001)
        }
    }
}

private actor MediaAuditConsumerGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        await withCheckedContinuation { waiter = $0 }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func release() { waiter?.resume(); waiter = nil }
}

@MainActor
final class MediaAuditRegressionTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-MediaAudit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func metadata(marker: String = "preserve-custom", secondItem: String = "second") throws -> CGImageMetadata {
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/shuttermap/audit/"
          xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <audit:Marker>\(marker)</audit:Marker><xmp:Rating>4</xmp:Rating>
          <audit:Details rdf:parseType="Resource"><audit:Device>Camera</audit:Device><audit:Note>kept</audit:Note></audit:Details>
          <audit:Sequence><rdf:Seq><rdf:li>first</rdf:li><rdf:li>\(secondItem)</rdf:li></rdf:Seq></audit:Sequence>
          <audit:Keywords><rdf:Bag><rdf:li>lake</rdf:li><rdf:li>mountain</rdf:li></rdf:Bag></audit:Keywords>
          <audit:Title><rdf:Alt><rdf:li xml:lang="x-default">Custom title</rdf:li></rdf:Alt></audit:Title>
          <dc:creator><rdf:Seq><rdf:li>Updated Author</rdf:li></rdf:Seq></dc:creator>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        return try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData))
    }

    private func syntheticJPEG(at url: URL, type: UTType = .jpeg,
                               includesAuthor: Bool = true, includesXMP: Bool = true,
                               userComment: String? = nil, transparent: Bool = false,
                               orientation: Int = 6) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 12,
            bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
        if transparent { context.clear(CGRect(x: 0, y: 0, width: 4, height: 12)) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.2,
                kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 121.4,
                kCGImagePropertyGPSLongitudeRef: "E"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifPixelXDimension: 8,
                kCGImagePropertyExifPixelYDimension: 12] as [CFString: Any]
        ]
        if let userComment {
            var exif = properties[kCGImagePropertyExifDictionary] as! [CFString: Any]
            exif[kCGImagePropertyExifUserComment] = userComment
            properties[kCGImagePropertyExifDictionary] = exif
        }
        let tags = try XCTUnwrap(CGImageMetadataCreateMutableCopy(try metadata()))
        if !includesAuthor {
            XCTAssertTrue(CGImageMetadataRemoveTagWithPath(tags, nil, "dc:creator" as CFString))
        }
        CGImageDestinationAddImageAndMetadata(destination, try XCTUnwrap(context.makeImage()),
                                             includesXMP ? tags : nil, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func preparedFileReplacement(
        in root: URL, capturesFingerprint: Bool = true
    ) async throws -> (source: URL, output: URL, fingerprint: PhotoSourceFingerprint?) {
        let source = root.appendingPathComponent("original.jpg")
        try syntheticJPEG(at: source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45, longitude: 126,
                                  altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
                                      cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0,
                                      maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(
            urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source],
            fileReplacementURLs: capturesFingerprint ? [source] : [],
            outputDirectory: root.appendingPathComponent("output", isDirectory: true)
        )
        let result = try XCTUnwrap(results.first)
        guard case .success(let output, _, _, _, true, .photo) = result.outcome else {
            XCTFail("Unexpected synthetic JPEG failure: \(result.outcome)")
            throw CocoaError(.fileReadCorruptFile)
        }
        return (source, try XCTUnwrap(output), result.sourceFingerprint)
    }

    private func expectReplacementError(
        _ expected: PhotoFileReplacementError, source: URL, output: URL,
        fingerprint: PhotoSourceFingerprint?, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await PhotoMetadataService.shared.replaceOriginalFile(
                at: source, with: output, expectedFingerprint: fingerprint
            )
            XCTFail("Unsafe replacement must be rejected", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PhotoFileReplacementError, expected, file: file, line: line)
        }
    }

    private func verifyChangedOriginalIsPreserved(restoresTimestamp: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await preparedFileReplacement(in: root)
        let expected = try XCTUnwrap(prepared.fingerprint)
        let original = try Data(contentsOf: prepared.source)
        let output = try Data(contentsOf: prepared.output)
        let modifiedDate = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: prepared.source.path
        )[.modificationDate] as? Date)
        var newer = original
        let marker = try XCTUnwrap(newer.range(of: Data("preserve-custom".utf8)))
        newer.replaceSubrange(marker, with: Data("modified-custom".utf8))
        XCTAssertEqual(newer.count, original.count)
        try newer.write(to: prepared.source, options: .atomic)
        if restoresTimestamp {
            try FileManager.default.setAttributes([.modificationDate: modifiedDate],
                                                  ofItemAtPath: prepared.source.path)
            let afterDate = try XCTUnwrap(FileManager.default.attributesOfItem(
                atPath: prepared.source.path
            )[.modificationDate] as? Date)
            XCTAssertEqual(afterDate.timeIntervalSince1970, modifiedDate.timeIntervalSince1970,
                           accuracy: 0.000001)
        }
        XCTAssertNotNil(CGImageSourceCreateWithURL(prepared.source as CFURL, nil))
        await expectReplacementError(.sourceChanged, source: prepared.source,
                                     output: prepared.output, fingerprint: expected)
        XCTAssertEqual(try Data(contentsOf: prepared.source), newer)
        XCTAssertEqual(try Data(contentsOf: prepared.output), output)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains(where: { $0.hasPrefix(".ShutterMap-") }), "Failed commit must remove staging only")
    }

    func testChangedOriginalRefusesReplacementAndPreservesBothFiles() async throws {
        try await verifyChangedOriginalIsPreserved(restoresTimestamp: false)
    }

    func testSameSizeEditWithRestoredTimestampStillRefusesReplacement() async throws {
        try await verifyChangedOriginalIsPreserved(restoresTimestamp: true)
    }

    func testMissingSourceFingerprintCannotAuthorizeFileReplacement() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await preparedFileReplacement(in: root, capturesFingerprint: false)
        XCTAssertNil(prepared.fingerprint)
        let original = try Data(contentsOf: prepared.source)
        let output = try Data(contentsOf: prepared.output)
        await expectReplacementError(.missingSourceFingerprint, source: prepared.source,
                                     output: prepared.output, fingerprint: nil)
        XCTAssertEqual(try Data(contentsOf: prepared.source), original)
        XCTAssertEqual(try Data(contentsOf: prepared.output), output)
    }

    func testReplacementDetectsChangedBytesBeyondTheFirstReadChunk() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("large-original.dat")
        let output = root.appendingPathComponent("large-output.dat")
        var bytes = Data(repeating: 0x31, count: 3 * 1_048_576 + 7)
        try bytes.write(to: source)
        let generated = Data("generated-output".utf8)
        try generated.write(to: output)
        let fingerprint = try PhotoSourceFingerprint.capture(at: source)
        bytes[bytes.count - 1] = 0x32
        try bytes.write(to: source)
        await expectReplacementError(.sourceChanged, source: source, output: output,
                                     fingerprint: fingerprint)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: output), generated)
    }

    func testSelfReplacementAndFileAliasesCannotDeleteOriginal() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: prepared.source)
        let alias = root.appendingPathComponent("parent-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let hardLink = root.appendingPathComponent("hard-link.jpg")
        try FileManager.default.linkItem(at: prepared.source, to: hardLink)
        for output in [prepared.source, alias.appendingPathComponent("original.jpg"), hardLink] {
            await expectReplacementError(.invalidFiles, source: prepared.source,
                                         output: output, fingerprint: prepared.fingerprint)
            XCTAssertEqual(try Data(contentsOf: prepared.source), original)
            XCTAssertEqual(try Data(contentsOf: output), original)
        }
        // A normal parent alias is also accepted for distinct files.
        let output = try Data(contentsOf: prepared.output)
        try await PhotoMetadataService.shared.replaceOriginalFile(
            at: alias.appendingPathComponent("original.jpg"), with: prepared.output,
            expectedFingerprint: prepared.fingerprint
        )
        XCTAssertEqual(try Data(contentsOf: prepared.source), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.output.path))
        XCTAssertEqual(try Data(contentsOf: hardLink), original)
    }

    func testReplacementRejectsSymlinksAndMissingOrNonregularOriginals() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: prepared.source)
        let output = try Data(contentsOf: prepared.output)
        let sourceLink = root.appendingPathComponent("source-link.jpg")
        let outputLink = root.appendingPathComponent("output-link.jpg")
        try FileManager.default.createSymbolicLink(at: sourceLink, withDestinationURL: prepared.source)
        try FileManager.default.createSymbolicLink(at: outputLink, withDestinationURL: prepared.output)
        await expectReplacementError(.invalidFiles, source: sourceLink,
                                     output: prepared.output, fingerprint: prepared.fingerprint)
        await expectReplacementError(.invalidFiles, source: prepared.source,
                                     output: outputLink, fingerprint: prepared.fingerprint)
        XCTAssertEqual(try Data(contentsOf: prepared.source), original)
        XCTAssertEqual(try Data(contentsOf: prepared.output), output)
        try FileManager.default.removeItem(at: prepared.source)
        await expectReplacementError(.invalidFiles, source: prepared.source,
                                     output: prepared.output, fingerprint: prepared.fingerprint)
        try FileManager.default.createDirectory(at: prepared.source, withIntermediateDirectories: false)
        await expectReplacementError(.invalidFiles, source: prepared.source,
                                     output: prepared.output, fingerprint: prepared.fingerprint)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: prepared.source.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: prepared.output), output)
    }

    func testRenderedJPEGKeepsCustomXMPStructuresArraysAndUpdatedFields() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("synthetic-source.jpg")
        let rendered = root.appendingPathComponent("rendered.jpg")
        try syntheticJPEG(at: original)
        let originalBytes = try Data(contentsOf: original)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(original as CFURL, nil))
        let sourceMetadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        XCTAssertTrue(PhotoLibraryRenderedPhotoWriter.preservesMetadata(try metadata(), in: sourceMetadata),
                      "The fixture itself must contain the custom structures, arrays, and qualifiers")
        try PhotoLibraryRenderedPhotoWriter.write(sourceURL: original, destinationURL: rendered, outputType: .jpeg)
        for url in [rendered, root.appendingPathComponent("rendered-again.jpg")] {
            if url != rendered {
                try PhotoLibraryRenderedPhotoWriter.write(sourceURL: rendered, destinationURL: url, outputType: .jpeg)
            }
            let output = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any])
            XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 1)
            XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 12)
            XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 8)
            let exif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
            XCTAssertEqual((exif[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue, 12)
            XCTAssertEqual((exif[kCGImagePropertyExifPixelYDimension] as? NSNumber)?.intValue, 8)
            let gps = try XCTUnwrap(properties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
            XCTAssertEqual(try XCTUnwrap((gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue), 31.2, accuracy: 0.000001)
            XCTAssertEqual(try XCTUnwrap((gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue), 121.4, accuracy: 0.000001)
            XCTAssertTrue(PhotoLibraryRenderedPhotoWriter.preservesMetadata(sourceMetadata,
                in: CGImageSourceCopyMetadataAtIndex(output, 0, nil)))
        }
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
    }

    func testRenderedMetadataValidationRejectsDroppedOrChangedSemanticValues() throws {
        let expected = try metadata()
        XCTAssertTrue(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: try metadata()))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: nil))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: try metadata(marker: "lost")))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: try metadata(secondItem: "first")))
        let changedStructure = try XCTUnwrap(CGImageMetadataCreateMutableCopy(expected))
        XCTAssertTrue(CGImageMetadataRemoveTagWithPath(changedStructure, nil, "audit:Details" as CFString))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: changedStructure))
    }

    func testFileOutputValidationRejectsMissingWrittenAndUnrelatedMetadata() throws {
        let expected = try metadata()
        XCTAssertTrue(PhotoMetadataOutputValidation.preservesRequestedMetadata(expected, in: expected))
        XCTAssertFalse(PhotoMetadataOutputValidation.preservesRequestedMetadata(expected, in: nil))
        for path in ["dc:creator", "xmp:Rating", "audit:Marker", "audit:Details", "audit:Sequence"] {
            let changed = try XCTUnwrap(CGImageMetadataCreateMutableCopy(expected))
            XCTAssertTrue(CGImageMetadataRemoveTagWithPath(changed, nil, path as CFString))
            XCTAssertFalse(PhotoMetadataOutputValidation.preservesRequestedMetadata(expected, in: changed), path)
        }
        XCTAssertFalse(PhotoMetadataOutputValidation.preservesRequestedMetadata(expected,
            in: try metadata(marker: "silently-changed")))
        let withoutAuthor = try XCTUnwrap(CGImageMetadataCreateMutableCopy(expected))
        XCTAssertTrue(CGImageMetadataRemoveTagWithPath(withoutAuthor, nil, "dc:creator" as CFString))
        XCTAssertFalse(PhotoMetadataOutputValidation.preservesRequestedMetadata(withoutAuthor, in: expected),
                       "A removed author must not silently reappear in output")
    }

    func testStillImageCommentsAndWrittenFieldsSurviveMatchClearRematchAcrossFormats() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            altitude: -5, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "摄影师 Café", email: "author+photo@example.invalid",
            website: "https://example.invalid/photos?a=1&b=2", copyrightOverride: "© 2026 摄影师 Café",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        func tags(_ url: URL) throws -> CGImageMetadata {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            return try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        }
        func comment(_ url: URL) throws -> String? {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] as? String
        }
        func assertInformation(_ url: URL, removed: Bool) throws {
            let metadata = try tags(url)
            for (path, value) in [
                ("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)
            ] {
                let actual = CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?
                if removed { XCTAssertTrue(actual == nil || actual == "", "\(url.lastPathComponent) \(path): \(String(describing: actual))") }
                else { XCTAssertEqual(actual, value, "\(url.lastPathComponent) \(path)") }
            }
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "audit:Marker" as CFString) as String?, "preserve-custom")
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString) as String?, "4")
        }
        func match(_ input: URL) async throws -> URL? {
            let result = await PhotoMetadataService.shared.process(urls: [input], points: [point], profile: profile,
                fallbackCaptureDates: [input: date], preferFallbackCaptureDates: [input], outputDirectory: root)
            guard case .success(let output?, _, _, _, true, _) = try XCTUnwrap(result.first).outcome else {
                XCTFail("Write failed for \(input.lastPathComponent): \(result)")
                return nil
            }
            try assertInformation(output, removed: false)
            return output
        }
        for type: UTType in [.jpeg, .heic, .png, .tiff] {
            // ImageIO itself cannot create valid non-ASCII EXIF UserComment fixtures
            // consistently. Exercise valid comments here; the written fields above
            // independently cover Chinese, accented text and escaped URL characters.
            for (index, text) in ["Screenshot", "Field notes\nsecond line", "Camera #1: + & < >"].enumerated() {
                let original = root.appendingPathComponent("\(type.preferredFilenameExtension!)-\(index).\(type.preferredFilenameExtension!)")
                try syntheticJPEG(at: original, type: type, userComment: text)
                XCTAssertEqual(try comment(original), text, "Fixture must preserve the comment")
                let bytes = try Data(contentsOf: original)
                guard let first = try await match(original) else { continue }
                XCTAssertEqual(try comment(first), text, original.lastPathComponent)
                for scope in PhotoMetadataClearScope.allCases {
                    let results = await PhotoMetadataService.shared.clearLocations(urls: [first], scope: scope, outputDirectory: root)
                    guard case .success(let clean, _) = try XCTUnwrap(results.first).outcome else {
                        XCTFail("Clear \(scope) failed for \(original.lastPathComponent): \(results)")
                        continue
                    }
                    XCTAssertEqual(try comment(clean), text, original.lastPathComponent)
                    try assertInformation(clean, removed: scope.removesWrittenInformation)
                    let state = try PhotoMetadataClearSummary.inspect(at: clean, scope: .all)
                    XCTAssertEqual(state.hadLocation, !scope.removesLocation)
                    XCTAssertEqual(state.hadWrittenInformation, !scope.removesWrittenInformation)
                    if let rematched = try await match(clean) {
                        XCTAssertEqual(try comment(rematched), text, original.lastPathComponent)
                    }
                }
                XCTAssertEqual(try Data(contentsOf: original), bytes)
            }
        }
    }

    func testEnabledEmptyFieldsDoNotRetainEarlierWrittenValuesAcrossFormats() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
        let profiles = [
            MetadataProfile(author: "Previous Author", email: "previous@example.invalid",
                website: "https://example.invalid", copyrightOverride: "Previous Copyright",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1),
            MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
                isAuthorEnabled: true, isEmailEnabled: true, isWebsiteEnabled: true, isCopyrightEnabled: true,
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        ]
        for type: UTType in [.jpeg, .heic, .png, .tiff] {
            let original = root.appendingPathComponent("source.\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: original, type: type)
            let bytes = try Data(contentsOf: original)
            var input = original
            for profile in profiles {
                let results = await PhotoMetadataService.shared.process(urls: [input], points: [point], profile: profile,
                    fallbackCaptureDates: [input: date], preferFallbackCaptureDates: [input], outputDirectory: root)
                guard case .success(let output?, _, _, _, true, _) = try XCTUnwrap(results.first).outcome else {
                    XCTFail("Write failed: \(results)"); break
                }
                input = output
            }
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(input as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            for path in ["dc:creator[0]", "tiff:Artist", "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork",
                         "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", "xmpRights:WebStatement"] {
                let value = CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?
                XCTAssertTrue(value == nil || value == "", "\(type) \(path): \(String(describing: value))")
            }
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "dc:rights[x-default]" as CFString) as String?,
                           profiles[1].copyrightNotice(for: date))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "audit:Marker" as CFString) as String?, "preserve-custom")
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
    }

    func testOriginalPNGMetadataCanRenderAsHEICForPhotosUpdate() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.png")
        if let path = ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: source)
        } else {
            try syntheticJPEG(at: source, type: .png, userComment: "Screenshot")
        }
        let originalBytes = try Data(contentsOf: source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45, longitude: 126,
            altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "测试作者", email: "photo@example.invalid",
            website: "https://example.invalid/photos", copyrightOverride: "© 2026 测试作者",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source], outputDirectory: root)
        guard case .success(let tagged?, _, _, _, true, _) = try XCTUnwrap(results.first).outcome else {
            return XCTFail("PNG metadata staging failed: \(results)")
        }
        let output = root.appendingPathComponent("current.heic")
        try PhotoLibraryRenderedPhotoWriter.write(sourceURL: tagged, destinationURL: output, outputType: .heic)
        let taggedImage = try XCTUnwrap(CGImageSourceCreateWithURL(tagged as CFURL, nil))
        let expected = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(taggedImage, 0, nil))
        let rendered = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertTrue(PhotoMetadataOutputValidation.preservesRequestedMetadata(expected,
            in: CGImageSourceCopyMetadataAtIndex(rendered, 0, nil)))
        var wrongProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(taggedImage, 0, nil)
            as? [CFString: Any])
        var wrongGPS = try XCTUnwrap(wrongProperties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
        wrongGPS[kCGImagePropertyGPSLatitude] = 46.0
        wrongProperties[kCGImagePropertyGPSDictionary] = wrongGPS
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesRenderedMetadata(expected,
            sourceProperties: wrongProperties, in: rendered), "A shifted GPS coordinate must be rejected")
        let wrongAuthor = try XCTUnwrap(CGImageMetadataCreateMutableCopy(expected))
        XCTAssertTrue(CGImageMetadataSetValueWithPath(wrongAuthor, nil, "dc:creator[0]" as CFString,
            "Another author" as CFString))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesRenderedMetadata(wrongAuthor,
            sourceProperties: try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(taggedImage, 0, nil)
                as? [CFString: Any]), in: rendered), "Missing requested author must be rejected")
        let cleared = await PhotoMetadataService.shared.clearLocations(urls: [output], scope: .all,
            outputDirectory: root.appendingPathComponent("cleared"))
        guard case .success(let clearedURL, _) = try XCTUnwrap(cleared.first).outcome else {
            return XCTFail("Converted PNG must allow clearing: \(cleared)")
        }
        let libraryOutput = root.appendingPathComponent("cleared-edit.heic")
        try PhotoLibraryRenderedPhotoWriter.write(sourceURL: clearedURL, destinationURL: libraryOutput,
            outputType: .heic, preserveUprightEncoding: true)
        XCTAssertEqual(try Data(contentsOf: libraryOutput), try Data(contentsOf: clearedURL),
            "An upright current version should not be encoded again")
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testPNGAndTIFFRenderAsPhotosEditsPreservingMetadataAndTransparency() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.png, .tiff] {
            for transparent in [false, true] {
                let source = root.appendingPathComponent("source-\(transparent).\(type.preferredFilenameExtension!)")
                try syntheticJPEG(at: source, type: type, userComment: "Screenshot", transparent: transparent)
                let baseline = try Data(contentsOf: source)
                let input = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
                let expected = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(input, 0, nil))
                let output = root.appendingPathComponent("rendered.heic")
                do {
                    try PhotoLibraryRenderedPhotoWriter.write(sourceURL: source, destinationURL: output, outputType: .heic)
                } catch {
                    XCTFail("\(type) transparent=\(transparent): \(error)")
                    continue
                }
                let result = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                XCTAssertEqual(CGImageSourceGetType(result) as String?, UTType.heic.identifier)
                let information = try XCTUnwrap(CGImageMetadataCreateMutableCopy(expected))
                // A converted TIFF no longer uses the TIFF compression/layout.
                // All content metadata still has to survive the edit.
                for name in ["Compression", "BitsPerSample", "PhotometricInterpretation",
                             "SamplesPerPixel", "PlanarConfiguration"] {
                    CGImageMetadataRemoveTagWithPath(information, nil, "tiff:\(name)" as CFString)
                }
                XCTAssertTrue(PhotoMetadataOutputValidation.preservesRequestedMetadata(information,
                    in: CGImageSourceCopyMetadataAtIndex(result, 0, nil)))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(result, 0, nil))
                XCTAssertEqual(image.width, 12); XCTAssertEqual(image.height, 8)
                if transparent {
                    let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                        bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                    let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                    let alpha = (0..<(image.width * image.height)).map { pixels[$0 * 4 + 3] }
                    XCTAssertLessThan(try XCTUnwrap(alpha.min()), 16)
                    XCTAssertGreaterThan(try XCTUnwrap(alpha.max()), 239)
                    let jpeg = root.appendingPathComponent("existing.jpg")
                    let sentinel = Data("Existing destination".utf8)
                    try sentinel.write(to: jpeg)
                    XCTAssertThrowsError(try PhotoLibraryRenderedPhotoWriter.write(
                        sourceURL: source, destinationURL: jpeg, outputType: .jpeg))
                    XCTAssertEqual(try Data(contentsOf: jpeg), sentinel)
                }
                XCTAssertEqual(try Data(contentsOf: source), baseline)
            }
        }
    }

    func testRenderedMetadataFailureLeavesExistingDestinationUntouched() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("synthetic-source.jpg")
        let output = root.appendingPathComponent("existing-output.bmp")
        try syntheticJPEG(at: source)
        let sentinel = Data("existing-output-must-survive".utf8)
        try sentinel.write(to: output)
        // BMP supports rendered pixels but cannot carry the complete custom
        // XMP tree. The production strategy never selects it for Photos.
        do {
            try PhotoLibraryRenderedPhotoWriter.write(sourceURL: source, destinationURL: output, outputType: .bmp)
            XCTFail("A format that drops the required semantic tree must not be installed")
        } catch {
            XCTAssertTrue(PhotoLibraryRenderedPhotoWriter.requiresLocationOnlyFallback(after: error))
        }
        XCTAssertEqual(try Data(contentsOf: output), sentinel)
    }

    func testResultFileExportCreatesAndReplacesCompleteCopiesWithoutChangingSource() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("export.mov")
        let bytes = Data(repeating: 0xA5, count: 1_048_577)
        try bytes.write(to: source)

        try await PhotoTaggerResultFileExporter.export(sourceURL: source, destinationURL: destination)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        try Data("previous-destination".utf8).write(to: destination)
        try await PhotoTaggerResultFileExporter.export(sourceURL: source, destinationURL: destination)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["source.mov", "export.mov"])
    }

    func testResultFileExportFailurePreservesDestinationAndCleansPartialStagingFile() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("export.mov")
        let sourceBytes = Data("complete-source".utf8)
        let previousBytes = Data("existing-destination-must-survive".utf8)
        try sourceBytes.write(to: source)
        try previousBytes.write(to: destination)

        do {
            try await PhotoTaggerResultFileExporter.export(
                sourceURL: source, destinationURL: destination,
                copy: { _, staging in
                    try Data("incomplete-copy".utf8).write(to: staging)
                    throw NSError(domain: "ResultFileExportTest", code: 1)
                }
            )
            XCTFail("A failed copy must not replace the chosen destination")
        } catch {
            XCTAssertEqual((error as NSError).domain, "ResultFileExportTest")
        }
        XCTAssertEqual(try Data(contentsOf: destination), previousBytes)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["source.mov", "export.mov"])
    }

    func testResultFileExportStaysOffMainThreadAndFinishesWithLeaseAfterCallerCancellation() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoTaggerOutputSessionStore.sessionDirectory(
            temporaryDirectory: root, sessionID: UUID()
        )
        var owner = PhotoTaggerOutputSessionStore.retainSession(
            session, temporaryDirectory: root, createIfNeeded: true
        )
        XCTAssertNotNil(owner)
        let source = session.appendingPathComponent("result.mov")
        let destination = root.appendingPathComponent("export.mov")
        let bytes = Data("complete-export-from-retained-session".utf8)
        try bytes.write(to: source)
        let started = expectation(description: "background file copy started")
        let finishCopy = DispatchSemaphore(value: 0)
        defer { finishCopy.signal() }
        let task = Task { [lease = owner] in
            try await PhotoTaggerResultFileExporter.export(
                sourceURL: source, destinationURL: destination, retaining: lease,
                copy: { input, staging in
                    XCTAssertFalse(Thread.isMainThread, "The synchronous copy must not occupy the UI thread")
                    started.fulfill()
                    guard finishCopy.wait(timeout: .now() + 5) == .success else {
                        throw NSError(domain: "ResultFileExportTest", code: 2)
                    }
                    try FileManager.default.copyItem(at: input, to: staging)
                }
            )
        }
        await fulfillment(of: [started], timeout: 2)
        // Reaching these assertions on MainActor while copying is held proves
        // the file operation left the UI executor available.
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        PhotoTaggerOutputSessionStore.removeSession(session, temporaryDirectory: root)
        withExtendedLifetime(owner) {}
        owner = nil
        task.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        finishCopy.signal()
        try await task.value
        XCTAssertEqual(try Data(contentsOf: destination), bytes,
                       "An in-flight export must report its completed file instead of a false cancellation")
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    func testStaleOutputCleanupProtectsEveryActiveWindowAndCleansAfterRelease() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        let b = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        var ownerA = PhotoTaggerOutputSessionStore.retainSession(a, temporaryDirectory: root, createIfNeeded: true)
        var ownerB = PhotoTaggerOutputSessionStore.retainSession(b, temporaryDirectory: root, createIfNeeded: true)
        XCTAssertNotNil(ownerA); XCTAssertNotNil(ownerB)
        for session in [a, b] {
            try Data("synthetic-output".utf8).write(to: session.appendingPathComponent("result.jpg"))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: session.path)
        }
        PhotoTaggerOutputSessionStore.removeStaleSessions(olderThan: Date(), excluding: b, temporaryDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
        withExtendedLifetime(ownerA) {}; ownerA = nil
        PhotoTaggerOutputSessionStore.removeStaleSessions(olderThan: Date(), excluding: b, temporaryDirectory: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
        withExtendedLifetime(ownerB) {}; ownerB = nil
        PhotoTaggerOutputSessionStore.removeStaleSessions(olderThan: Date(), excluding: nil, temporaryDirectory: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
    }

    func testRequestedOutputDeletionWaitsForLastIndependentConsumerLease() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        var owner = PhotoTaggerOutputSessionStore.retainSession(session, temporaryDirectory: root, createIfNeeded: true)
        var consumer = PhotoTaggerOutputSessionStore.retainSession(session, temporaryDirectory: root)
        XCTAssertNotNil(owner); XCTAssertNotNil(consumer)
        PhotoTaggerOutputSessionStore.removeSession(session, temporaryDirectory: root)
        withExtendedLifetime(owner) {}; owner = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path))
        withExtendedLifetime(consumer) {}; consumer = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    func testStaleCleanupCannotRaceCancelledConsumerAwaitingCompletion() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: session.path)
        let gate = MediaAuditConsumerGate()
        let task = Task {
            let lease = PhotoTaggerOutputSessionStore.retainSession(session, temporaryDirectory: root)
            await gate.hold()
            withExtendedLifetime(lease) {}
        }
        await gate.waitUntilStarted()
        let cleanup = Task {
            await PhotoTaggerOutputSessionStore.cancelTasksAndRemoveSession(session, waitingFor: [task], temporaryDirectory: root)
        }
        await Task.yield()
        PhotoTaggerOutputSessionStore.removeStaleSessions(olderThan: Date(), excluding: nil, temporaryDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.path))
        await gate.release()
        await cleanup.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.path))
    }

    func testOutputOwnershipRejectsOutsideAndSymlinkDirectories() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("user-folder")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        XCTAssertNil(PhotoTaggerOutputSessionStore.retainSession(outside, temporaryDirectory: root, createIfNeeded: true))
        let link = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertNil(PhotoTaggerOutputSessionStore.retainSession(link, temporaryDirectory: root))
        PhotoTaggerOutputSessionStore.removeSession(link, temporaryDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testRetryOutputCleanupReleasesSupersededFailedPhotoDeliveryCopies() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("selected.jpg")
        try syntheticJPEG(at: source, includesAuthor: false, includesXMP: false)
        let original = try Data(contentsOf: source)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let undo = PhotoEditUndoBatch()
        var current: (URL, PhotoTaggerOutputSessionStore.Lease)?
        var retained: [(URL, PhotoTaggerOutputSessionStore.Lease)] = []
        var sessions: [URL] = []
        var results: [TaggedPhotoResult] = []
        var deliveries: [UUID: PhotoCopyDeliveryOutcome] = [:]
        for _ in 0..<4 {
            if let current { retained.append(current) }
            current = nil
            let session = PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
            current = (session, try XCTUnwrap(PhotoTaggerOutputSessionStore.retainSession(
                session, temporaryDirectory: root, createIfNeeded: true)))
            sessions.append(session)
            let output = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                profile: profile, fallbackCaptureDates: [source: date], knownMediaKinds: [source: .photo],
                preferFallbackCaptureDates: [source], outputDirectory: session,
                exportedCopySourceURLs: [], undoBatch: undo)
            let row = try XCTUnwrap(output.first)
            guard case .success(let copy?, _, _, _, true, .photo) = row.outcome else {
                return XCTFail("The retry must generate a real tagged media copy: \(row)")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
            results = PhotoTaggerRetryPolicy.merging(previous: results, output: output)
            deliveries[row.id] = .failure("Synthetic Photos permission denied")
            XCTAssertEqual(PhotoTaggerRetryPolicy.retryableURLs(results: results, availableURLs: [source],
                mode: .copy, modeByURL: [:], replacementOutcomes: [:],
                copyDeliveryOutcomes: deliveries, savedResultIDs: []), [source])
            retained = PhotoTaggerOutputSessionStore.retainingReferencedSessions(retained,
                referencedBy: [source, copy] + undo.retainedFileURLs, temporaryDirectory: root)
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(undo.changeCount, 0, "Failed Photos delivery must not invent an undo reference")
        XCTAssertTrue(retained.isEmpty)
        XCTAssertTrue(sessions.dropLast().allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
                      "Every superseded failed delivery must release its full media copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(sessions.last).path))
        XCTAssertEqual(try Data(contentsOf: source), original)
        PhotoTaggerOutputSessionStore.removeSession(current?.0, temporaryDirectory: root)
        withExtendedLifetime(current) {}; current = nil
    }

    func testRetryOutputCleanupPreservesResultsSelectedSourcesAndRealUndoFiles() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = (0..<4).map { _ in
            PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        }
        var retained = try sessions.map { session in
            (session, try XCTUnwrap(PhotoTaggerOutputSessionStore.retainSession(
                session, temporaryDirectory: root, createIfNeeded: true)))
        }
        let visibleResult = sessions[0].appendingPathComponent("earlier-success.jpg")
        let nested = sessions[1].appendingPathComponent("paired", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let exported = nested.appendingPathComponent("undo-export.mov")
        let selected = sessions[2].appendingPathComponent("selected.jpg")
        let orphan = sessions[3].appendingPathComponent("failed-old.mov")
        for url in [visibleResult, exported, selected, orphan] { try Data("original".utf8).write(to: url) }
        let undo = PhotoEditUndoBatch()
        undo.recordExportedFile(at: exported)
        let snapshot = try undo.prepareFile(at: selected, reading: selected,
            expectedFingerprint: PhotoSourceFingerprint.capture(at: selected))
        try Data("edited".utf8).write(to: selected)
        undo.recordFile(snapshot, writtenFingerprint: try PhotoSourceFingerprint.capture(at: selected))
        retained = PhotoTaggerOutputSessionStore.retainingReferencedSessions(retained,
            referencedBy: [visibleResult] + undo.retainedFileURLs, temporaryDirectory: root)
        XCTAssertEqual(retained.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: visibleResult), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: exported), Data("original".utf8))
        let report = await undo.undo()
        XCTAssertEqual(report.restoredCount, 2)
        XCTAssertEqual(report.remainingCount, 0)
        XCTAssertTrue(undo.retainedFileURLs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: selected), Data("original".utf8))
        retained = PhotoTaggerOutputSessionStore.retainingReferencedSessions(retained,
            referencedBy: [visibleResult, selected], temporaryDirectory: root)
        XCTAssertEqual(retained.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions[1].path),
                       "A consumed undo must stop retaining its old export session")
        XCTAssertTrue(FileManager.default.fileExists(atPath: selected.path))
        retained = PhotoTaggerOutputSessionStore.retainingReferencedSessions(retained,
            referencedBy: [], temporaryDirectory: root)
        XCTAssertTrue(retained.isEmpty)
        XCTAssertTrue(sessions.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSharedRetryOutputsKeepActualSessionsUntilLateConsumerCompletes() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = (0..<2).map { _ in
            PhotoTaggerOutputSessionStore.sessionDirectory(temporaryDirectory: root, sessionID: UUID())
        }
        var owners = try sessions.map { session in
            try XCTUnwrap(PhotoTaggerOutputSessionStore.retainSession(
                session, temporaryDirectory: root, createIfNeeded: true))
        }
        let nested = sessions[0].appendingPathComponent("live-photo/resources", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let image = nested.appendingPathComponent("earlier-success.heic")
        let video = nested.appendingPathComponent("earlier-success.mov")
        let current = sessions[1].appendingPathComponent("current.jpg")
        let outside = root.appendingPathComponent("user-file.jpg")
        for url in [image, video, current, outside] { try Data("complete-output".utf8).write(to: url) }
        var consumers = PhotoTaggerOutputSessionStore.retainSessions(
            containing: [image, video, image, outside], fallbackSession: sessions[1], temporaryDirectory: root)
        XCTAssertEqual(consumers.count, 2, "Sharing an earlier success must retain its actual session and deduplicate pairs")
        for session in sessions { PhotoTaggerOutputSessionStore.removeSession(session, temporaryDirectory: root) }
        withExtendedLifetime(owners) {}; owners = []
        for url in [image, video, current] {
            XCTAssertEqual(try Data(contentsOf: url), Data("complete-output".utf8),
                           "Clearing the batch must not remove media still being read by a share/save consumer")
        }
        withExtendedLifetime(consumers) {}; consumers = []
        XCTAssertTrue(sessions.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try Data(contentsOf: outside), Data("complete-output".utf8))
    }

    func testSystemSharingRetainsOutputThroughActivityCompletionAndAnchorsOnIPad() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/PhotoTaggerView.swift"
        ), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private final class PhotoTaggerActivityViewController:"))
        let end = try XCTUnwrap(source.range(of: "struct PhotoTaggerView: View {"))
        let sharing = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(sharing.contains("private var outputSessionLeases: [PhotoTaggerOutputSessionStore.Lease]"))
        XCTAssertTrue(sharing.contains("PhotoTaggerOutputSessionStore.retainSessions("))
        XCTAssertTrue(sharing.contains("containing: urls, fallbackSession: sessionURL"))
        XCTAssertTrue(sharing.contains("completionWithItemsHandler = { [weak self]"))
        XCTAssertTrue(sharing.contains("func presentationControllerDidDismiss("))
        XCTAssertTrue(sharing.contains("activity.presentationController?.delegate = activity"))
        XCTAssertTrue(sharing.contains("popover.sourceView = anchor.view"))
        XCTAssertTrue(sharing.contains("popover.sourceRect = anchor.view.bounds"))
        XCTAssertFalse(sharing.contains("dismantleUIViewController"),
                       "Removing the SwiftUI button must not release the system activity's consumer lease")
        XCTAssertFalse(source.contains("ShareLink("),
                       "Raw URL ShareLink offers no completion callback to protect generated temporary files")
        let calls = source.components(separatedBy: "PhotoTaggerShareButton(urls:").dropFirst()
        XCTAssertFalse(calls.isEmpty, "The app must retain its system sharing entry points")
        for call in calls {
            // Labels may contain nested expressions; inspect only the call's
            // arguments before the trailing view-builder closure.
            let arguments = try XCTUnwrap(call.components(separatedBy: ") {").first)
            XCTAssertTrue(arguments.contains("sessionURL: appOwnedOutputSessionURL"),
                          "Every export must retain its own output session")
            XCTAssertTrue(arguments.contains("directoryURL: exportDirectoryURL"),
                          "Every export must retain access to its selected directory")
        }
    }
}

extension MediaAuditRegressionTests {
    func testFileUpdateClearAndUndoKeepExactOriginalFilename() async throws {
        for name in ["B0000309.JPG", "旅拍 01.JPEG", "Photo.MixedCase.jpg"] {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let prepared = try await preparedFileReplacement(in: root)
            let source = root.appendingPathComponent(name)
            try FileManager.default.moveItem(at: prepared.source, to: source)
            let original = try Data(contentsOf: source)
            let matched = try Data(contentsOf: prepared.output)
            let matchUndo = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: prepared.output,
                expectedFingerprint: prepared.fingerprint, undoBatch: matchUndo)
            XCTAssertEqual(try Data(contentsOf: source), matched)

            let clearUndo = PhotoEditUndoBatch()
            let clear = await PhotoMetadataService.shared.clearLocations(urls: [source],
                fileReplacementURLs: [source], outputDirectory: root.appendingPathComponent("clear"))
            let result = try XCTUnwrap(clear.first)
            guard case .success(let cleared, _) = result.outcome else { return XCTFail("Clear failed") }
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: cleared,
                expectedFingerprint: result.sourceFingerprint, undoBatch: clearUndo)
            XCTAssertNotEqual(try Data(contentsOf: source), matched)
            let clearedReport = await clearUndo.undo()
            XCTAssertEqual(clearedReport.restoredCount, 1)
            XCTAssertEqual(try Data(contentsOf: source), matched)
            let matchedReport = await matchUndo.undo()
            XCTAssertEqual(matchedReport.restoredCount, 1)
            XCTAssertEqual(try Data(contentsOf: source), original)
            let files = try FileManager.default.contentsOfDirectory(at: root,
                includingPropertiesForKeys: [.isRegularFileKey]).filter {
                    try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                }
            XCTAssertEqual(files.map(\.lastPathComponent), [name],
                "Update, clear and undo must preserve spelling, case and extension without extra copies")
        }
    }

    func testUndoFileMatchAndClearRestoreExactPreviousBytes() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, output, fingerprint) = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: source)
        let matched = try Data(contentsOf: output)
        let matchUndo = PhotoEditUndoBatch()
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
            expectedFingerprint: fingerprint, undoBatch: matchUndo)
        XCTAssertEqual(try Data(contentsOf: source), matched)
        XCTAssertEqual(matchUndo.changeCount, 1)

        let clearUndo = PhotoEditUndoBatch()
        let clear = await PhotoMetadataService.shared.clearLocations(urls: [source],
            fileReplacementURLs: [source], outputDirectory: root.appendingPathComponent("clear"))
        let result = try XCTUnwrap(clear.first)
        guard case .success(let cleared, _) = result.outcome else { return XCTFail("Clear failed") }
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: cleared,
            expectedFingerprint: result.sourceFingerprint, undoBatch: clearUndo)
        XCTAssertNotEqual(try Data(contentsOf: source), matched)
        let clearReport = await clearUndo.undo()
        XCTAssertEqual(clearReport.restoredCount, 1)
        XCTAssertEqual(clearReport.remainingCount, 0)
        XCTAssertEqual(try Data(contentsOf: source), matched, "Restore the matched version, not the camera original")
        let matchReport = await matchUndo.undo()
        XCTAssertEqual(matchReport.restoredCount, 1)
        XCTAssertEqual(try Data(contentsOf: source), original, "All original metadata and image bytes must return")
        let again = await matchUndo.undo()
        XCTAssertEqual(again.restoredCount, 0)
        XCTAssertEqual(again.remainingCount, 0)
    }

    func testUndoRejectsCorruptedBackupWithoutOverwritingCurrentFileAndCanRetry() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.JPG")
        let original = Data("original image bytes".utf8)
        let edited = Data("edited image bytes!!".utf8)
        try original.write(to: source)
        let batch = PhotoEditUndoBatch()
        let snapshot = try batch.prepareFile(at: source, reading: source,
            expectedFingerprint: PhotoSourceFingerprint.capture(at: source))
        try edited.write(to: source)
        batch.recordFile(snapshot, writtenFingerprint: try PhotoSourceFingerprint.capture(at: source))
        var damaged = original
        damaged[damaged.startIndex] ^= 0xff
        try damaged.write(to: snapshot.backupURL)

        let rejected = await batch.undo()
        XCTAssertEqual(rejected.restoredCount, 0)
        XCTAssertEqual(rejected.remainingCount, 1)
        XCTAssertFalse(rejected.errors.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), edited)
        XCTAssertEqual(source.lastPathComponent, "original.JPG")

        // A repaired backup can be retried; a failed undo must retain its entry.
        try original.write(to: snapshot.backupURL)
        let retry = await batch.undo()
        XCTAssertEqual(retry.restoredCount, 1)
        XCTAssertEqual(retry.remainingCount, 0)
        XCTAssertTrue(retry.errors.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testUndoFileBatchPreservesConflictingChangesAndRetriesOnlyFailures() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = PhotoEditUndoBatch()
        var originals: [URL: Data] = [:]
        var written: [URL: Data] = [:]
        for name in ["one", "two"] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let (source, output, fingerprint) = try await preparedFileReplacement(in: folder)
            originals[source] = try Data(contentsOf: source)
            written[source] = try Data(contentsOf: output)
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                expectedFingerprint: fingerprint, undoBatch: batch)
        }
        let conflicted = try XCTUnwrap(originals.keys.first)
        let externalEdit = Data("new user edit must survive".utf8)
        try externalEdit.write(to: conflicted)
        let first = await batch.undo()
        XCTAssertEqual(first.restoredCount, 1)
        XCTAssertEqual(first.remainingCount, 1)
        XCTAssertEqual(first.errors.count, 1)
        XCTAssertEqual(try Data(contentsOf: conflicted), externalEdit)
        for (url, bytes) in originals where url != conflicted { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        // Resolve the conflict explicitly; only the failed entry is retried.
        try XCTUnwrap(written[conflicted]).write(to: conflicted)
        let retry = await batch.undo()
        XCTAssertEqual(retry.restoredCount, 1)
        XCTAssertEqual(retry.remainingCount, 0)
        XCTAssertEqual(try Data(contentsOf: conflicted), originals[conflicted])
    }

    func testUndoFileRejectsUncommittedAndCoalescesSameTargetWithinBatch() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, output, fingerprint) = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: source)
        let batch = PhotoEditUndoBatch()
        let modified = Data("concurrent change".utf8)
        try modified.write(to: source)
        do {
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                expectedFingerprint: fingerprint, undoBatch: batch)
            XCTFail("Stale edit must fail")
        } catch { XCTAssertFalse(batch.hasChanges) }
        try original.write(to: source)
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
            expectedFingerprint: fingerprint, undoBatch: batch)
        let repeated = root.appendingPathComponent("repeated.jpg")
        try Data("second committed version".utf8).write(to: repeated)
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: repeated,
            expectedFingerprint: PhotoSourceFingerprint.capture(at: source), undoBatch: batch)
        XCTAssertEqual(batch.changeCount, 1)
        let report = await batch.undo()
        XCTAssertEqual(report.restoredCount, 1)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}

#if os(iOS)
private final class UndoTestAssetIdentifier: @unchecked Sendable { var value: String? }
private final class ReplacementTestAssets: @unchecked Sendable {
    var identifiers: [String] = []
    var albumIdentifiers: [String] = []
    var neighborIdentifiers: [String] = []
}
extension MediaAuditRegressionTests {
    func testUndoPhotoLibraryClearAndRenderedEditsPreservePreviousVersion() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Simulator Photos authorization: \(status.rawValue)") }
        let root = try temporaryRoot()
        let source = root.appendingPathComponent("undo-synthetic.jpg")
        try syntheticJPEG(at: source)
        let identifier = UndoTestAssetIdentifier()
        try await PHPhotoLibrary.shared().performChanges {
            identifier.value = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)?
                .placeholderForCreatedAsset?.localIdentifier
        }
        var id = try XCTUnwrap(identifier.value)
        let owned = ReplacementTestAssets()
        owned.identifiers.append(id)
        addTeardownBlock {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            try? FileManager.default.removeItem(at: root)
        }
        // Follow recreated JPEG identifiers on update and undo, as the app does.
        func asset() throws -> PHAsset {
            try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        }
        let baselineLocation = try XCTUnwrap(asset().location)
        let clearUndo = PhotoEditUndoBatch()
        let cleared = await PhotoLibrarySaver.clearLocations(assetIdentifiers: [id], undoBatch: clearUndo)
        guard case .success = cleared[id] else { return XCTFail("Clear failed: \(cleared)") }
        XCTAssertNil(try asset().location)
        let clearReport = await clearUndo.undo()
        if let restoredID = clearReport.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(clearReport.restoredCount, 1, "\(clearReport.errors)")
        XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, baselineLocation))

        func update(latitude: Double, journal: PhotoEditUndoBatch) async throws {
            let current = try asset()
            let input = try await PhotoLibrarySaver.contentEditingInput(for: current)
            let url = try XCTUnwrap(input.fullSizeImageURL)
            let date = current.creationDate ?? Date()
            let point = LocationPoint(timestamp: date, latitude: latitude, longitude: 120,
                altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
            let profile = MetadataProfile(author: "Undo Test \(latitude)", email: "", website: "",
                copyrightOverride: "", cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0,
                maxMatchInterval: 1)
            let output = await PhotoMetadataService.shared.process(urls: [url], points: [point], profile: profile,
                fallbackCaptureDates: [url: date], preferFallbackCaptureDates: [url],
                outputDirectory: root.appendingPathComponent(UUID().uuidString))
            let result = try XCTUnwrap(output.first)
            guard case .success(let tagged?, _, _, _, true, _) = result.outcome else {
                return XCTFail("Match failed: \(result.outcome)")
            }
            let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([
                PhotoLibraryReplacement(resultID: result.id, assetIdentifier: id, taggedURL: tagged,
                    point: point, mediaKind: .photo, expectedModificationDate: current.modificationDate)
            ], undoBatch: journal)
            if let replacementID = journal.replacementIdentifiers[id] {
                id = replacementID
                owned.identifiers.append(id)
            }
            guard case .success = outcomes[result.id] else {
                return XCTFail("Rendered update failed: \(outcomes)")
            }
        }
        let originalInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
        let originalBytes = try Data(contentsOf: XCTUnwrap(originalInput.fullSizeImageURL))
        let firstUndo = PhotoEditUndoBatch()
        try await update(latitude: 40, journal: firstUndo)
        let originalReport = await firstUndo.undo()
        if let restoredID = originalReport.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(originalReport.restoredCount, 1, "\(originalReport.errors)")
        let originalRestored = try await PhotoLibrarySaver.contentEditingInput(for: asset())
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(originalRestored.fullSizeImageURL)), originalBytes)
        let originalRecipe = try await PhotoLibrarySaver.contentEditingInput(for: asset(), handlesAdjustments: true)
        XCTAssertNil(originalRecipe.adjustmentData, "Undo of the first edit must restore the unedited original")
        XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, baselineLocation))
        try await update(latitude: 40, journal: PhotoEditUndoBatch())
        let firstVersion = try await PhotoLibrarySaver.contentEditingInput(for: asset())
        let firstBytes = try Data(contentsOf: XCTUnwrap(firstVersion.fullSizeImageURL))
        let firstRecipe = try await PhotoLibrarySaver.contentEditingInput(for: asset(), handlesAdjustments: true)
        let firstLocation = try asset().location
        let secondUndo = PhotoEditUndoBatch()
        try await update(latitude: 45, journal: secondUndo)
        XCTAssertEqual(try XCTUnwrap(asset().location).coordinate.latitude, 45, accuracy: 0.00001)
        let report = await secondUndo.undo()
        if let restoredID = report.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertEqual(report.remainingCount, 0)
        XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, firstLocation))
        let restored = try await PhotoLibrarySaver.contentEditingInput(for: asset())
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.fullSizeImageURL)), firstBytes,
                       "Undo must restore the previous edited content byte-for-byte")
        let restoredRecipe = try await PhotoLibrarySaver.contentEditingInput(for: asset(), handlesAdjustments: true)
        XCTAssertEqual(restoredRecipe.adjustmentData?.data, firstRecipe.adjustmentData?.data)
        // A later external edit blocks undo instead of reverting other changes.
        let staleUndo = PhotoEditUndoBatch()
        _ = await PhotoLibrarySaver.clearLocations(assetIdentifiers: [id], undoBatch: staleUndo)
        let current = try asset()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: current).location = CLLocation(latitude: 22, longitude: 113)
        }
        let staleReport = await staleUndo.undo()
        if let restoredID = staleReport.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(staleReport.restoredCount, 0)
        XCTAssertEqual(staleReport.remainingCount, 1)
        XCTAssertEqual(try XCTUnwrap(asset().location).coordinate.latitude, 22, accuracy: 0.00001)

        // Full history must refresh the prior entry's Photos version after each
        // successful undo, without accepting external edits as our own tokens.
        let openedLocation = try asset().location
        let history = PhotoEditUndoHistory()
        let updateOne = PhotoEditUndoBatch()
        try await update(latitude: 38, journal: updateOne)
        history.register(updateOne)
        let clearStep = PhotoEditUndoBatch()
        _ = await PhotoLibrarySaver.clearLocations(assetIdentifiers: [id], undoBatch: clearStep)
        history.register(clearStep)
        let updateTwo = PhotoEditUndoBatch()
        try await update(latitude: 42, journal: updateTwo)
        history.register(updateTwo)
        XCTAssertEqual(history.operationCount, 3)
        let undoUpdate = await history.undo()
        if let restoredID = undoUpdate.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(undoUpdate.restoredCount, 1, "\(undoUpdate.errors)")
        XCTAssertNil(try asset().location)
        let undoClear = await history.undo()
        if let restoredID = undoClear.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(undoClear.restoredCount, 1, "\(undoClear.errors)")
        XCTAssertEqual(try XCTUnwrap(asset().location).coordinate.latitude, 38, accuracy: 0.00001)
        let undoFirst = await history.undo()
        if let restoredID = undoFirst.libraryIdentifierChanges[id] {
            id = restoredID
            owned.identifiers.append(id)
        }
        XCTAssertEqual(undoFirst.restoredCount, 1, "\(undoFirst.errors)")
        XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, openedLocation))
        XCTAssertFalse(history.hasChanges)
    }
}
#endif

extension MediaAuditRegressionTests {
    #if os(macOS)
    func testExportDestinationRequiresDirectoryAccessAndDeniedUndoCanRetry() async throws {
        let files = FileManager.default
        let folder = try temporaryRoot()
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? files.removeItem(at: folder)
        }
        let source = folder.appendingPathComponent("source.jpg")
        let original = Data("selected source".utf8)
        try original.write(to: source)

        // The source remains writable even though creating or removing a
        // sibling requires a separate permission on the directory.
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        try original.write(to: source)
        XCTAssertNil(PhotoExportDirectoryAccess.writableDirectory(folder))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["source.jpg"])

        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let access = try XCTUnwrap(PhotoExportDirectoryAccess.writableDirectory(folder))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["source.jpg"])
        let output = folder.appendingPathComponent("copy.jpg")
        try Data("exported copy".utf8).write(to: output, options: .withoutOverwriting)
        let undo = PhotoEditUndoBatch()
        undo.recordExportedFile(at: output, accessURL: access.url)

        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        XCTAssertFalse(access.canCreateAndRemoveFile())
        let denied = await undo.undo()
        XCTAssertEqual(denied.restoredCount, 0)
        XCTAssertEqual(denied.remainingCount, 1)
        XCTAssertTrue(files.fileExists(atPath: output.path))

        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let retried = await undo.undo()
        XCTAssertEqual(retried.restoredCount, 1, "\(retried.errors)")
        XCTAssertEqual(retried.remainingCount, 0)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), ["source.jpg"])
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
    #endif

    func testUndoExportedFileCopiesDeletesOnlyLatestBatchAndKeepsOriginals() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, olderCopy, _) = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: source)
        let olderBytes = try Data(contentsOf: olderCopy)
        let batch = PhotoEditUndoBatch()
        let date = Date()
        let point = LocationPoint(timestamp: date, latitude: 35, longitude: 110,
            altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Copy Undo", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let output = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source],
            outputDirectory: root, exportedCopySourceURLs: [source], undoBatch: batch)
        guard case .success(let matched?, _, _, _, _, _) = try XCTUnwrap(output.first).outcome else {
            return XCTFail("Export failed")
        }
        let clear = await PhotoMetadataService.shared.clearLocations(urls: [source], outputDirectory: root,
            exportedCopySourceURLs: [source], undoBatch: batch)
        guard case .success(let cleared, _) = try XCTUnwrap(clear.first).outcome else { return XCTFail("Clear copy failed") }
        XCTAssertEqual(batch.changeCount, 2)
        XCTAssertNotEqual(matched, olderCopy)
        let report = await batch.undo()
        XCTAssertEqual(report.restoredCount, 2, "\(report.errors)")
        XCTAssertEqual(report.remainingCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: matched.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleared.path))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: olderCopy), olderBytes)
        let again = await batch.undo()
        XCTAssertEqual(again.restoredCount, 0)
    }

    func testUndoMixedFileBatchPreservesEditedCopiesAndRetriesOnlyRemainingDeletion() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, tagged, fingerprint) = try await preparedFileReplacement(in: root)
        let original = try Data(contentsOf: source)
        let copy = root.appendingPathComponent("exported.jpg")
        try FileManager.default.copyItem(at: tagged, to: copy)
        let copiedBytes = try Data(contentsOf: copy)
        let batch = PhotoEditUndoBatch()
        batch.recordExportedFile(at: copy)
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: tagged,
            expectedFingerprint: fingerprint, undoBatch: batch)
        let externalEdit = Data("subsequent edit".utf8)
        try externalEdit.write(to: copy)
        let report = await batch.undo()
        XCTAssertEqual(report.restoredCount, 1)
        XCTAssertEqual(report.remainingCount, 1)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: copy), externalEdit)
        try copiedBytes.write(to: copy)
        let retry = await batch.undo()
        XCTAssertEqual(retry.restoredCount, 1, "\(retry.errors)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testExportCopyJournalSurvivesCancellationAfterCommitAndRejectsSymlinks() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("copy.jpg")
        try Data("committed copy".utf8).write(to: copy)
        let batch = PhotoEditUndoBatch()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            batch.recordExportedFile(at: copy)
        }
        await task.value
        XCTAssertEqual(batch.changeCount, 1)
        let original = root.appendingPathComponent("original.jpg")
        try Data("original".utf8).write(to: original)
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: original)
        let conflict = await batch.undo()
        XCTAssertEqual(conflict.restoredCount, 0)
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        try FileManager.default.removeItem(at: copy)
        try Data("committed copy".utf8).write(to: copy)
        let undone = await batch.undo()
        XCTAssertEqual(undone.restoredCount, 1, "\(undone.errors)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }
}

#if os(iOS)
extension MediaAuditRegressionTests {
    func testUndoExportedPhotosCopiesDeletesCreatedAssetsAndKeepsSource() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        try XCTSkipUnless(status == .authorized || status == .limited)
        let root = try temporaryRoot()
        let source = root.appendingPathComponent("undo-copy-\(UUID().uuidString).jpg")
        try syntheticJPEG(at: source)
        let originalBytes = try Data(contentsOf: source)
        let date = Date()
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            altitude: 0, horizontalAccuracy: 8, source: .importedGPX)
        let previousID = try await PhotoLibrarySaver.save(source, mediaKind: .photo, point: point)
        let batch = PhotoEditUndoBatch()
        let id = try await PhotoLibrarySaver.save(source, mediaKind: .photo, point: point, undoBatch: batch)
        let secondID = try await PhotoLibrarySaver.save(source, mediaKind: .photo, point: point, undoBatch: batch)
        addTeardownBlock {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [previousID, id, secondID], options: nil)
            if assets.count > 0 {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [id, secondID], options: nil).count, 2)
        XCTAssertEqual(batch.changeCount, 2)
        if ProcessInfo.processInfo.environment["SHUTTERMAP_UNDO_DENY_FIRST"] == "1" {
            // The interactive runner chooses Don't Allow on the first native alert.
            let denied = await batch.undo()
            XCTAssertEqual(denied.restoredCount, 0)
            XCTAssertEqual(denied.remainingCount, 2)
            XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [id, secondID], options: nil).count, 2)
        }
        let result = await batch.undo()
        XCTAssertEqual(result.restoredCount, 2, "\(result.errors)")
        XCTAssertEqual(result.remainingCount, 0)
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [id, secondID], options: nil).count, 0)
        XCTAssertNotNil(PHAsset.fetchAssets(withLocalIdentifiers: [previousID], options: nil).firstObject,
                        "An earlier exported copy is outside this batch")
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testUndoPhotosExportWithAddOnlySnapshotVerifiesBytesAndKeepsLaterEdits() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        try XCTSkipUnless(status == .authorized || status == .limited)
        let root = try temporaryRoot()
        let source = root.appendingPathComponent("undo-cleared-copy-\(UUID().uuidString).jpg")
        try syntheticJPEG(at: source)
        let clear = await PhotoMetadataService.shared.clearLocations(urls: [source], outputDirectory: root)
        guard case .success(let output, _) = try XCTUnwrap(clear.first).outcome else { return XCTFail("Clear failed") }
        let normalBatch = PhotoEditUndoBatch()
        let id = try await PhotoLibrarySaver.saveWithoutLocation(output, mediaKind: .photo, undoBatch: normalBatch)
        addTeardownBlock {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
            if assets.count > 0 {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        // Model the journal produced under add-only authorization, then run
        // the real resource readback and native deletion with granted access.
        let batch = PhotoEditUndoBatch()
        batch.recordExportedLibraryAsset(.init(identifier: id, version: nil, location: nil,
            sourceFingerprint: try PhotoSourceFingerprint.capture(at: output)))
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).location = CLLocation(latitude: 20, longitude: 100)
        }
        let conflict = await batch.undo()
        XCTAssertEqual(conflict.restoredCount, 0)
        XCTAssertEqual(conflict.remainingCount, 1)
        let current = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: current).location = nil }
        let result = await batch.undo()
        XCTAssertEqual(result.restoredCount, 1, "\(result.errors)")
        XCTAssertEqual(result.remainingCount, 0)
        XCTAssertNil(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
#endif

extension MediaAuditRegressionTests {
    func testUndoHistoryReturnsThroughEveryFileEditAndExportToOpenedState() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, tagged, fingerprint) = try await preparedFileReplacement(in: root)
        let opened = try Data(contentsOf: source)
        let matched = try Data(contentsOf: tagged)
        let history = PhotoEditUndoHistory()
        let first = PhotoEditUndoBatch()
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: tagged,
            expectedFingerprint: fingerprint, undoBatch: first)
        history.register(first)
        history.register(first)
        history.register(PhotoEditUndoBatch())
        XCTAssertEqual(history.operationCount, 1, "Duplicate or failed operations must not consume a step")
        let second = PhotoEditUndoBatch()
        let clear = await PhotoMetadataService.shared.clearLocations(urls: [source],
            fileReplacementURLs: [source], outputDirectory: root)
        let result = try XCTUnwrap(clear.first)
        guard case .success(let cleared, _) = result.outcome else { return XCTFail("Clear failed") }
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: cleared,
            expectedFingerprint: result.sourceFingerprint, undoBatch: second)
        history.register(second)
        let clearedBytes = try Data(contentsOf: source)
        let third = PhotoEditUndoBatch()
        let copied = await PhotoMetadataService.shared.clearLocations(urls: [source], outputDirectory: root,
            exportedCopySourceURLs: [source], undoBatch: third)
        guard case .success(let copy, _) = try XCTUnwrap(copied.first).outcome else { return XCTFail("Copy failed") }
        history.register(third)
        XCTAssertEqual(history.operationCount, 3)
        var report = await history.undo()
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertEqual(history.operationCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: source), clearedBytes)
        report = await history.undo()
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertEqual(history.operationCount, 1)
        XCTAssertEqual(try Data(contentsOf: source), matched)
        report = await history.undo()
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertFalse(history.hasChanges)
        XCTAssertEqual(try Data(contentsOf: source), opened)
    }

    func testUndoHistorySkipsCopiesAlreadyDeletedWithoutLosingEarlierSteps() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = PhotoEditUndoHistory()
        let firstURL = root.appendingPathComponent("first.jpg")
        let secondURL = root.appendingPathComponent("second.jpg")
        for url in [firstURL, secondURL] {
            try Data("copy".utf8).write(to: url)
            let batch = PhotoEditUndoBatch()
            batch.recordExportedFile(at: url)
            history.register(batch)
        }
        try FileManager.default.removeItem(at: secondURL)
        let missing = await history.undo()
        XCTAssertEqual(missing.restoredCount, 1, "\(missing.errors)")
        XCTAssertEqual(history.operationCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        let earlier = await history.undo()
        XCTAssertEqual(earlier.restoredCount, 1, "\(earlier.errors)")
        XCTAssertFalse(history.hasChanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
    }

    func testUndoHistoryKeepsEarlierStepsBehindConflictsAndSupportsNewBranch() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.bin")
        let opened = Data("opened".utf8)
        try opened.write(to: source)
        let history = PhotoEditUndoHistory()
        for step in 1...12 {
            let output = root.appendingPathComponent("step-\(step).bin")
            try Data("step \(step)".utf8).write(to: output)
            let batch = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                expectedFingerprint: PhotoSourceFingerprint.capture(at: source), undoBatch: batch)
            history.register(batch)
        }
        XCTAssertEqual(history.operationCount, 12)
        try Data("external".utf8).write(to: source)
        let failed = await history.undo()
        XCTAssertEqual(failed.restoredCount, 0)
        XCTAssertEqual(history.operationCount, 12)
        try Data("step 12".utf8).write(to: source)
        for step in (7...12).reversed() {
            let report = await history.undo()
            XCTAssertEqual(report.restoredCount, 1)
            XCTAssertEqual(history.operationCount, step - 1)
            XCTAssertEqual(try Data(contentsOf: source), Data("step \(step - 1)".utf8))
        }
        let newOutput = root.appendingPathComponent("new-branch.bin")
        try Data("new branch".utf8).write(to: newOutput)
        let branch = PhotoEditUndoBatch()
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: newOutput,
            expectedFingerprint: PhotoSourceFingerprint.capture(at: source), undoBatch: branch)
        history.register(branch)
        XCTAssertEqual(history.operationCount, 7)
        _ = await history.undo()
        for _ in 1...6 { _ = await history.undo() }
        XCTAssertFalse(history.hasChanges)
        XCTAssertEqual(try Data(contentsOf: source), opened)
    }

    #if os(macOS)
    func testUndoHistoryRestoresSuccessiveVideoUpdatesToOpenedBytes() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        let source = root.appendingPathComponent("source.mov")
        try FileManager.default.copyItem(at: sample, to: source)
        var versions = [try Data(contentsOf: source)]
        let history = PhotoEditUndoHistory()
        let date = Date()
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for step in 1...3 {
            let point = LocationPoint(timestamp: date, latitude: Double(30 + step), longitude: 120,
                altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
            let output = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                fallbackCaptureDates: [source: date], knownMediaKinds: [source: .video],
                preferFallbackCaptureDates: [source], fileReplacementURLs: [source], outputDirectory: root)
            let result = try XCTUnwrap(output.first)
            guard case .success(let url?, _, _, _, true, .video) = result.outcome else { return XCTFail("Video match failed: \(result.outcome)") }
            let batch = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: url,
                expectedFingerprint: result.sourceFingerprint, undoBatch: batch)
            history.register(batch)
            versions.append(try Data(contentsOf: source))
        }
        for step in (0...2).reversed() {
            let report = await history.undo()
            XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
            XCTAssertEqual(try Data(contentsOf: source), versions[step])
        }
        XCTAssertFalse(history.hasChanges)
    }
    #endif
}

extension MediaAuditRegressionTests {
    private func informationFixture(at url: URL, type: UTType = .jpeg,
        contactText: String = "test@example.invalid · https://example.invalid · +123456789 · Meet @ lobby · https://guide.example.invalid is a reference"
    ) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24,
            bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/audit/"
          xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
          xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
          xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/">
          <audit:Marker>retain-custom</audit:Marker>
          <audit:Author>retain-custom-author</audit:Author><audit:Copyright>retain-custom-rights</audit:Copyright>
          <xmp:Rating>4</xmp:Rating><dc:description>retain-caption</dc:description>
          <dc:subject><rdf:Bag><rdf:li>retain-keyword</rdf:li></rdf:Bag></dc:subject>
          <dc:creator><rdf:Seq><rdf:li>Test Author</rdf:li></rdf:Seq></dc:creator>
          <tiff:Artist>Test Author</tiff:Artist><tiff:Copyright>Test Copyright</tiff:Copyright>
          <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">Test Copyright</rdf:li></rdf:Alt></dc:rights>
          <xmpRights:WebStatement>https://example.invalid</xmpRights:WebStatement>
          <Iptc4xmpCore:Contact>\(contactText)</Iptc4xmpCore:Contact>
          <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource">
            <Iptc4xmpCore:CiEmailWork>test@example.invalid</Iptc4xmpCore:CiEmailWork>
            <Iptc4xmpCore:CiUrlWork>https://example.invalid</Iptc4xmpCore:CiUrlWork>
            <Iptc4xmpCore:CiTelWork>+123456789</Iptc4xmpCore:CiTelWork>
          </Iptc4xmpCore:CreatorContactInfo>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
            type.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.2,
                kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 121.4,
                kCGImagePropertyGPSLongitudeRef: "E"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:09:12 10:00:00",
                kCGImagePropertyExifISOSpeedRatings: [200], kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifLensModel: "Fixture Lens"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Fixture Camera",
                kCGImagePropertyTIFFArtist: "Test Author", kCGImagePropertyTIFFCopyright: "Test Copyright"]
        ]
        CGImageDestinationAddImageAndMetadata(destination, try XCTUnwrap(context.makeImage()), metadata,
                                             properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func assertClearedInformation(_ url: URL, scope: PhotoMetadataClearScope,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any]
        if scope.removesLocation { XCTAssertTrue(gps == nil || gps!.isEmpty, file: file, line: line) }
        else { XCTAssertEqual(gps?[kCGImagePropertyGPSLatitude as String] as? Double, 31.2, file: file, line: line) }
        let meta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let packet = String(decoding: try XCTUnwrap(CGImageMetadataCreateXMPData(meta, nil)) as Data, as: UTF8.self)
        for value in ["Test Author", "Test Copyright", "test@example.invalid", "https://example.invalid</"] {
            XCTAssertEqual(packet.contains(value), !scope.removesWrittenInformation, "\(value) in \(url.lastPathComponent)", file: file, line: line)
        }
        XCTAssertTrue(packet.contains("retain-custom"), file: file, line: line)
        XCTAssertTrue(packet.contains("+123456789"), file: file, line: line)
        XCTAssertTrue(packet.contains("Fixture Camera"), file: file, line: line)
        for retained in ["retain-custom-author", "retain-custom-rights", "retain-caption", "retain-keyword", "Fixture Lens"] {
            XCTAssertTrue(packet.contains(retained), retained, file: file, line: line)
        }
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(meta, nil, "xmp:Rating" as CFString) as String?, "4", file: file, line: line)
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String, "2026:09:12 10:00:00", file: file, line: line)
    }

    func testClearWrittenInformationPreservesUnrelatedContactNotesExactly() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("notes.jpg")
        let note = "  Meet @ lobby  ;  https://guide.example.invalid is a reference  |  +123456789  "
        try informationFixture(at: source, contactText: note)
        let original = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let originalMeta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(original, 0, nil))
        let expected = try XCTUnwrap(CGImageMetadataCopyStringValueWithPath(originalMeta, nil, "Iptc4xmpCore:Contact" as CFString) as String?)
        for scope: PhotoMetadataClearScope in [.writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                outputDirectory: root.appendingPathComponent(UUID().uuidString))
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("Clear failed: \(results)")
            }
            try assertClearedInformation(output, scope: scope)
            let cleared = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let meta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(cleared, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(meta, nil, "Iptc4xmpCore:Contact" as CFString) as String?, expected)
        }
    }

    private func clearedPhotoPixels(_ url: URL) throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: image.width * image.height * 4)
    }

    func testClearInformationScopesPreserveUnselectedMetadataAndUndoBytes() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.jpeg, .heic, .png, .tiff] {
            let source = root.appendingPathComponent("original.\(type.preferredFilenameExtension!)")
            try informationFixture(at: source, type: type)
            let original = try Data(contentsOf: source)
            for scope in PhotoMetadataClearScope.allCases {
                let batch = PhotoEditUndoBatch()
                let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                    fileReplacementURLs: [source], outputDirectory: root.appendingPathComponent(UUID().uuidString))
                let result = try XCTUnwrap(results.first)
                guard case .success(let output, _) = result.outcome else {
                    XCTFail("\(type.identifier) \(scope): \(result.outcome)"); continue
                }
                XCTAssertEqual(try Data(contentsOf: source), original)
                try assertClearedInformation(output, scope: scope)
                let clearedImage = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                let clearedMeta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(clearedImage, 0, nil))
                let contact = try XCTUnwrap(CGImageMetadataCopyStringValueWithPath(clearedMeta, nil, "Iptc4xmpCore:Contact" as CFString) as String?)
                XCTAssertTrue(contact.contains("Meet @ lobby"))
                XCTAssertTrue(contact.contains("https://guide.example.invalid is a reference"))
                XCTAssertEqual(try clearedPhotoPixels(output), try clearedPhotoPixels(source), "Metadata clearing must preserve decoded pixels")
                try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                    expectedFingerprint: result.sourceFingerprint, undoBatch: batch)
                try assertClearedInformation(source, scope: scope)
                let report = await batch.undo()
                XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
                XCTAssertEqual(try Data(contentsOf: source), original)
            }
        }
    }

    func testClearWrittenInformationAfterMatchingWithNoOtherContactFields() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.jpeg, .heic, .png, .tiff] {
            let source = root.appendingPathComponent("matched.\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: source, type: type)
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
                altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
            let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
                website: "https://example.invalid", copyrightOverride: "Test Copyright",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let matches = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source], outputDirectory: root)
            guard case .success(let matched?, _, _, _, true, _) = try XCTUnwrap(matches.first).outcome else {
                return XCTFail("Fixture match failed")
            }
            for scope: PhotoMetadataClearScope in [.writtenInformation, .all] {
                let cleared = await PhotoMetadataService.shared.clearLocations(urls: [matched], scope: scope,
                    outputDirectory: root.appendingPathComponent(UUID().uuidString))
                guard case .success(let output, _) = try XCTUnwrap(cleared.first).outcome else {
                    return XCTFail("Clearing \(type.identifier) last contact fields failed: \(cleared)")
                }
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                let meta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
                let packet = String(decoding: try XCTUnwrap(CGImageMetadataCreateXMPData(meta, nil)) as Data, as: UTF8.self)
                for value in ["Test Author", "Test Copyright", "test@example.invalid", "https://example.invalid</"] {
                    XCTAssertFalse(packet.contains(value))
                }
                XCTAssertTrue(packet.contains("preserve-custom"))
            }
        }
    }

    func testClearAllWithoutWrittenInformationPreservesPixelsAndOtherFieldsAcrossFormats() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.jpeg, .heic, .png, .tiff] {
            let source = root.appendingPathComponent("no-author.\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: source, type: type, includesAuthor: false)
            let baseline = try Data(contentsOf: source)
            for scope in PhotoMetadataClearScope.allCases {
                let before = try PhotoMetadataClearSummary.inspect(at: source, scope: scope)
                XCTAssertTrue(before.hadLocation)
                XCTAssertTrue(try PhotoMetadataClearSummary.inspect(
                    at: source, scope: scope, libraryHasLocation: false
                ).hadLocation, "A missing Photos location must not hide embedded GPS")
                XCTAssertFalse(before.hadWrittenInformation)
                XCTAssertEqual(before.effectiveScope, scope == .writtenInformation ? nil : .location)
                let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                    outputDirectory: root.appendingPathComponent(UUID().uuidString))
                let result = try XCTUnwrap(results.first)
                guard case .success(let output, _) = result.outcome else {
                    XCTFail("\(type.identifier) \(scope): \(result.outcome)"); continue
                }
                XCTAssertEqual(result.clearSummary, before)
                let after = try PhotoMetadataClearSummary.inspect(at: output, scope: .all)
                XCTAssertEqual(after.hadLocation, !scope.removesLocation)
                XCTAssertFalse(after.hadWrittenInformation)
                XCTAssertEqual(try clearedPhotoPixels(output), try clearedPhotoPixels(source))
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                let tags = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(tags, nil, "audit:Marker" as CFString) as String?, "preserve-custom")
                if scope == .writtenInformation { XCTAssertEqual(try Data(contentsOf: output), baseline) }
            }
            XCTAssertEqual(try Data(contentsOf: source), baseline)
        }
    }

    func testClearSummaryDistinguishesAbsentFieldsAndRejectsUnreadableSources() throws {
        XCTAssertEqual(PhotoMetadataClearSummary(scope: .all, hadLocation: true, hadWrittenInformation: false).message,
            [L10n.text("已清除位置信息"), L10n.text("没有作者、邮箱、网址或版权信息，无需清除")].joined(separator: L10n.text("；")))
        XCTAssertEqual(PhotoMetadataClearSummary(scope: .writtenInformation, hadLocation: true, hadWrittenInformation: false).message,
            L10n.text("没有作者、邮箱、网址或版权信息，无需清除"))
        XCTAssertEqual(PhotoMetadataClearSummary(scope: .location, hadLocation: false, hadWrittenInformation: true).message,
            L10n.text("没有位置信息，无需清除"))
        XCTAssertThrowsError(try PhotoMetadataClearSummary.inspect(at: URL(fileURLWithPath: "/missing-\(UUID()).png"), scope: .all))
    }

    func testScreenshotPNGCanWriteAndClearAllManagedFieldsInExportedCopy() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("screenshot.png")
        try syntheticJPEG(at: source, type: .png, includesAuthor: false, includesXMP: false)
        let baseline = try Data(contentsOf: source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.69856, longitude: 126.58832,
            altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "Screenshot Author", email: "author@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Screenshot Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let matches = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source], outputDirectory: root)
        guard case .success(let matched?, _, _, _, true, _) = try XCTUnwrap(matches.first).outcome else {
            return XCTFail("Screenshot write failed: \(matches)")
        }
        let beforeClear = try PhotoMetadataClearSummary.inspect(at: matched, scope: .all)
        XCTAssertTrue(beforeClear.hadLocation)
        XCTAssertTrue(beforeClear.hadWrittenInformation)
        let cleared = await PhotoMetadataService.shared.clearLocations(urls: [matched], scope: .all, outputDirectory: root)
        guard case .success(let output, _) = try XCTUnwrap(cleared.first).outcome else {
            return XCTFail("Screenshot clear failed: \(cleared)")
        }
        let afterClear = try PhotoMetadataClearSummary.inspect(at: output, scope: .all)
        XCTAssertFalse(afterClear.hadLocation)
        XCTAssertFalse(afterClear.hadWrittenInformation)
        XCTAssertEqual(try Data(contentsOf: source), baseline)
        XCTAssertEqual(try clearedPhotoPixels(output), try clearedPhotoPixels(matched))
    }

    func testPNGUserCommentNormalizationRetainsTextLanguagesAndQualifiers() throws {
        func comment(_ content: String, namespace: String = "http://ns.adobe.com/exif/1.0/") throws -> CGImageMetadataTag {
            let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:exif="\(namespace)" xmlns:audit="https://example.invalid/audit/">
                  <exif:UserComment>\(content)</exif:UserComment>
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
            """
            let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(xmp.utf8) as CFData))
            return try XCTUnwrap(((CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]) ?? []).first {
                CGImageMetadataTagCopyName($0) as String? == "UserComment"
                    && CGImageMetadataTagCopyNamespace($0) as String? == namespace
            })
        }
        let scalar = try XCTUnwrap(CGImageMetadataTagCreate(kCGImageMetadataNamespaceExif,
            kCGImageMetadataPrefixExif, "UserComment" as CFString, .string, "Screenshot" as CFString))
        let expected = PNGEmbeddedXMPPolicy.semanticSignature(of: scalar)
        XCTAssertNotNil(expected)
        XCTAssertEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: try comment("Screenshot")), expected)
        XCTAssertEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: try comment(
            "<rdf:Alt><rdf:li xml:lang=\"x-default\">Screenshot</rdf:li></rdf:Alt>")), expected)
        for content in [
            "Different screenshot",
            "<rdf:Alt><rdf:li xml:lang=\"fr-FR\">Screenshot</rdf:li></rdf:Alt>",
            "<rdf:Alt><rdf:li xml:lang=\"x-default\">Screenshot</rdf:li><rdf:li xml:lang=\"zh-CN\">截图</rdf:li></rdf:Alt>",
            "<rdf:Alt><rdf:li xml:lang=\"x-default\" audit:Note=\"keep\">Screenshot</rdf:li></rdf:Alt>"
        ] {
            XCTAssertNotEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: try comment(content)), expected, content)
        }
        XCTAssertNotEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: try comment(
            "Screenshot", namespace: "https://example.invalid/not-exif/")), expected)
    }

    func testPNGPacketReplacementPreservesNonXMPChunksAndRejectsTruncation() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        try syntheticJPEG(at: source, type: .png)
        let original = try Data(contentsOf: source)
        func checkedChunks(_ data: Data) throws -> [(type: String, bytes: Data, isXMP: Bool)] {
            var chunks: [(String, Data, Bool)] = []
            var offset = 8
            func number(_ offset: Int) -> UInt32 {
                data[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            }
            while offset + 12 <= data.count {
                let length = Int(number(offset))
                let end = offset + 8 + length
                guard end + 4 <= data.count else { throw CocoaError(.fileReadCorruptFile) }
                let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
                var crc: UInt32 = 0xffff_ffff
                for byte in data[(offset + 4)..<end] {
                    crc ^= UInt32(byte)
                    for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
                }
                XCTAssertEqual(crc ^ 0xffff_ffff, number(end), type)
                chunks.append((type, Data(data[offset..<(end + 4)]), type == "iTXt"
                    && data[(offset + 8)..<end].starts(with: Data("XML:com.adobe.xmp\0".utf8))))
                offset = end + 4
            }
            XCTAssertEqual(offset, data.count)
            return chunks
        }
        let originalChunks = try checkedChunks(original).filter { !$0.isXMP }.map(\.bytes)
        var input = source
        for step in 0..<2 {
            let output = root.appendingPathComponent("packet-\(step).png")
            try PNGEmbeddedXMPPolicy.writeMetadataPacket(try metadata(marker: "step-\(step)"), from: input, to: output)
            let chunks = try checkedChunks(Data(contentsOf: output))
            XCTAssertEqual(chunks.filter { !$0.isXMP }.map(\.bytes), originalChunks)
            XCTAssertEqual(chunks.filter(\.isXMP).count, 1)
            XCTAssertLessThan(try XCTUnwrap(chunks.firstIndex(where: \.isXMP)),
                              try XCTUnwrap(chunks.firstIndex { $0.type == "IDAT" }))
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let tags = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(tags, nil, "audit:Marker" as CFString) as String?, "step-\(step)")
            input = output
        }
        let broken = root.appendingPathComponent("truncated.png")
        try original.dropLast().write(to: broken)
        let before = try Data(contentsOf: input)
        XCTAssertThrowsError(try PNGEmbeddedXMPPolicy.writeMetadataPacket(try metadata(), from: broken, to: input))
        XCTAssertEqual(try Data(contentsOf: input), before)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    private func auditPNGChunk(_ type: String, _ payload: Data) -> Data {
        func word(_ n: UInt32) -> Data {
            Data([UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
        }
        let body = Data(type.utf8) + payload
        var crc: UInt32 = 0xffff_ffff
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        }
        return word(UInt32(payload.count)) + body + word(crc ^ 0xffff_ffff)
    }

    private func auditPNGChunks(_ data: Data) throws -> [(type: String, payload: Data, bytes: Data)] {
        var result: [(String, Data, Data)] = [], offset = 8
        while offset + 12 <= data.count {
            let length = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard length <= data.count - offset - 12 else { throw CocoaError(.fileReadCorruptFile) }
            let end = offset + length + 12
            result.append((String(decoding: data[offset + 4..<offset + 8], as: UTF8.self),
                           data.subdata(in: offset + 8..<end - 4), data.subdata(in: offset..<end)))
            offset = end
        }
        guard offset == data.count else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private func indexedStripePNG(metadata: Data = Data(), afterIndex: Data = Data(), secondOffsetAdjustment: UInt32 = 0,
                                  secondStartRow: UInt32 = 12) throws -> Data {
        // A 32 x 24 RGB image with two different patterns. The single zlib stream
        // has a full flush after 12 scanlines, on the boundary between the IDATs.
        let top = try XCTUnwrap(Data(base64Encoded: "eJxiUA5snmj+iXYkw6gFoxaMWjBqAWESAAAA//8="))
        let bottom = try XCTUnwrap(Data(base64Encoded: "Y7i7SPjLuRLakQyjFoxaMGrBqAWESQD0otr9"))
        func words(_ values: [UInt32]) -> Data {
            Data(values.flatMap { value in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } })
        }
        let first = auditPNGChunk("IDAT", top)
        // Offsets refer to chunk boundaries, relative to the start of iDOT.
        let firstOffset = 40 + UInt32(afterIndex.count)
        let table = words([2, 0, 12, firstOffset, secondStartRow, 12,
                           firstOffset + UInt32(first.count) + secondOffsetAdjustment])
        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.append(auditPNGChunk("IHDR", words([32, 24]) + Data([8, 2, 0, 0, 0])))
        png.append(auditPNGChunk("sRGB", Data([0])))
        // 3000 pixels/metre exposes rounding in ImageIO’s intermediate metadata donor.
        png.append(auditPNGChunk("pHYs", words([3000, 3000]) + Data([1])))
        png.append(auditPNGChunk("caMe", Data("preserve-camera-payload".utf8)))
        png.append(metadata)
        png.append(auditPNGChunk("iDOT", table))
        png.append(afterIndex)
        png.append(first)
        png.append(auditPNGChunk("IDAT", bottom))
        png.append(auditPNGChunk("IEND", Data()))
        return png
    }

    func testPNGLegacyEXIFAndAPP1ClearEachCopyOfSelectedFields() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let donor = root.appendingPathComponent("donor.png")
        try informationFixture(at: donor, type: .png)
        let donorChunks = try auditPNGChunks(Data(contentsOf: donor))
        let exif = try XCTUnwrap(donorChunks.first { $0.type == "eXIf" })
        let xmp = try XCTUnwrap(donorChunks.first { $0.type == "iTXt" && $0.payload.starts(with: Data("XML:com.adobe.xmp\0".utf8)) })
        let xmpPrefix = Data("XML:com.adobe.xmp\0\0\0\0\0".utf8)
        let app1 = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        func profile(_ key: String, _ binary: Data) -> Data {
            let hex = binary.map { String(format: "%02x", $0) }.joined()
            return auditPNGChunk("tEXt", Data("\(key)\0\nprofile\n\(binary.count)\n\(hex)\n".utf8))
        }
        func decodedProfile(_ key: String, in data: Data) throws -> Data {
            let value = try XCTUnwrap(auditPNGChunks(data).first { $0.payload.starts(with: Data((key + "\0").utf8)) })
            let header = try XCTUnwrap(value.payload.firstIndex(of: 0))
            let lines = String(decoding: value.payload[(header+1)...], as: UTF8.self).split(separator: "\n")
            let size = try XCTUnwrap(Int(lines[1]))
            let hex = Array(lines.dropFirst(2).joined())
            XCTAssertEqual(hex.count, size * 2)
            return try Data(stride(from: 0, to: hex.count, by: 2).map {
                try XCTUnwrap(UInt8(String(hex[$0..<$0+2]), radix: 16))
            })
        }
        let legacyEXIF = profile("Raw profile type exif", Data("Exif\0\0".utf8) + exif.payload)
        let legacyXMP = profile("Raw profile type APP1", app1 + xmp.payload.dropFirst(xmpPrefix.count))
        let source = root.appendingPathComponent("legacy.png")
        let decode = root.appendingPathComponent("readback.png")
        let protected = try auditPNGChunks(indexedStripePNG()).map(\.bytes)
        for standard in [Data(), exif.bytes + xmp.bytes] {
            let original = try indexedStripePNG(metadata: standard + legacyEXIF + legacyXMP)
            try original.write(to: source)
            let pixels = try clearedPhotoPixels(source)
            for scope in PhotoMetadataClearScope.allCases {
                let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                                                                               outputDirectory: root)
                guard case .success(let url, _) = try XCTUnwrap(results.first).outcome else {
                    return XCTFail("Legacy PNG clear failed: \(results)")
                }
                let bytes = try Data(contentsOf: url)
                let flags = try PhotoMetadataClearSummary.inspect(at: url, scope: .all)
                XCTAssertEqual(flags.hadLocation, !scope.removesLocation)
                XCTAssertEqual(flags.hadWrittenInformation, !scope.removesWrittenInformation)
                XCTAssertEqual(try clearedPhotoPixels(url), pixels)
                XCTAssertEqual(try auditPNGChunks(bytes).filter { protected.contains($0.bytes) }.map(\.bytes), protected)
                // Independently decode the legacy carriers into a standard PNG.
                // This catches an app writer and reader both ignoring APP1.
                let tiff = try decodedProfile("Raw profile type exif", in: bytes)
                let packet = try decodedProfile("Raw profile type APP1", in: bytes)
                XCTAssertTrue(tiff.starts(with: Data("Exif\0\0".utf8)))
                XCTAssertTrue(packet.starts(with: app1))
                let metadata = auditPNGChunk("eXIf", Data(tiff.dropFirst(6)))
                    + auditPNGChunk("iTXt", xmpPrefix + packet.dropFirst(app1.count))
                try indexedStripePNG(metadata: metadata).write(to: decode)
                try assertClearedInformation(decode, scope: scope)
                XCTAssertEqual(try Data(contentsOf: source), original)
            }
        }
        let broken = try indexedStripePNG(metadata: auditPNGChunk("tEXt",
            Data("Raw profile type APP1\0\nexif\n64\n1234\n".utf8)))
        try broken.write(to: source)
        let invalid = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: .all, outputDirectory: root)
        guard case .failure = try XCTUnwrap(invalid.first).outcome else { return XCTFail("Malformed profile accepted") }
        XCTAssertEqual(try Data(contentsOf: source), broken)
    }

    func testPNGIndexedStripesClearSelectedInformationWithoutChangingImageOrOtherMetadata() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("stripes.png")
        let bare = try indexedStripePNG()
        try bare.write(to: source)
        let baselinePixels = try clearedPhotoPixels(source)
        XCTAssertGreaterThan(Set(baselinePixels).count, 3)
        for scope in PhotoMetadataClearScope.allCases {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("An indexed PNG with no selected fields must allow a no-op: \(results)")
            }
            XCTAssertEqual(try Data(contentsOf: output), bare)
        }

        let donor = root.appendingPathComponent("fixture.png")
        try informationFixture(at: donor, type: .png)
        let metadataChunks = try auditPNGChunks(Data(contentsOf: donor)).filter {
            ["eXIf", "iTXt", "tEXt", "zTXt"].contains($0.type)
        }
        let tagged = try indexedStripePNG(metadata: metadataChunks.reduce(into: Data()) { $0.append($1.bytes) })
        try tagged.write(to: source)
        let imageChunks = try auditPNGChunks(bare)
        let protected = Set(imageChunks.map(\.type))
        let index = try XCTUnwrap(imageChunks.firstIndex { $0.type == "iDOT" })
        let indexedTail = imageChunks[index...].map(\.bytes)
        for scope in PhotoMetadataClearScope.allCases {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("Indexed PNG clear failed for \(scope): \(results)")
            }
            try assertClearedInformation(output, scope: scope)
            let chunks = try auditPNGChunks(Data(contentsOf: output))
            XCTAssertEqual(chunks.filter { protected.contains($0.type) }.map(\.bytes), imageChunks.map(\.bytes))
            let outputIndex = try XCTUnwrap(chunks.firstIndex { $0.type == "iDOT" })
            XCTAssertEqual(chunks[outputIndex...].map(\.bytes), indexedTail, "The table must still address both IDATs")
            XCTAssertEqual(try clearedPhotoPixels(output), baselinePixels)
            XCTAssertEqual(try Data(contentsOf: source), tagged)
        }
    }

    func testPNGIndexedStripesClearNativeEXIFWithoutInventingXMP() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let donor = root.appendingPathComponent("donor.png")
        try informationFixture(at: donor, type: .png)
        let exif = try XCTUnwrap(auditPNGChunks(Data(contentsOf: donor)).first { $0.type == "eXIf" })
        let original = try indexedStripePNG(metadata: exif.bytes)
        let source = root.appendingPathComponent("native-exif.png")
        try original.write(to: source)
        let expected = try pngNativeFields(at: source)
        for scope in PhotoMetadataClearScope.allCases {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("Native EXIF clear failed: \(results)")
            }
            let chunks = try auditPNGChunks(Data(contentsOf: output))
            XCTAssertFalse(chunks.contains { $0.payload.starts(with: Data("XML:com.adobe.xmp\0".utf8)) })
            let fields = try pngNativeFields(at: output)
            XCTAssertEqual(fields[0x8825] != nil, !scope.removesLocation)
            for tag in [0x013b, 0x8298] {
                XCTAssertNotNil(expected[tag])
                XCTAssertEqual(fields[tag], scope.removesWrittenInformation ? nil : expected[tag])
            }
            XCTAssertNotNil(expected[0x010f])
            XCTAssertEqual(fields[0x010f], expected[0x010f], "Camera make is outside every clear scope")
            XCTAssertEqual(try clearedPhotoPixels(output), try clearedPhotoPixels(source))
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testPNGIndexedStripesRejectInvalidOffsetsRowsAndPlacementEvenOnNoOpClear() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("damaged.png")
        // Apple requires the index immediately before the image, even when the
        // recorded offsets still point to the right IDATs across the gap.
        let gap = auditPNGChunk("caMe", Data("between-index-and-image".utf8))
        for original in [try indexedStripePNG(secondOffsetAdjustment: 1), try indexedStripePNG(secondStartRow: 11),
                         try indexedStripePNG(afterIndex: gap)] {
            try original.write(to: source)
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: .all, outputDirectory: root)
            guard case .failure = try XCTUnwrap(results.first).outcome else {
                return XCTFail("An invalid iDOT index must not report a successful clear")
            }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    private func cameraPNG(at url: URL, extraType: String = "caMe", duplicateEXIF: Bool = false,
                           corruptCRC: Bool = false) throws -> Data {
        try syntheticJPEG(at: url, type: .png, includesAuthor: false, includesXMP: false, orientation: 1)
        let original = try Data(contentsOf: url)
        let tiff = Data([0x4d,0x4d,0,42,0,0,0,8,0,2,
            0x01,0x12,0,3,0,0,0,1,0,1,0,0,
            0xc5,0x1c,0,4,0,0,0,1,0x07,0x5b,0xcd,0x15,0,0,0,0])
        var opaque = auditPNGChunk(extraType, Data("OpaqueCameraInformation:123456789".utf8))
        if corruptCRC { opaque[opaque.count - 1] ^= 1 }
        var data = Data(original.prefix(8)), inserted = false
        for chunk in try auditPNGChunks(original) {
            if chunk.type == "eXIf" { continue }
            if chunk.type == "IDAT", !inserted {
                data.append(opaque)
                data.append(auditPNGChunk("eXIf", tiff))
                if duplicateEXIF { data.append(auditPNGChunk("eXIf", tiff)) }
                data.append(auditPNGChunk("tEXt", Data("Author\0Old Author".utf8)))
                data.append(auditPNGChunk("tEXt", Data("Copyright\0Old Copyright".utf8)))
                inserted = true
            }
            data.append(chunk.bytes)
        }
        try data.write(to: url)
        return data
    }

    func testPNGCameraOpaqueChunksAndPrivateEXIFSurviveServiceWriteClearRematch() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("camera.png")
        let original = try cameraPNG(at: source)
        let originalChunks = try auditPNGChunks(original)
        let opaque = try XCTUnwrap(originalChunks.first { $0.type == "caMe" }).bytes
        let imageChunks = originalChunks.filter { ["IHDR", "IDAT", "IEND", "iCCP", "sRGB", "gAMA"].contains($0.type) }.map(\.bytes)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "New Author", email: "mail@example.invalid",
            website: "https://example.invalid", copyrightOverride: "New Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        func verify(_ url: URL) throws {
            let chunks = try auditPNGChunks(Data(contentsOf: url))
            XCTAssertEqual(chunks.filter { $0.type == "caMe" }.map(\.bytes), [opaque])
            XCTAssertEqual(chunks.filter { ["IHDR", "IDAT", "IEND", "iCCP", "sRGB", "gAMA"].contains($0.type) }.map(\.bytes), imageChunks)
            let exif = try XCTUnwrap(chunks.first { $0.type == "eXIf" }).payload
            XCTAssertNotNil(exif.range(of: Data([0xc5,0x1c,0,4,0,0,0,1,0x07,0x5b,0xcd,0x15])))
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: url)
        }
        let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: source.lastPathComponent, point: point, captureDate: date,
            profile: profile, outputDirectory: root)
        try verify(written)
        try requireDownloadedImageFields(written, profile: profile, hasWritten: true, hasLocation: true)
        XCTAssertNil(try Data(contentsOf: written).range(of: Data("Old Author".utf8)))
        XCTAssertNil(try Data(contentsOf: written).range(of: Data("Old Copyright".utf8)))
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [written], scope: scope, outputDirectory: root)
            guard case .success(let cleared, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("PNG camera clear failed: \(scope), \(results)")
            }
            try verify(cleared)
            try requireDownloadedImageFields(cleared, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            let rematched = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: cleared,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            try verify(rematched)
            try requireDownloadedImageFields(rematched, profile: profile, hasWritten: true, hasLocation: true)
        }
        let disabled = MetadataProfile(author: "Ignored", email: "", website: "", copyrightOverride: "Ignored",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let retained = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: source.lastPathComponent, point: point, captureDate: date,
            profile: disabled, outputDirectory: root)
        try verify(retained)
        XCTAssertNotNil(try Data(contentsOf: retained).range(of: Data("Author\0Old Author".utf8)))
        XCTAssertNotNil(try Data(contentsOf: retained).range(of: Data("Copyright\0Old Copyright".utf8)))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testPNGCameraUnsafeUnknownChunksAndInvalidNativeEXIFRejectWithoutChangingSource() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45, longitude: 126, horizontalAccuracy: 8, source: .importedGPX)
        for (index, test) in [("caME", false, false), ("CaMe", false, false),
                              ("caMe", true, false), ("caMe", false, true)].enumerated() {
            let source = root.appendingPathComponent("unsafe-\(index).png")
            let original = try cameraPNG(at: source, extraType: test.0,
                duplicateEXIF: test.1, corruptCRC: test.2)
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                profile: disabledWrittenProfile, fallbackCaptureDates: [source: date],
                preferFallbackCaptureDates: [source], outputDirectory: root)
            if case .success = try XCTUnwrap(results.first).outcome {
                XCTFail("Unsafe PNG must not be published as a successful copy: \(test)")
            }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testPNGMalformedNativeEXIFCannotPassNoOpClear() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        for mode in ["bad-header", "outside-root"] {
            let source = root.appendingPathComponent("malformed-exif-\(mode).png")
            let fixture = try cameraPNG(at: source)
            var original = Data(fixture.prefix(8))
            for chunk in try auditPNGChunks(fixture) {
                if ["iTXt", "tEXt", "zTXt"].contains(chunk.type) {
                    let keyword = String(decoding: chunk.payload.prefix { $0 != 0 }, as: UTF8.self).lowercased()
                    // ImageIO may add a separate XMP or raw EXIF profile even
                    // when the fixture was generated without an XMP request.
                    if keyword == "xml:com.adobe.xmp" || keyword.hasPrefix("raw profile type ") {
                        continue
                    }
                }
                if chunk.type == "eXIf" {
                    // This native TIFF is the fixture's sole location source:
                    // IFD0 -> GPS IFD with N45/E126 before its header is damaged.
                    var tiff = Data([0x4d,0x4d,0,42,0,0,0,8,0,1,
                        0x88,0x25,0,4,0,0,0,1,0,0,0,26,0,0,0,0,
                        0,4,
                        0,1,0,2,0,0,0,2,0x4e,0,0,0,
                        0,2,0,5,0,0,0,3,0,0,0,80,
                        0,3,0,2,0,0,0,2,0x45,0,0,0,
                        0,4,0,5,0,0,0,3,0,0,0,104,0,0,0,0])
                    for word: UInt32 in [45,1,0,1,0,1,126,1,0,1,0,1] {
                        tiff.append(contentsOf: [UInt8(word >> 24), UInt8((word >> 16) & 255),
                            UInt8((word >> 8) & 255), UInt8(word & 255)])
                    }
                    if mode == "bad-header" {
                        tiff.replaceSubrange(2..<4, with: Data([0, 0]))
                    } else {
                        tiff.replaceSubrange(4..<8, with: Data([0xff, 0xff, 0xff, 0xf0]))
                    }
                    // The PNG remains valid at the chunk level; only its
                    // native TIFF header/directory is damaged.
                    original.append(auditPNGChunk("eXIf", tiff))
                } else { original.append(chunk.bytes) }
            }
            try original.write(to: source)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetStatus(image), .statusComplete, mode)
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
            var hasGPSTag = false
            if let metadata = CGImageSourceCopyMetadataAtIndex(image, 0, nil) {
                CGImageMetadataEnumerateTagsUsingBlock(metadata, nil,
                    [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { _, tag in
                    let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
                    let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
                    if name.hasPrefix("GPS"), namespace == kCGImageMetadataNamespaceExif as String
                        || namespace == "http://cipa.jp/exif/1.0/" { hasGPSTag = true }
                    return true
                }
            }
            guard (properties[kCGImagePropertyGPSDictionary as String] as? NSDictionary)?.count ?? 0 == 0,
                  !hasGPSTag else {
                XCTFail("A GPS alias remains visible, so this fixture cannot test a no-op clear: \(mode)")
                continue
            }
            let results = await PhotoMetadataService.shared.clearLocations(
                urls: [source], scope: .location, outputDirectory: root)
            if case .success = try XCTUnwrap(results.first).outcome {
                XCTFail("Damaged native EXIF must not pass a successful no-op clear: \(mode)")
            }
            XCTAssertEqual(try Data(contentsOf: source), original, mode)
        }
    }

    private func pngNativeFieldFixture(at url: URL, hiddenGPS: Bool,
                                       written: Bool, emptyWritten: Bool = false) throws -> Data {
        func number(_ value: UInt32, _ size: Int = 4) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded: value >> ((size - $0 - 1) * 8)) })
        }
        let rootCount = 1 + (hiddenGPS ? 1 : 0) + (written ? 2 : 0)
        var tiff = Data([0x4d,0x4d,0,42,0,0,0,8]) + Data(count: 2 + rootCount * 12 + 4)
        func append(_ bytes: Data) -> Int {
            if tiff.count % 2 != 0 { tiff.append(0) }
            let offset = tiff.count; tiff.append(bytes); return offset
        }
        func entry(_ tag: UInt32, _ type: UInt32, _ count: UInt32, _ payload: Data) -> Data {
            let slot = payload.count <= 4 ? payload + Data(count: 4 - payload.count)
                : number(UInt32(append(payload)))
            return number(tag, 2) + number(type, 2) + number(count) + slot
        }
        var fields: [(UInt32, Data)] = [(0xc51c, entry(0xc51c, 4, 1, number(123456789)))]
        if hiddenGPS {
            let offset = append(Data(count: 18))
            let gpsField = entry(0x8001, 7, 12, Data("HiddenGPSABC".utf8))
            tiff.replaceSubrange(offset..<offset + 18, with: number(1, 2) + gpsField + number(0))
            fields.append((0x8825, entry(0x8825, 4, 1, number(UInt32(offset)))))
        }
        if written {
            for (tag, text): (UInt32, String) in [(0x013b, "Camera Author"), (0x8298, "Camera Copyright")] {
                let payload = emptyWritten ? Data() : Data((text + "\0").utf8)
                fields.append((tag, entry(tag, 2, UInt32(payload.count), payload)))
            }
        }
        var table = number(UInt32(fields.count), 2)
        for field in fields.sorted(by: { $0.0 < $1.0 }) { table.append(field.1) }
        table.append(number(0)); tiff.replaceSubrange(8..<8 + table.count, with: table)
        let fixture = try cameraPNG(at: url)
        var original = Data(fixture.prefix(8))
        for chunk in try auditPNGChunks(fixture) {
            if chunk.type == "eXIf" { original.append(auditPNGChunk("eXIf", tiff)) }
            // Remove encoder aliases and readable text so that the native
            // directory's own fields determine whether a clear is required.
            else if !["iTXt", "tEXt", "zTXt"].contains(chunk.type) { original.append(chunk.bytes) }
        }
        try original.write(to: url)
        return original
    }

    private func pngNativeFields(at url: URL, gps: Bool = false) throws -> [Int: Data] {
        let tiff = try XCTUnwrap(auditPNGChunks(Data(contentsOf: url)).first { $0.type == "eXIf" }).payload
        let little = tiff[0] == 0x49
        func number(_ offset: Int, _ size: Int) throws -> Int {
            guard offset >= 0, size <= tiff.count - offset else { throw CocoaError(.fileReadCorruptFile) }
            return (0..<size).reduce(0) { $0 | (Int(tiff[offset + $1]) << ((little ? $1 : size - $1 - 1) * 8)) }
        }
        func fields(_ offset: Int) throws -> [Int: Data] {
            let count = try number(offset, 2)
            var values: [Int: Data] = [:]
            for index in 0..<count {
                let start = offset + 2 + index * 12
                let tag = try number(start, 2), type = try number(start + 2, 2), count = try number(start + 4, 4)
                let unit: Int
                switch type { case 1, 2, 6, 7: unit = 1; case 3, 8: unit = 2;
                    case 4, 9, 11, 13: unit = 4; case 5, 10, 12: unit = 8;
                    default: throw CocoaError(.fileReadCorruptFile) }
                let length = unit * count, position = length <= 4 ? start + 8 : try number(start + 8, 4)
                guard position <= tiff.count - length else { throw CocoaError(.fileReadCorruptFile) }
                values[tag] = tiff.subdata(in: position..<position + length)
            }
            return values
        }
        let rootOffset = try number(4, 4), root = try fields(rootOffset)
        if !gps { return root }
        guard root[0x8825] != nil else { return [:] }
        let count = try number(rootOffset, 2)
        let pointer = try XCTUnwrap((0..<count).map { rootOffset + 2 + $0 * 12 }
            .first { (try? number($0, 2)) == 0x8825 })
        return try fields(number(pointer + 8, 4))
    }

    func testPNGNativeHiddenGPSIsClearedAndUnrequestedWrittenFieldsSurvive() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("native-hidden-gps.png")
        let original = try pngNativeFieldFixture(at: source, hiddenGPS: true, written: true)
        let originalRoot = try pngNativeFields(at: source)
        let originalOpaque = try auditPNGChunks(original).filter { $0.type == "caMe" }.map(\.bytes)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        XCTAssertEqual((properties[kCGImagePropertyGPSDictionary as String] as? NSDictionary)?.count ?? 0, 0,
            "This fixture's valid native GPS directory is hidden from ImageIO")
        XCTAssertEqual(try pngNativeFields(at: source, gps: true)[0x8001], Data("HiddenGPSABC".utf8))
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                XCTFail("Valid native PNG fields must remain clearable: \(scope), \(results)"); continue
            }
            let fields = try pngNativeFields(at: output)
            if scope.removesLocation {
                XCTAssertNil(fields[0x8825], "Every native GPS directory must be removed: \(scope)")
                XCTAssertEqual(results.first?.clearSummary?.hadLocation, true,
                    "A hidden native GPS group is present information, not a no-op")
            } else {
                XCTAssertEqual(try pngNativeFields(at: output, gps: true)[0x8001], Data("HiddenGPSABC".utf8))
            }
            for tag in [0x013b, 0x8298] {
                if scope.removesWrittenInformation { XCTAssertNil(fields[tag], "\(scope), \(tag)") }
                else { XCTAssertEqual(fields[tag], originalRoot[tag], "Unrequested written fields stay exact") }
            }
            XCTAssertEqual(fields[0xc51c], originalRoot[0xc51c])
            XCTAssertEqual(try auditPNGChunks(Data(contentsOf: output)).filter { $0.type == "caMe" }.map(\.bytes), originalOpaque)
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: output)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testPNGEmptyNativeWrittenFieldsCannotPassNoOpClear() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("native-empty-written.png")
        let original = try pngNativeFieldFixture(at: source, hiddenGPS: false, written: true, emptyWritten: true)
        let before = try pngNativeFields(at: source)
        XCTAssertNotNil(before[0x013b]); XCTAssertNotNil(before[0x8298])
        for scope: PhotoMetadataClearScope in [.writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                XCTFail("Present native fields must be safely removed: \(results)"); continue
            }
            let fields = try pngNativeFields(at: output)
            XCTAssertNil(fields[0x013b]); XCTAssertNil(fields[0x8298])
            XCTAssertEqual(fields[0xc51c], before[0xc51c])
            XCTAssertEqual(results.first?.clearSummary?.hadWrittenInformation, true)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
        let locationOnly = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: .location, outputDirectory: root)
        guard case .success(let unchanged, _) = try XCTUnwrap(locationOnly.first).outcome else {
            return XCTFail("Unrequested empty written tags must not prevent a GPS no-op")
        }
        XCTAssertEqual(try Data(contentsOf: unchanged), original)
    }

    func testPNGNativeUnmanagedOnlyExifClearRemainsBytePreservingNoOp() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("native-unmanaged.png")
        let original = try pngNativeFieldFixture(at: source, hiddenGPS: false, written: false)
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                XCTFail("An unmanaged-only PNG must permit a byte-preserving no-op"); continue
            }
            XCTAssertEqual(try Data(contentsOf: output), original)
            XCTAssertEqual(results.first?.clearSummary?.hadLocation, false)
            XCTAssertEqual(results.first?.clearSummary?.hadWrittenInformation, false)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testPNGScreenshotCommentWriteClearAndUndoPreservePixelsAndOtherMetadata() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = root.appendingPathComponent("screenshot.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 12,
            bitsPerComponent: 16, bytesPerRow: 64,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
        context.setFillColor(CGColor(red: 0.2345, green: 0.5678, blue: 0.7891, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(fixture as CFURL,
            UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Screenshot"],
            kCGImagePropertyOrientation: 1
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var fixtures = [fixture]
        // Optional local original for diagnosis; never bundle a user's photo.
        if let path = ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] {
            fixtures.append(URL(fileURLWithPath: path))
        }
        func image(_ url: URL) throws -> CGImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
        func pixels(_ url: URL) throws -> Data {
            let image = try image(url)
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 16, bytesPerRow: image.width * 8,
                space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
        }
        func signatures(_ url: URL) throws -> [String: String] {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
            return try Dictionary(uniqueKeysWithValues: ((CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]) ?? []).map {
                (String(describing: CGImageMetadataTagCopyNamespace($0)) + String(describing: CGImageMetadataTagCopyName($0)),
                 try XCTUnwrap(PNGEmbeddedXMPPolicy.semanticSignature(of: $0)))
            })
        }
        for (index, original) in fixtures.enumerated() {
            let source = root.appendingPathComponent("working-\(index).png")
            try FileManager.default.copyItem(at: original, to: source)
            let baseline = try Data(contentsOf: source)
            let baselinePixels = try pixels(source)
            let baselineMetadata = try signatures(source)
            let originalImage = try image(source)
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let point = LocationPoint(timestamp: date, latitude: 45.69856, longitude: 126.58832,
                altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
            let profile = MetadataProfile(author: "Screenshot Author", email: "author@example.invalid",
                website: "https://example.invalid", copyrightOverride: "Screenshot Copyright",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let history = PhotoEditUndoHistory()
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source],
                fileReplacementURLs: [source], outputDirectory: root)
            let match = try XCTUnwrap(results.first)
            guard case .success(let output?, _, _, _, true, _) = match.outcome else {
                return XCTFail("Screenshot \(index) write failed: \(match.outcome)")
            }
            let outputSource = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(outputSource, 0, nil))
            if ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] != nil {
                // A regression input may be read-only. Keep diagnostic output
                // in the test result, never beside the original image.
                let diagnostic = XCTAttachment(contentsOfFile: output)
                diagnostic.name = "PNG roundtrip \(index)"
                diagnostic.lifetime = .keepAlways
                add(diagnostic)
            }
            for (path, expected) in [
                ("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)
            ] {
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?, expected)
            }
            for file in [output] {
                XCTAssertEqual(try image(file).bitsPerComponent, originalImage.bitsPerComponent)
                XCTAssertEqual(try pixels(file), baselinePixels)
                let actual = try signatures(file)
                for (key, value) in baselineMetadata { XCTAssertEqual(actual[key], value, key) }
            }
            let matchUndo = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                expectedFingerprint: match.sourceFingerprint, undoBatch: matchUndo)
            history.register(matchUndo)
            let matchedBytes = try Data(contentsOf: source)
            let cleared = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: .all,
                fileReplacementURLs: [source], outputDirectory: root)
            let clear = try XCTUnwrap(cleared.first)
            guard case .success(let clean, _) = clear.outcome else {
                return XCTFail("Screenshot clear failed: \(clear.outcome)")
            }
            let summary = try XCTUnwrap(clear.clearSummary)
            XCTAssertTrue(summary.hadLocation)
            XCTAssertTrue(summary.hadWrittenInformation)
            let afterClear = try PhotoMetadataClearSummary.inspect(at: clean, scope: .all)
            XCTAssertFalse(afterClear.hadLocation)
            XCTAssertFalse(afterClear.hadWrittenInformation)
            XCTAssertEqual(try pixels(clean), baselinePixels)
            let cleanMetadata = try signatures(clean)
            for (key, value) in baselineMetadata { XCTAssertEqual(cleanMetadata[key], value, key) }
            let clearUndo = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: clean,
                expectedFingerprint: clear.sourceFingerprint, undoBatch: clearUndo)
            history.register(clearUndo)
            let undoClear = await history.undo()
            XCTAssertEqual(undoClear.restoredCount, 1, "\(undoClear.errors)")
            XCTAssertEqual(try Data(contentsOf: source), matchedBytes)
            let undoMatch = await history.undo()
            XCTAssertEqual(undoMatch.restoredCount, 1, "\(undoMatch.errors)")
            XCTAssertEqual(try Data(contentsOf: source), baseline)
            XCTAssertEqual(try Data(contentsOf: original), baseline)
        }
    }

    func testAssetReplacementRequiresFullAccessToPreserveAllAlbumMemberships() throws {
        XCTAssertNoThrow(try PhotoLibraryAssetReplacement.requireFullLibraryAccess(.authorized))
        for status: PHAuthorizationStatus in [.limited, .denied, .restricted, .notDetermined] {
            XCTAssertThrowsError(try PhotoLibraryAssetReplacement.requireFullLibraryAccess(status))
        }
    }

    #if os(iOS)
    @MainActor
    func testPNGReplacementPreservesFormatAlbumsAndContinuousUndo() async throws {
        try await exerciseOriginalFormatReplacement(type: .png)
    }

    @MainActor
    func testCancellingAppReplacementNoticeKeepsOriginalAndCreatesNoCopy() async throws {
        try await exerciseOriginalFormatReplacement(type: .png, rejectAppNotice: true)
    }

    @MainActor
    func testTIFFReplacementPreservesFormatAlbumsAndContinuousUndo() async throws {
        try await exerciseOriginalFormatReplacement(type: .tiff)
    }

    @MainActor
    func testDecliningOriginalFormatReplacementKeepsOriginalAndCreatesNoCopy() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_EXPECT_REPLACEMENT_CANCEL"] == "1" else {
            throw XCTSkip("Requires rejecting the native deletion prompt")
        }
        try await exerciseOriginalFormatReplacement(type: .png, expectCancellation: true)
    }

    @MainActor
    private func exerciseOriginalFormatReplacement(type: UTType, expectCancellation: Bool = false, rejectAppNotice: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos authorization required") }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("replacement-original.\(type.preferredFilenameExtension!)")
        if type == .png, let path = ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: source)
        } else { try syntheticJPEG(at: source, type: type, includesAuthor: false, includesXMP: false) }
        let originalBytes = try Data(contentsOf: source)
        let owned = ReplacementTestAssets()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let originalLocation = CLLocation(latitude: 10, longitude: 20)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)!
            request.creationDate = date; request.location = originalLocation; request.isFavorite = true
            let placeholder = request.placeholderForCreatedAsset!
            owned.identifiers.append(placeholder.localIdentifier)
            let neighbors = (0..<2).map { _ in
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)!.placeholderForCreatedAsset!
            }
            owned.neighborIdentifiers = neighbors.map(\.localIdentifier)
            owned.identifiers.append(contentsOf: owned.neighborIdentifiers)
            for index in 0..<2 {
                let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "ShutterMap Replacement Test \(index) \(UUID())")
                album.addAssets((index == 0 ? [neighbors[0], placeholder, neighbors[1]] : [placeholder, neighbors[1], neighbors[0]]) as NSArray)
                owned.albumIdentifiers.append(album.placeholderForCreatedAssetCollection.localIdentifier)
            }
        }
        addTeardownBlock {
            let photos = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
            let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                if photos.count > 0 { PHAssetChangeRequest.deleteAssets(photos) }
                if albums.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albums) }
            }
        }
        let originalID = try XCTUnwrap(owned.identifiers.first)
        var currentID = originalID
        func asset(_ identifier: String) throws -> PHAsset {
            try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject)
        }
        let originalName = try XCTUnwrap(PHAssetResource.assetResources(for: asset(originalID)).first { $0.type == .photo }).originalFilename
        func readCurrent(_ id: String) async throws -> URL {
            let input = try await PhotoLibrarySaver.contentEditingInput(for: asset(id))
            return try XCTUnwrap(input.fullSizeImageURL)
        }
        func assertAttributes(_ id: String) throws {
            let value = try asset(id)
            XCTAssertEqual(value.creationDate, date); XCTAssertTrue(value.isFavorite)
            XCTAssertEqual(PHAssetResource.assetResources(for: value).first { $0.type == .photo }?.originalFilename, originalName)
            for (index, albumID) in owned.albumIdentifiers.enumerated() {
                let album = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject)
                let contents = PHAsset.fetchAssets(in: album, options: nil)
                let actual = (0..<contents.count).map { contents.object(at: $0).localIdentifier }
                let expected = index == 0 ? [owned.neighborIdentifiers[0], id, owned.neighborIdentifiers[1]]
                    : [id, owned.neighborIdentifiers[1], owned.neighborIdentifiers[0]]
                XCTAssertEqual(actual, expected, "Album membership and custom order must survive replacement and undo")
            }
        }
        let point = LocationPoint(timestamp: date, latitude: 45.69856, longitude: 126.58832,
            altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
        let profile = MetadataProfile(author: "测试作者", email: "test@example.invalid",
            website: "https://example.invalid", copyrightOverride: "© 2026 测试作者",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        func preparedMatch(_ id: String) async throws -> (PhotoLibraryReplacement, Data) {
            let input = try await readCurrent(id)
            let cache = root.appendingPathComponent("cache-\(UUID()).\(type.preferredFilenameExtension!)")
            try FileManager.default.copyItem(at: input, to: cache)
            let results = await PhotoMetadataService.shared.process(urls: [cache], points: [point], profile: profile,
                fallbackCaptureDates: [cache: date], preferFallbackCaptureDates: [cache], outputDirectory: root)
            let result = try XCTUnwrap(results.first)
            guard case .success(let file?, _, _, _, true, _) = result.outcome else {
                throw NSError(domain: "ReplacementTest", code: 1)
            }
            return (.init(resultID: result.id, assetIdentifier: id, taggedURL: file, point: point,
                mediaKind: .photo, expectedModificationDate: try asset(id).modificationDate, metadataProfile: profile), try Data(contentsOf: file))
        }
        func verifyFile(_ id: String, hasInformation: Bool, bytes: Data? = nil) async throws {
            let url = try await readCurrent(id)
            if let bytes { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(image) as String?, type.identifier)
            let tags = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            for (path, expected) in [("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
                let value = CGImageMetadataCopyStringValueWithPath(tags, nil, path as CFString) as String?
                if hasInformation { XCTAssertEqual(value, expected) }
                else { XCTAssertTrue(value == nil || value == "") }
            }
            try assertAttributes(id)
        }
        let history = PhotoEditUndoHistory()
        let (first, firstBytes) = try await preparedMatch(currentID)
        // A stale request must fail before a new asset is created or deleted.
        let stale = PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: currentID, taggedURL: first.taggedURL,
            point: point, mediaKind: .photo, expectedModificationDate: Date(timeIntervalSince1970: 1))
        let staleUndo = PhotoEditUndoBatch()
        let rejected = await PhotoLibrarySaver.replaceCurrentVersions([stale], undoBatch: staleUndo,
            beforeReplacement: { XCTFail("A stale asset must fail before asking for confirmation") })
        guard case .failure = rejected[stale.resultID] else { return XCTFail("Stale replacement must be rejected") }
        XCTAssertFalse(staleUndo.hasChanges); XCTAssertNotNil(try asset(currentID))
        let beforeCount = PHAsset.fetchAssets(with: .image, options: nil).count
        let update = PhotoEditUndoBatch()
        var noticeCount = 0
        let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([first], undoBatch: update,
            beforeReplacement: {
                noticeCount += 1
                XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, beforeCount)
                XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [originalID], options: nil).count, 1)
                XCTAssertFalse(update.hasChanges, "No replacement may commit before confirmation")
                if rejectAppNotice { throw CancellationError() }
            })
        XCTAssertEqual(noticeCount, 1)
        if expectCancellation || rejectAppNotice {
            guard case .failure = outcomes[first.resultID] else { return XCTFail("Declined replacement must fail") }
            XCTAssertFalse(update.hasChanges)
            XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, beforeCount)
            let unchangedURL = try await readCurrent(originalID)
            XCTAssertEqual(try Data(contentsOf: unchangedURL), originalBytes)
            try assertAttributes(originalID)
            return
        }
        if let id = update.replacementIdentifiers[currentID] { currentID = id; owned.identifiers.append(id) }
        if currentID != originalID {
            try await verifyFile(currentID, hasInformation: true, bytes: firstBytes)
            let observed = try asset(currentID)
            print("REPLACEMENT_READBACK", observed.modificationDate as Any, observed.creationDate as Any,
                observed.isFavorite, observed.isHidden, observed.location as Any,
                PhotoLibraryAssetReplacement.State.albums(observed).map(\.localIdentifier))
        }
        guard case .success = outcomes[first.resultID] else { return XCTFail("Replacement failed: \(outcomes)") }
        XCTAssertNotEqual(currentID, originalID)
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [originalID], options: nil).count, 0)
        XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, beforeCount)
        history.register(update)
        try await verifyFile(currentID, hasInformation: true, bytes: firstBytes)
        // Export Copy must leave the current original alive. Its undo deletes
        // only the exported asset, independent of the replacement history.
        let exportUndo = PhotoEditUndoBatch()
        let exported = try await PhotoLibrarySaver.save(try XCTUnwrap(first.taggedURL), mediaKind: .photo,
            point: point, undoBatch: exportUndo)
        owned.identifiers.append(exported); history.register(exportUndo)
        XCTAssertNotNil(try asset(currentID))
        XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, beforeCount + 1)
        let exportedURL = try await readCurrent(exported)
        XCTAssertEqual(try Data(contentsOf: exportedURL), firstBytes)
        let exportReport = await history.undo()
        XCTAssertEqual(exportReport.restoredCount, 1, "\(exportReport.errors)")
        XCTAssertNotNil(try asset(currentID))
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [exported], options: nil).count, 0)
        let clear = PhotoEditUndoBatch()
        let clearOutcome = await PhotoLibrarySaver.clearInformation(assetIdentifier: currentID, scope: .all,
            expectedModificationDate: try asset(currentID).modificationDate, undoBatch: clear)
        if let id = clear.replacementIdentifiers[currentID] { currentID = id; owned.identifiers.append(id) }
        guard case .success = clearOutcome else { return XCTFail("Clear failed: \(clearOutcome)") }
        history.register(clear)
        try await verifyFile(currentID, hasInformation: false)
        XCTAssertNil(try asset(currentID).location)
        let (second, _) = try await preparedMatch(currentID)
        let updateAgain = PhotoEditUndoBatch()
        let secondOutcomes = await PhotoLibrarySaver.replaceCurrentVersions([second], undoBatch: updateAgain)
        if let id = updateAgain.replacementIdentifiers[currentID] { currentID = id; owned.identifiers.append(id) }
        guard case .success = secondOutcomes[second.resultID] else { return XCTFail("Second update failed: \(secondOutcomes)") }
        history.register(updateAgain)
        try await verifyFile(currentID, hasInformation: true)
        for expectedInformation in [false, true, false] {
            let report = await history.undo()
            if let id = report.libraryIdentifierChanges[currentID] { currentID = id; owned.identifiers.append(id) }
            XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
            try await verifyFile(currentID, hasInformation: expectedInformation)
        }
        XCTAssertFalse(history.hasChanges)
        let restoredURL = try await readCurrent(currentID)
        XCTAssertEqual(try Data(contentsOf: restoredURL), originalBytes)
        XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset(currentID).location, originalLocation))
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
        print("SAME_FORMAT_REPLACEMENT_VERIFIED", type.identifier, "replacement, copy isolation, album, date, favorite, repeated edits and undo")
    }

    func testPNGAndTIFFExportToPhotosKeepsOriginalFormatAndWrittenFields() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos authorization required") }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.png, .tiff] {
            let source = root.appendingPathComponent("new-copy.\(type.preferredFilenameExtension!)")
            if type == .png,
               let path = ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: source)
            } else {
                try syntheticJPEG(at: source, type: type, includesAuthor: false, includesXMP: false)
            }
            let originalBytes = try Data(contentsOf: source)
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let point = LocationPoint(timestamp: date, latitude: 45.69856, longitude: 126.58832,
                altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
            let profile = MetadataProfile(author: "测试作者", email: "test@example.invalid",
                website: "https://example.invalid", copyrightOverride: "© 2026 测试作者",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source], outputDirectory: root)
            guard case .success(let tagged?, _, _, _, true, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("Original-format write failed: \(results)")
            }
            let copyID = try await PhotoLibrarySaver.save(tagged, mediaKind: .photo, point: point)
            addTeardownBlock {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: nil)
                if assets.count > 0 {
                    try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
                }
            }
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: nil).firstObject)
            let input = try await PhotoLibrarySaver.contentEditingInput(for: asset)
            let storedURL = try XCTUnwrap(input.fullSizeImageURL)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(storedURL as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(image) as String?, type.identifier,
                "A new Photos copy must keep its PNG/TIFF format")
            XCTAssertEqual(try Data(contentsOf: storedURL), try Data(contentsOf: tagged),
                "Photos must keep the complete tagged file, without converting it")
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            for (path, expected) in [
                ("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?, expected)
            }
            XCTAssertEqual(try XCTUnwrap(asset.location).coordinate.latitude, point.latitude, accuracy: 0.000001)
            XCTAssertEqual(try XCTUnwrap(asset.location).coordinate.longitude, point.longitude, accuracy: 0.000001)
            XCTAssertEqual(try Data(contentsOf: source), originalBytes)
            print("ORIGINAL_FORMAT_PHOTOS_COPY", type.identifier, "format, bytes, four fields, GPS and source verified")
        }
    }

    func testPhotoLibraryMatchThenClearAllUsesActualWrittenFieldsAndUndoHistory() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos authorization required") }
        let root = try temporaryRoot()
        for type: UTType in [.jpeg, .heic] {
            let source = root.appendingPathComponent("match-clear.\(type.preferredFilenameExtension!)")
            // Native rendered edits require upright pixels. Rotated, lossless
            // replacements are covered separately with identifier remapping.
            try syntheticJPEG(at: source, type: type, includesAuthor: false, includesXMP: false, orientation: 1)
            if type == .png,
               let path = ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] {
                try FileManager.default.removeItem(at: source)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: source)
            }
            let holder = UndoTestAssetIdentifier()
            try await PHPhotoLibrary.shared().performChanges {
                holder.value = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)?
                    .placeholderForCreatedAsset?.localIdentifier
            }
            let id = try XCTUnwrap(holder.value)
            let owned = ReplacementTestAssets()
            owned.identifiers.append(id)
            addTeardownBlock {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            }
            func asset() throws -> PHAsset {
                try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
            }
            let original = try asset()
            let input = try await PhotoLibrarySaver.contentEditingInput(for: original)
            let originalURL = try XCTUnwrap(input.fullSizeImageURL)
            let originalBytes = try Data(contentsOf: originalURL)
            let date = try XCTUnwrap(original.creationDate)
            let point = LocationPoint(timestamp: date, latitude: 45.69856, longitude: 126.58832,
                altitude: 10, horizontalAccuracy: 5, source: .importedGPX)
            let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
                website: "https://example.invalid", copyrightOverride: "Test Copyright",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let matches = await PhotoMetadataService.shared.process(urls: [originalURL], points: [point], profile: profile,
                fallbackCaptureDates: [originalURL: date], preferFallbackCaptureDates: [originalURL], outputDirectory: root)
            let match = try XCTUnwrap(matches.first)
            guard case .success(let matched?, _, _, _, true, _) = match.outcome else {
                return XCTFail("Match failed: \(match.outcome)")
            }
            XCTAssertTrue(try PhotoMetadataClearSummary.inspect(at: matched, scope: .all).hadWrittenInformation)
            if type == .png,
               ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] != nil {
                let exportUndo = PhotoEditUndoBatch()
                let copyID = try await PhotoLibrarySaver.save(matched, mediaKind: .photo,
                    point: point, undoBatch: exportUndo)
                addTeardownBlock {
                    let copies = PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: nil)
                    if copies.count > 0 {
                        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(copies) }
                    }
                }
                let copy = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: nil).firstObject)
                let copiedInput = try await PhotoLibrarySaver.contentEditingInput(for: copy)
                let copiedURL = try XCTUnwrap(copiedInput.fullSizeImageURL)
                XCTAssertEqual(try Data(contentsOf: copiedURL), try Data(contentsOf: matched),
                    "Exporting the PNG to Photos must retain every byte and all written fields")
                XCTAssertTrue(try PhotoMetadataClearSummary.inspect(at: copiedURL, scope: .all).hadWrittenInformation)
                let exportReport = await exportUndo.undo()
                XCTAssertEqual(exportReport.restoredCount, 1, "\(exportReport.errors)")
                XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: nil).count, 0)
            }
            let history = PhotoEditUndoHistory()
            let matchUndo = PhotoEditUndoBatch()
            let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([
                PhotoLibraryReplacement(resultID: match.id, assetIdentifier: id, taggedURL: matched,
                    point: point, mediaKind: .photo, expectedModificationDate: original.modificationDate)
            ], undoBatch: matchUndo)
            owned.identifiers.append(contentsOf: matchUndo.replacementIdentifiers.values)
            XCTAssertTrue(matchUndo.replacementIdentifiers.isEmpty,
                "Upright JPEG/HEIC must update directly without deleting the original")
            if ProcessInfo.processInfo.environment["SHUTTERMAP_PNG_REGRESSION_FILE"] != nil {
                print("PNG regression PhotoKit: source=\(type.identifier), renderedTypes=\(PHContentEditingOutput(contentEditingInput: input).supportedRenderedContentTypes), outcome=\(String(describing: outcomes[match.id]))")
            }
            guard case .success = outcomes[match.id] else {
                return XCTFail("All four written fields must update the same Photos asset for \(type): \(outcomes)")
            }
            let wroteInformation = true
            history.register(matchUndo)
            let updated = try asset()
            let currentInput = try await PhotoLibrarySaver.contentEditingInput(for: updated)
            let currentURL = try XCTUnwrap(currentInput.fullSizeImageURL)
            XCTAssertEqual(try PhotoMetadataClearSummary.inspect(at: currentURL, scope: .all).hadWrittenInformation, wroteInformation)
            func assertWrittenFields(_ url: URL) throws {
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                let tags = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
                for (path, expected) in [("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(tags, nil, path as CFString) as String?, expected,
                                   "\(type) \(path) must be present in the actual Photos current version")
                }
            }
            try assertWrittenFields(currentURL)
            XCTAssertEqual(updated.localIdentifier, original.localIdentifier)
            XCTAssertEqual(updated.creationDate, original.creationDate)
            let originalImage = try XCTUnwrap(CGImageSourceCreateWithURL(originalURL as CFURL, nil))
            let originalProperties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(originalImage, 0, nil) as? [CFString: Any])
            let orientation = (originalProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let originalWidth = try XCTUnwrap((originalProperties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
            let originalHeight = try XCTUnwrap((originalProperties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
            XCTAssertEqual(updated.pixelWidth, (5...8).contains(orientation) ? originalHeight : originalWidth)
            XCTAssertEqual(updated.pixelHeight, (5...8).contains(orientation) ? originalWidth : originalHeight)
            let preservedOriginal = try await PhotoLibrarySaver.contentEditingInput(for: updated, handlesAdjustments: true)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(preservedOriginal.fullSizeImageURL)), originalBytes,
                           "A rendered edit must retain the original asset bytes")
            XCTAssertEqual(try XCTUnwrap(updated.location).coordinate.latitude, point.latitude, accuracy: 0.00001)
            print("LIBRARY_RENDER_READBACK", type, updated.mediaSubtypes.rawValue, updated.canPerform(.content),
                  PhotoLibraryOriginalImageSafetyPolicy.usesLocationOnly(forOriginalImageAt: currentURL),
                  CGImageSourceCreateWithURL(currentURL as CFURL, nil).map { CGImageSourceGetCount($0) } as Any)
            let clearUndo = PhotoEditUndoBatch()
            let cleared = await PhotoLibrarySaver.clearInformation(assetIdentifier: id, scope: .all,
                expectedModificationDate: updated.modificationDate, undoBatch: clearUndo)
            guard case .success(let summary) = cleared else { return XCTFail("Clear after matching failed: \(cleared)") }
            history.register(clearUndo)
            XCTAssertTrue(summary.hadLocation)
            XCTAssertEqual(summary.hadWrittenInformation, wroteInformation)
            XCTAssertNil(try asset().location)
            let clearedInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
            XCTAssertFalse(try PhotoMetadataClearSummary.inspect(at: XCTUnwrap(clearedInput.fullSizeImageURL), scope: .all).hadWrittenInformation)
            let clearReport = await history.undo()
            XCTAssertEqual(clearReport.restoredCount, 1, "\(clearReport.errors)")
            XCTAssertEqual(try XCTUnwrap(asset().location).coordinate.latitude, point.latitude, accuracy: 0.00001)
            let undoClearInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
            try assertWrittenFields(try XCTUnwrap(undoClearInput.fullSizeImageURL))
            let matchReport = await history.undo()
            XCTAssertEqual(matchReport.restoredCount, 1, "\(matchReport.errors)")
            let restoredInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restoredInput.fullSizeImageURL)), originalBytes)
            XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, original.location))
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    }

    func testPhotoLibraryClearAllWithoutWrittenInformationClearsLocationAndUndoesWithoutRendering() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos authorization required") }
        let root = try temporaryRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.png, .jpeg, .heic] {
            let source = root.appendingPathComponent("no-author.\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: source, type: type, includesAuthor: false)
            let holder = UndoTestAssetIdentifier()
            try await PHPhotoLibrary.shared().performChanges {
                holder.value = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)?
                    .placeholderForCreatedAsset?.localIdentifier
            }
            let id = try XCTUnwrap(holder.value)
            addTeardownBlock {
                let identifiers = Set([id, holder.value].compactMap { $0 })
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            }
            func asset() throws -> PHAsset {
                let currentIdentifier = try XCTUnwrap(holder.value)
                return try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [currentIdentifier], options: nil).firstObject)
            }
            let baseline = try asset()
            let location = try XCTUnwrap(baseline.location)
            let input = try await PhotoLibrarySaver.contentEditingInput(for: baseline)
            let baselineBytes = try Data(contentsOf: XCTUnwrap(input.fullSizeImageURL))
            let baselineURL = root.appendingPathComponent("baseline.\(type.preferredFilenameExtension!)")
            try baselineBytes.write(to: baselineURL)
            let rejected = await PhotoLibrarySaver.clearInformation(assetIdentifier: id, scope: .all,
                expectedModificationDate: try XCTUnwrap(baseline.modificationDate).addingTimeInterval(-60),
                undoBatch: PhotoEditUndoBatch())
            guard case .failure = rejected else { return XCTFail("A stale clear must not change the asset") }
            XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, location))
            for (scope, includesSelectedVersion): (PhotoMetadataClearScope, Bool) in [(.all, true), (.all, false), (.writtenInformation, true), (.location, true)] {
                let batch = PhotoEditUndoBatch()
                let selectedIdentifier = try XCTUnwrap(holder.value)
                let result = await PhotoLibrarySaver.clearInformation(assetIdentifier: selectedIdentifier, scope: scope,
                    expectedModificationDate: includesSelectedVersion ? try asset().modificationDate : nil, undoBatch: batch)
                holder.value = batch.replacementIdentifiers[selectedIdentifier] ?? selectedIdentifier
                if !includesSelectedVersion {
                    guard case .failure(let message) = result else {
                        return XCTFail("An unknown selected version must not authorize a clear")
                    }
                    XCTAssertEqual(message, PhotoLibraryContentVersionPolicy.ValidationError.unavailable.localizedDescription)
                    XCTAssertFalse(batch.hasChanges)
                    XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, location))
                    let unchangedInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
                    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(unchangedInput.fullSizeImageURL)), baselineBytes)
                    continue
                }
                guard case .success(let summary) = result else {
                    XCTFail("\(type.identifier) \(scope) with no written information: \(result)"); continue
                }
                XCTAssertEqual(summary.scope, scope)
                XCTAssertTrue(summary.hadLocation)
                XCTAssertFalse(summary.hadWrittenInformation)
                let current = try asset()
                if scope.removesLocation { XCTAssertNil(current.location) }
                else { XCTAssertTrue(PhotoEditUndoBatch.sameLocation(current.location, location)) }
                let currentInput = try await PhotoLibrarySaver.contentEditingInput(for: current)
                let currentURL = try XCTUnwrap(currentInput.fullSizeImageURL)
                if scope.removesLocation {
                    // This fixture has embedded GPS. Clearing must remove it as
                    // well as Photos' location without altering the image planes.
                    XCTAssertFalse(try PhotoMetadataClearSummary.inspect(at: currentURL, scope: .location).hadLocation)
                    XCTAssertNoThrow(try PhotoLibraryImagePreservation.verify(sourceURL: baselineURL, outputURL: currentURL))
                } else {
                    XCTAssertEqual(try Data(contentsOf: currentURL), baselineBytes,
                                   "Absent written fields must not require or create a rendered edit")
                }
                let report = await batch.undo()
                XCTAssertEqual(report.restoredCount, scope.removesLocation ? 1 : 0, "\(report.errors)")
                XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
                let clearedIdentifier = try XCTUnwrap(holder.value)
                holder.value = report.libraryIdentifierChanges[clearedIdentifier]
                    ?? report.libraryIdentifierChanges[selectedIdentifier] ?? clearedIdentifier
                XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, location))
                let restoredInput = try await PhotoLibrarySaver.contentEditingInput(for: asset())
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restoredInput.fullSizeImageURL)), baselineBytes,
                               "Undo must restore the complete original file, including its GPS")
            }
        }
    }

    func testPhotoLibraryClearInformationPreservesLocationAndSupportsUndo() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw XCTSkip("Photos authorization required") }
        let root = try temporaryRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for type: UTType in [.jpeg, .heic] {
            let source = root.appendingPathComponent("clear-information.\(type.preferredFilenameExtension!)")
            try informationFixture(at: source, type: type)
            let holder = UndoTestAssetIdentifier()
            try await PHPhotoLibrary.shared().performChanges {
                holder.value = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)?
                    .placeholderForCreatedAsset?.localIdentifier
            }
            let id = try XCTUnwrap(holder.value)
            addTeardownBlock {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            }
            func asset() throws -> PHAsset {
                try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
            }
            let baseline = try asset()
            let baselineInput = try await PhotoLibrarySaver.contentEditingInput(for: baseline)
            let baselineBytes = try Data(contentsOf: XCTUnwrap(baselineInput.fullSizeImageURL))
            for scope: PhotoMetadataClearScope in [.writtenInformation, .all] {
                let batch = PhotoEditUndoBatch()
                let result = await PhotoLibrarySaver.clearInformation(assetIdentifier: id, scope: scope,
                    expectedModificationDate: try asset().modificationDate, undoBatch: batch)
                guard case .success = result else { return XCTFail("Library clear failed for \(type), \(scope): \(result)") }
                let current = try asset()
                if scope.removesLocation { XCTAssertNil(current.location) }
                else { XCTAssertTrue(PhotoEditUndoBatch.sameLocation(current.location, baseline.location)) }
                let input = try await PhotoLibrarySaver.contentEditingInput(for: current)
                try assertClearedInformation(XCTUnwrap(input.fullSizeImageURL), scope: scope)
                let report = await batch.undo()
                XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
                let restored = try await PhotoLibrarySaver.contentEditingInput(for: asset())
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.fullSizeImageURL)), baselineBytes)
                XCTAssertTrue(PhotoEditUndoBatch.sameLocation(try asset().location, baseline.location))
            }
        }
    }
    #endif
}

extension MediaAuditRegressionTests {
    func testLibraryVideoResourceSelectionUsesCurrentVideoOnly() {
        XCTAssertEqual(PhotoLibraryVideoCopyLoader.preferredResourceIndex(types: [.video, .fullSizeVideo]), 1)
        XCTAssertEqual(PhotoLibraryVideoCopyLoader.preferredResourceIndex(types: [.pairedVideo, .video]), 1)
        XCTAssertNil(PhotoLibraryVideoCopyLoader.preferredResourceIndex(types: [.pairedVideo, .adjustmentBaseVideo]))
        let item = PhotoTaggerDefaultOutputItem(mediaKind: .video,
            source: .applePhotos(copyUnavailableWithoutReselection: false))
        XCTAssertEqual(Set(PhotoTaggerOutputGroupPolicy.availableModes(for: [item])), Set([.copy, .replace]))
    }

    func testLibraryVideoStreamingFailureAndRetryPublishOnlyCompleteFile() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("video.mov")
        do {
            try await PhotoLibraryResourceFileTransfer.write(to: destination) { chunk, done in
                chunk(Data([1, 2, 3]))
                done(CocoaError(.fileReadUnknown))
                return {}
            }
            XCTFail("A failed transfer must not publish its partial bytes")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        try await PhotoLibraryResourceFileTransfer.write(to: destination) { chunk, done in
            chunk(Data([4, 5])); chunk(Data([6, 7])); done(nil)
            return {}
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data([4, 5, 6, 7]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["video.mov"])
    }

    func testLibraryVideoCancellationDiscardsStageAndIgnoresLateCallbacks() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("video.mov")
        let started = expectation(description: "resource request started")
        let cancelled = expectation(description: "resource request cancelled")
        let callbacks = DeferredVideoTransferCallbacks()
        let task = Task {
            try await PhotoLibraryResourceFileTransfer.write(to: destination) { chunk, done in
                callbacks.install(chunk: chunk, done: done)
                chunk(Data([1, 2, 3]))
                started.fulfill()
                return { cancelled.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [cancelled], timeout: 3)
        callbacks.deliverLateSuccess()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testLibraryVideoEmptyAndTimedOutTransfersLeaveNoFiles() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("video.mov")
        for empty in [true, false] {
            do {
                try await PhotoLibraryResourceFileTransfer.write(to: destination,
                    timeoutNanoseconds: 20_000_000) { _, done in
                    if empty { done(nil) }
                    return {}
                }
                XCTFail("Empty or stalled video must fail")
            } catch {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }

    func testDeferredVideoExportWritesGPSAndUndoDeletesOnlyCopy() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        let bytes = try Data(contentsOf: sample)
        let source = root.appendingPathComponent("selected.mov")
        let date = Date()
        let point = LocationPoint(timestamp: date, latitude: 31.2304, longitude: 121.4737,
            altitude: 5, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let batch = PhotoEditUndoBatch()
        let output = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            sourceNames: [source: "My Video.mov"], outputNames: [source: "My Video.mov"],
            fallbackCaptureDates: [source: date], knownMediaKinds: [source: .video],
            preferFallbackCaptureDates: [source], outputDirectory: root,
            exportedCopySourceURLs: [source], undoBatch: batch, prepareSource: { url in
                try await PhotoLibraryResourceFileTransfer.write(to: url) { chunk, done in
                    chunk(bytes.prefix(bytes.count / 2)); chunk(bytes.suffix(bytes.count - bytes.count / 2))
                    done(nil); return {}
                }
            })
        guard case .success(let copy?, _, _, _, true, .video) = try XCTUnwrap(output.first).outcome
        else { return XCTFail("Deferred export failed: \(output)") }
        XCTAssertTrue(copy.lastPathComponent.hasPrefix("My Video"))
        XCTAssertEqual(try Data(contentsOf: source), bytes, "The loaded input must remain unchanged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        let report = await batch.undo()
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testDeferredVideoUpdateAndUnmatchedItemsNeverDownload() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("not-downloaded.mov")
        let date = Date()
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let point = LocationPoint(timestamp: date, latitude: 31, longitude: 121,
            horizontalAccuracy: 8, source: .importedGPX)
        for update in [true, false] {
            let output = await PhotoMetadataService.shared.process(urls: [source], points: update ? [point] : [],
                profile: profile, fallbackCaptureDates: [source: date], knownMediaKinds: [source: .video],
                preferFallbackCaptureDates: [source], locationOnlyMediaURLs: update ? [source] : [],
                outputDirectory: root, prepareSource: { _ in
                    XCTFail("Updating library location or an unmatched video must not request video bytes")
                })
            XCTAssertEqual(output.count, 1)
            if update {
                guard case .success(nil, _, _, _, false, .video) = output[0].outcome
                else { return XCTFail("Library-only update should work without bytes") }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        }
    }
}

private final class DeferredVideoTransferCallbacks: @unchecked Sendable {
    private let lock = NSLock()
    private var chunk: ((Data) -> Void)?
    private var done: ((Error?) -> Void)?
    func install(chunk: @escaping (Data) -> Void, done: @escaping (Error?) -> Void) {
        lock.withLock { self.chunk = chunk; self.done = done }
    }
    func deliverLateSuccess() {
        let callbacks = lock.withLock { (chunk, done) }
        callbacks.0?(Data([99])); callbacks.1?(nil)
    }
}

#if targetEnvironment(simulator)
extension MediaAuditRegressionTests {
    func testPhotoKitDeferredVideoLoadsSelectedResourceInSimulator() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_VIDEO_PHOTOKIT_INTEGRATION"] == "1",
                          "Opt-in simulator PhotoKit integration")
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertTrue(status == .authorized || status == .limited,
                      "Simulator Photos authorization: \(status.rawValue), host: \(Bundle.main.bundleIdentifier ?? "unknown")")
        guard status == .authorized || status == .limited else { return }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try ReviewSampleTestResources.videoURL()
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            identifier = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: sample)?
                .placeholderForCreatedAsset?.localIdentifier
        }
        let createdID = try XCTUnwrap(identifier)
        do {
            let destination = root.appendingPathComponent("selected.mov")
            try await PhotoLibraryVideoCopyLoader.load(assetIdentifier: createdID, to: destination,
                                                      progress: { _ in })
            XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: sample),
                           "PhotoKit must deliver the selected video's actual bytes")
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [createdID], options: nil).firstObject)
            XCTAssertEqual(asset.mediaType, .video)
        } catch {
            try? await deleteVideoFixture(identifier: createdID)
            throw error
        }
        try await deleteVideoFixture(identifier: createdID)
    }

    private func deleteVideoFixture(identifier: String) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }
}
#endif


extension MediaAuditRegressionTests {
    func testVideoAllWrittenFieldsAndClearPreserveSamplesAcrossContainers() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReviewSampleTestResources.videoURL()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for type: AVFileType in [.mov, .mp4, .m4v] {
            let ext = type == .mov ? "mov" : type == .mp4 ? "mp4" : "m4v"
            let source = root.appendingPathComponent("source.\(ext)")
            let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: fixture),
                presetName: AVAssetExportPresetPassthrough))
            try await exporter.export(to: source, as: type)
            let originalBytes = try Data(contentsOf: source)
            do {
                let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                    originalFilename: source.lastPathComponent, point: point, captureDate: date,
                    profile: profile, outputDirectory: root)
                let fields = try await AVURLAsset(url: written).load(.metadata)
                for field in VideoWrittenMetadata.Field.allCases {
                    if type == .mov || field == .author || field == .copyright {
                        XCTAssertTrue(fields.contains { VideoWrittenMetadata.field(for: $0.identifier) == field }, "\(ext) \(field)")
                    } else {
                        let packet = try XCTUnwrap(VideoXMPBox.read(at: written))
                        let xmp = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
                        let path = field == .email ? "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork"
                            : "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork"
                        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?,
                            field == .email ? profile.email : profile.website)
                    }
                }
                for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
                    let (cleared, summary) = try await PhotoMetadataService.shared.clearVideoInformation(
                        sourceURL: written, scope: scope, outputDirectory: root)
                    XCTAssertTrue(summary.hadLocation); XCTAssertTrue(summary.hadWrittenInformation)
                    let remaining = try await AVURLAsset(url: cleared).load(.metadata)
                    XCTAssertEqual(remaining.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) }, !scope.removesLocation)
                    XCTAssertEqual(remaining.contains { VideoWrittenMetadata.field(for: $0.identifier) != nil }, !scope.removesWrittenInformation)
                }
                XCTAssertEqual(try Data(contentsOf: source), originalBytes)
            } catch { XCTFail("\(ext) metadata roundtrip: \(error)") }
        }
    }

    func testMetadataOnlyStillRoundtripKeepsAllOriginalImageData() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for (type, ext): (UTType, String) in [(.jpeg,"jpg"), (.heic,"heic"), (.heic,"heif"), (.heic,"hif"), (.png,"png"), (.tiff,"tiff")] {
            let encoded = root.appendingPathComponent("source-\(ext).\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: encoded, type: type)
            let source = root.appendingPathComponent("original.\(ext)")
            try FileManager.default.copyItem(at: encoded, to: source)
            let original = try Data(contentsOf: source)
            let result = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            XCTAssertEqual(result.pathExtension, ext)
            for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
                let cleared = await PhotoMetadataService.shared.clearLocations(urls: [result], scope: scope,
                    outputDirectory: root)
                guard let item = cleared.first, case .success(let url, _) = item.outcome else {
                    XCTFail("\(ext) \(scope) failed: \(cleared)"); continue
                }
                // The writer verifies every frame, orientation and auxiliary image.
                // JPEG additionally proves its original compressed scans are identical.
                if type == .jpeg {
                    XCTAssertEqual(try PhotoLibraryImagePreservation.jpegImageData(at: source),
                        try PhotoLibraryImagePreservation.jpegImageData(at: url))
                }
            }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    #if os(iOS)
    @MainActor
    func testHEICOriginalResourceReplacementRetainsAlbumsAndUndo() async throws {
        try await exerciseOriginalFormatReplacement(type: .heic)
    }
    #endif
}


extension MediaAuditRegressionTests {
    private func mediaFixture(_ name: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["SHUTTERMAP_MEDIA_FIXTURES"] else {
            throw XCTSkip("Requires owned generated Live Photo and HDR fixtures")
        }
        return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name)
    }

    func testHDRAndLivePhotoFileMetadataPreservesAuxiliaryImagesAndPairing() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let hdr = try mediaFixture("HDR.heic")
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(hdr as CFURL, nil))
        XCTAssertTrue(CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil)
        let hdrOutput = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: hdr,
            originalFilename: "HDR.heic", point: point, captureDate: date, profile: profile, outputDirectory: root)
        try PhotoLibraryImagePreservation.verify(sourceURL: hdr, outputURL: hdrOutput)
        let cleared = await PhotoMetadataService.shared.clearLocations(urls: [hdrOutput], scope: .all, outputDirectory: root)
        guard let clearedResult = cleared.first, case .success(let hdrCleared, _) = clearedResult.outcome else {
            return XCTFail("HDR clear failed: \(cleared)")
        }
        try PhotoLibraryImagePreservation.verify(sourceURL: hdr, outputURL: hdrCleared)
        let photo = try mediaFixture("Live.jpg"), video = try mediaFixture("Live.mov")
        try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: photo, video: video)
        let photoOutput = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: photo,
            originalFilename: "Live.jpg", point: point, captureDate: date, profile: profile, outputDirectory: root)
        let videoOutput = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: video,
            originalFilename: "Live.mov", point: point, captureDate: date, profile: profile, outputDirectory: root)
        try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: photoOutput, video: videoOutput)
        let photoResults = await PhotoMetadataService.shared.clearLocations(urls: [photoOutput], scope: .all, outputDirectory: root)
        guard let first = photoResults.first, case .success(let photoCleared, _) = first.outcome else {
            return XCTFail("Live still clear failed: \(photoResults)")
        }
        let (videoCleared, _) = try await PhotoMetadataService.shared.clearVideoInformation(sourceURL: videoOutput,
            scope: .all, outputDirectory: root)
        try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: photoCleared, video: videoCleared)
    }

    #if os(iOS)
    @MainActor func testLivePhotoLibraryResourceReplacementCopyClearAndUndo() async throws {
        try await exerciseLibraryResources(kind: "Live")
    }
    @MainActor func testHDRLibraryResourceReplacementCopyClearAndUndo() async throws {
        try await exerciseLibraryResources(kind: "HDR")
    }
    @MainActor func testVideoLibraryResourceReplacementCopyClearAndUndo() async throws {
        try await exerciseLibraryResources(kind: "Video")
    }
    @MainActor private func exerciseLibraryResources(kind: String) async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in owned simulator PhotoKit test")
        }
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source: URL = kind == "HDR" ? try mediaFixture("HDR.heic")
            : kind == "Live" ? try mediaFixture("Live.jpg")
            : try ReviewSampleTestResources.videoURL()
        let paired: URL? = kind == "Live" ? try mediaFixture("Live.mov") : nil
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "test@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let owned = ReplacementTestAssets()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: kind == "Video" ? .video : .photo, fileURL: source, options: nil)
            if let paired { request.addResource(with: .pairedVideo, fileURL: paired, options: nil) }
            request.creationDate = date; request.isFavorite = true
            let placeholder = request.placeholderForCreatedAsset!
            owned.identifiers.append(placeholder.localIdentifier)
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "ShutterMap \(kind) Test \(UUID())")
            album.addAssets([placeholder] as NSArray)
            owned.albumIdentifiers.append(album.placeholderForCreatedAssetCollection.localIdentifier)
        }
        addTeardownBlock {
            let photos = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
            let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                if photos.count > 0 { PHAssetChangeRequest.deleteAssets(photos) }
                if albums.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albums) }
            }
        }
        func asset(_ id: String) throws -> PHAsset {
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
            XCTAssertEqual(asset.creationDate, date); XCTAssertTrue(asset.isFavorite)
            XCTAssertEqual(Set(PhotoLibraryAssetReplacement.State.albums(asset).map(\.localIdentifier)), Set(owned.albumIdentifiers))
            XCTAssertEqual(asset.mediaSubtypes.contains(.photoLive), kind == "Live")
            return asset
        }
        func fingerprints(_ id: String) async throws -> [String: PhotoSourceFingerprint] {
            var signatures: [String: PhotoSourceFingerprint] = [:]
            for resource in PHAssetResource.assetResources(for: try asset(id)) {
                signatures["\(resource.type.rawValue)-\(resource.originalFilename)"] = try await PhotoSourceFingerprint.capture(resource: resource)
            }
            return signatures
        }
        var id = try XCTUnwrap(owned.identifiers.first)
        let before = try await fingerprints(id)
        let update = PhotoEditUndoBatch()
        let request = PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: id, taggedURL: nil,
            point: point, mediaKind: kind == "Video" ? .video : .photo,
            expectedModificationDate: try asset(id).modificationDate, metadataProfile: profile)
        let outcome = await PhotoLibrarySaver.replaceCurrentVersions([request], undoBatch: update)
        guard case .success = outcome[request.resultID] else { return XCTFail("\(kind) update failed: \(outcome)") }
        id = try XCTUnwrap(update.replacementIdentifiers[id]); owned.identifiers.append(id)
        let changed = try await fingerprints(id)
        XCTAssertNotEqual(changed, before); XCTAssertNotNil(try asset(id).location)
        let history = PhotoEditUndoHistory(); history.register(update)
        let copy = try await PhotoLibraryAssetReplacement.exportCopy(identifier: id,
            expectedModificationDate: try asset(id).modificationDate, point: point, profile: profile, outputDirectory: root)
        let copyUndo = PhotoEditUndoBatch()
        let copiedID = try await PhotoLibrarySaver.save(copy.photo, mediaKind: kind == "Video" ? .video : .photo,
            point: point, undoBatch: copyUndo, pairedVideoURL: copy.pairedVideo)
        owned.identifiers.append(copiedID)
        let copiedAsset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [copiedID], options: nil).firstObject)
        XCTAssertEqual(copiedAsset.mediaSubtypes.contains(.photoLive), kind == "Live")
        XCTAssertNotNil(try asset(id))
        let copyReport = await copyUndo.undo(); XCTAssertTrue(copyReport.errors.isEmpty, "\(copyReport.errors)")
        let clearUndo = PhotoEditUndoBatch()
        let cleared = await PhotoLibrarySaver.clearInformation(assetIdentifier: id, scope: .all,
            expectedModificationDate: try asset(id).modificationDate, undoBatch: clearUndo)
        guard case .success(let summary) = cleared else { return XCTFail("\(kind) clear failed: \(cleared)") }
        XCTAssertTrue(summary.hadWrittenInformation); XCTAssertTrue(summary.hadLocation)
        id = try XCTUnwrap(clearUndo.replacementIdentifiers[id]); owned.identifiers.append(id)
        XCTAssertNil(try asset(id).location); history.register(clearUndo)
        let undoClear = await history.undo()
        XCTAssertTrue(undoClear.errors.isEmpty, "\(undoClear.errors)")
        id = try XCTUnwrap(undoClear.libraryIdentifierChanges[id]); owned.identifiers.append(id)
        let restoredUpdate = try await fingerprints(id); XCTAssertEqual(restoredUpdate, changed)
        let undoUpdate = await history.undo()
        XCTAssertTrue(undoUpdate.errors.isEmpty, "\(undoUpdate.errors)")
        id = try XCTUnwrap(undoUpdate.libraryIdentifierChanges[id]); owned.identifiers.append(id)
        let restoredOriginal = try await fingerprints(id); XCTAssertEqual(restoredOriginal, before)
        print("LIBRARY_RESOURCES_VERIFIED", kind, "metadata, original samples, pairing, album, favorite, copy, clear and undo")
    }
    #endif
}


extension MediaAuditRegressionTests {
    func testLibraryCurrentResourceSelectionPreservesExistingEdits() throws {
        let select = PhotoLibraryAssetReplacement.currentResourceTypes
        XCTAssertEqual(try select([.photo], false, false).0, .photo)
        XCTAssertEqual(try select([.photo, .fullSizePhoto], false, false).0, .fullSizePhoto)
        XCTAssertEqual(try select([.video, .fullSizeVideo], true, false).0, .fullSizeVideo)
        let live = try select([.photo, .pairedVideo, .fullSizePhoto, .fullSizePairedVideo, .adjustmentData], false, true)
        XCTAssertEqual(live.0, .fullSizePhoto); XCTAssertEqual(live.1, .fullSizePairedVideo)
        XCTAssertThrowsError(try select([.photo, .adjustmentData], false, false))
        XCTAssertThrowsError(try select([.photo, .pairedVideo, .fullSizePhoto, .adjustmentData], false, true))
        XCTAssertThrowsError(try select([.photo, .photo], false, false))
    }
}

extension MediaAuditRegressionTests {
    private var disabledWrittenProfile: MetadataProfile {
        MetadataProfile(author: "Saved Author", email: "saved@example.invalid",
            website: "https://example.invalid/saved", copyrightOverride: "Saved Copyright",
            isAuthorEnabled: false, isEmailEnabled: false,
            isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 60)
    }

    func testDisabledWrittenInformationStillExportsGPSCopy() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.png")
        try syntheticJPEG(at: source, type: .png)
        let original = try Data(contentsOf: source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            horizontalAccuracy: 8, source: .importedGPX)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: disabledWrittenProfile, fallbackCaptureDates: [source: date],
            preferFallbackCaptureDates: [source], outputDirectory: root)
        guard let result = results.first,
              case .success(let copy?, _, _, _, true, .photo) = result.outcome else {
            return XCTFail("Disabled fields must not prevent GPS copy export: \(results)")
        }
        XCTAssertNotEqual(copy, source)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        let gps = try XCTUnwrap(properties[kCGImagePropertyGPSDictionary as String] as? [String: Any])
        XCTAssertEqual((gps[kCGImagePropertyGPSLatitude as String] as? NSNumber)?.doubleValue, point.latitude)
        XCTAssertEqual((gps[kCGImagePropertyGPSLongitude as String] as? NSNumber)?.doubleValue, point.longitude)
        let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "dc:creator[0]" as CFString) as String?,
                       "Updated Author", "Disabled fields must retain the original author")
    }

    #if os(iOS)
    func testDisabledWrittenInformationUpdatesLibraryLocationWithoutReplacingResources() async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in owned simulator PhotoKit test")
        }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertEqual(status, .authorized)
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        var sources: [(photo: URL, paired: URL?, kind: TaggedMediaKind)] = []
        for type in [UTType.jpeg, .heic, .png, .tiff] {
            let file = root.appendingPathComponent("location-only.\(type.preferredFilenameExtension!)")
            try syntheticJPEG(at: file, type: type)
            sources.append((file, nil, .photo))
        }
        sources.append((try mediaFixture("HDR.heic"), nil, .photo))
        sources.append((try mediaFixture("Live.jpg"), try mediaFixture("Live.mov"), .photo))
        sources.append((try ReviewSampleTestResources.videoURL(), nil, .video))
        let owned = ReplacementTestAssets()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let originalLocation = CLLocation(latitude: 10, longitude: 20)
        let creationSources = sources
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for source in creationSources {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: source.kind == .video ? .video : .photo, fileURL: source.photo, options: nil)
                if let paired = source.paired { request.addResource(with: .pairedVideo, fileURL: paired, options: nil) }
                request.creationDate = date; request.location = originalLocation; request.isFavorite = true
                let placeholder = request.placeholderForCreatedAsset!
                owned.identifiers.append(placeholder.localIdentifier); placeholders.append(placeholder)
            }
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                withTitle: "ShutterMap Location Only Test \(UUID())")
            album.addAssets(placeholders as NSArray)
            owned.albumIdentifiers.append(album.placeholderForCreatedAssetCollection.localIdentifier)
        }
        addTeardownBlock {
            let photos = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
            let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                if photos.count > 0 { PHAssetChangeRequest.deleteAssets(photos) }
                if albums.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albums) }
            }
        }
        func asset(_ id: String) throws -> PHAsset {
            try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
        }
        func fingerprints(_ id: String) async throws -> [String: PhotoSourceFingerprint] {
            var values: [String: PhotoSourceFingerprint] = [:]
            for resource in PHAssetResource.assetResources(for: try asset(id)) {
                values["\(resource.type.rawValue)-\(resource.originalFilename)"] = try await PhotoSourceFingerprint.capture(resource: resource)
            }
            return values
        }
        var originalFingerprints: [String: [String: PhotoSourceFingerprint]] = [:]
        for id in owned.identifiers { originalFingerprints[id] = try await fingerprints(id) }
        func verify(latitude: Double, longitude: Double) async throws {
            for id in owned.identifiers {
                let current = try asset(id)
                XCTAssertEqual(current.location?.coordinate.latitude, latitude)
                XCTAssertEqual(current.location?.coordinate.longitude, longitude)
                XCTAssertEqual(current.creationDate, date); XCTAssertTrue(current.isFavorite)
                let currentFingerprints = try await fingerprints(id)
                XCTAssertEqual(currentFingerprints, originalFingerprints[id], "Every original resource and metadata field must remain byte-identical")
            }
            let album = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil).firstObject)
            let contents = PHAsset.fetchAssets(in: album, options: nil)
            XCTAssertEqual((0..<contents.count).map { contents.object(at: $0).localIdentifier }, owned.identifiers)
        }
        let history = PhotoEditUndoHistory()
        for step in 0..<2 {
            let point = LocationPoint(timestamp: date, latitude: 45.6 + Double(step), longitude: 126.5,
                horizontalAccuracy: 8, source: .importedGPX)
            let batch = PhotoEditUndoBatch()
            let requests = try owned.identifiers.enumerated().map { index, id in
                PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: id,
                    taggedURL: step == 0 ? nil : sources[index].photo,
                    point: point, mediaKind: sources[index].kind,
                    expectedModificationDate: try asset(id).modificationDate, metadataProfile: disabledWrittenProfile)
            }
            let outcomes = await PhotoLibrarySaver.replaceCurrentVersions(requests, undoBatch: batch,
                beforeReplacement: { XCTFail("GPS-only updates must not ask to delete") })
            for request in requests {
                guard case .locationOnly = outcomes[request.resultID] else {
                    return XCTFail("Disabled metadata must never recreate an asset: \(outcomes)")
                }
            }
            XCTAssertTrue(batch.replacementIdentifiers.isEmpty, "Location changes must keep the same Photos identifiers")
            history.register(batch)
            try await verify(latitude: point.latitude, longitude: point.longitude)
        }
        let undoSecond = await history.undo(); XCTAssertTrue(undoSecond.errors.isEmpty, "\(undoSecond.errors)")
        XCTAssertTrue(undoSecond.libraryIdentifierChanges.isEmpty)
        try await verify(latitude: 45.6, longitude: 126.5)
        let undoFirst = await history.undo(); XCTAssertTrue(undoFirst.errors.isEmpty, "\(undoFirst.errors)")
        XCTAssertTrue(undoFirst.libraryIdentifierChanges.isEmpty)
        try await verify(latitude: 10, longitude: 20)
        print("LOCATION_ONLY_LIBRARY_VERIFIED: 7 assets retain IDs, resources, metadata, album order and favorites through two updates and undo")
    }
    #endif
}


extension MediaAuditRegressionTests {
    func testHDRHEICByteCopyRetainsAuxiliaryDataAcrossRepeatedReads() throws {
        guard let directory = ProcessInfo.processInfo.environment["SHUTTERMAP_CAMERA_CORPUS"] else {
            throw XCTSkip("Requires the original public HDR HEIC fixture")
        }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("hdr-apple__hdr-sample.heic")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "HDR HEIC fixture missing")
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: source)
        for iteration in 0..<3 {
            let copy = root.appendingPathComponent("hdr-identical-\(iteration).heic")
            try FileManager.default.copyItem(at: source, to: copy)
            XCTAssertEqual(try Data(contentsOf: copy), original)
            let left = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            let right = try XCTUnwrap(CGImageSourceCreateWithURL(copy as CFURL, nil))
            for kind in PhotoLibraryAuxiliaryDataPolicy.protectedAuxiliaryDataTypes {
                let before = CGImageSourceCopyAuxiliaryDataInfoAtIndex(left, 0, kind) as NSDictionary?
                let after = CGImageSourceCopyAuxiliaryDataInfoAtIndex(right, 0, kind) as NSDictionary?
                guard let before, let after else { continue }
                for key in before.allKeys.compactMap({ $0 as? String }).sorted() {
                    if key == kCGImageAuxiliaryDataInfoMetadata as String {
                        func signatures(_ object: Any?) -> [String] {
                            guard let object else { return ["nil"] }
                            let metadata = unsafeBitCast(object as CFTypeRef, to: CGImageMetadata.self)
                            return (CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []).map {
                                PNGEmbeddedXMPPolicy.semanticSignature(of: $0) ?? "unreadable signature"
                            }.sorted()
                        }
                        let a = signatures(before[key]), b = signatures(after[key])
                        print("HDR_AUX_METADATA", iteration, kind, a == b, a, b)
                    } else if let a = before[key] as? Data, let b = after[key] as? Data {
                        print("HDR_AUX_BYTES", iteration, kind, key, a == b, a.count, b.count,
                            SHA256.hash(data: a), SHA256.hash(data: b))
                    } else {
                        print("HDR_AUX_VALUE", iteration, kind, key,
                            (before[key] as? NSObject) == (after[key] as? NSObject),
                            String(describing: before[key]).prefix(400), String(describing: after[key]).prefix(400))
                    }
                }
            }
            XCTAssertNoThrow(try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: copy))
        }
    }

    func testCameraMetadataWriteClearRematchCorpus() async throws {
        guard let directory = ProcessInfo.processInfo.environment["SHUTTERMAP_CAMERA_CORPUS"] else {
            throw XCTSkip("Requires camera metadata corpus")
        }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory),
            includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty)
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Alex Rivera", email: "mail@example.invalid",
            website: "https://example.invalid", copyrightOverride: "© 2026 Alex Rivera",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for source in files {
            let original = try Data(contentsOf: source)
            do {
                for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
                    let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope, outputDirectory: root)
                    guard let item = results.first, case .success = item.outcome else {
                        XCTFail("CAMERA ORIGINAL CLEAR \(source.lastPathComponent) \(scope): \(results)"); continue
                    }
                }
                let output = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                    originalFilename: source.lastPathComponent, point: point, captureDate: date,
                    profile: profile, outputDirectory: root)
                for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
                    let results = await PhotoMetadataService.shared.clearLocations(urls: [output], scope: scope, outputDirectory: root)
                    guard let item = results.first, case .success(let cleared, _) = item.outcome else {
                        XCTFail("CAMERA CLEAR \(source.lastPathComponent) \(scope): \(results)"); continue
                    }
                    _ = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: cleared,
                        originalFilename: source.lastPathComponent, point: point, captureDate: date,
                        profile: profile, outputDirectory: root)
                }
                print("CAMERA_OK", source.lastPathComponent)
            } catch { XCTFail("CAMERA WRITE \(source.lastPathComponent): \(error)") }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testCameraFileUpdateClearUndoPreservesNameAndOriginalBytes() async throws {
        guard let directory = ProcessInfo.processInfo.environment["SHUTTERMAP_CAMERA_CORPUS"] else {
            throw XCTSkip("Requires camera metadata corpus")
        }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory),
            includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "mail@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for originalURL in files {
            let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
            let source = root.appendingPathComponent(originalURL.lastPathComponent)
            try FileManager.default.copyItem(at: originalURL, to: source)
            let original = try PhotoSourceFingerprint.capture(at: originalURL)
            let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                profile: profile, fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source],
                fileReplacementURLs: [source], outputDirectory: root.appendingPathComponent("output"))
            let result = try XCTUnwrap(results.first)
            guard case .success(let output?, _, _, _, true, .photo) = result.outcome else {
                return XCTFail("Camera file match failed: \(result.outcome)")
            }
            let matchUndo = PhotoEditUndoBatch()
            try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
                expectedFingerprint: result.sourceFingerprint, undoBatch: matchUndo)
            try requireDownloadedImageFields(source, profile: profile, hasWritten: true, hasLocation: true)
            try PhotoLibraryImagePreservation.verify(sourceURL: originalURL, outputURL: source)
            let matched = try PhotoSourceFingerprint.capture(at: source)
            for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
                let cleared = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                    fileReplacementURLs: [source], outputDirectory: root.appendingPathComponent("clear"))
                let item = try XCTUnwrap(cleared.first)
                guard case .success(let file, _) = item.outcome else {
                    return XCTFail("Camera file clear failed: \(item.outcome)")
                }
                let undo = PhotoEditUndoBatch()
                try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: file,
                    expectedFingerprint: item.sourceFingerprint, undoBatch: undo)
                try requireDownloadedImageFields(source, profile: profile,
                    hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
                try PhotoLibraryImagePreservation.verify(sourceURL: originalURL, outputURL: source)
                let report = await undo.undo()
                XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
                XCTAssertEqual(try PhotoSourceFingerprint.capture(at: source), matched)
            }
            let report = await matchUndo.undo()
            XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
            XCTAssertEqual(try PhotoSourceFingerprint.capture(at: source), original)
            XCTAssertEqual(try PhotoSourceFingerprint.capture(at: originalURL), original)
            XCTAssertEqual(source.lastPathComponent, originalURL.lastPathComponent)
            print("CAMERA_FILE_OK", originalURL.lastPathComponent)
        }
    }
}

extension MediaAuditRegressionTests {
    private func rationalJPEG(little: Bool, aperture: [UInt32], latitude: [UInt32], direction: [UInt32]) -> Data {
        func bytes(_ value: UInt32, _ size: Int) -> [UInt8] {
            (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * (little ? $0 : size - 1 - $0))) }
        }
        func entry(_ tag: UInt32, _ type: UInt32, _ count: UInt32, _ offset: UInt32) -> [UInt8] {
            bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(offset, 4)
        }
        var tiff: [UInt8] = little ? [0x49, 0x49] : [0x4d, 0x4d]
        tiff += bytes(42, 2) + bytes(8, 4)
        tiff += bytes(2, 2) + entry(0x8769, 4, 1, 38) + entry(0x8825, 4, 1, 56) + bytes(0, 4)
        tiff += bytes(1, 2) + entry(0x9202, 5, 1, 86) + bytes(0, 4)
        tiff += bytes(2, 2) + entry(2, 5, 3, 94) + entry(17, 5, 1, 118) + bytes(0, 4)
        for word in aperture + latitude + direction { tiff += bytes(word, 4) }
        let payload = Array("Exif\0\0".utf8) + tiff
        return Data([0xff, 0xd8, 0xff, 0xe1, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 255)]
                    + payload + [0xff, 0xd9])
    }

    func testCameraRationalRestorationKeepsExactValuesAndOnlyRequestedGPSChanges() throws {
        let originalAperture: [UInt32] = [633985, 100000], originalDirection: [UInt32] = [1107164, 3181]
        let newLatitude: [UInt32] = [45, 1, 40, 1, 12, 1]
        for little in [false, true] {
            let source = rationalJPEG(little: !little, aperture: originalAperture,
                latitude: [35, 1, 0, 1, 0, 1], direction: originalDirection)
            let rounded = rationalJPEG(little: little, aperture: [51562, 8133],
                latitude: newLatitude, direction: [937313, 2693])
            var matched = rounded
            try ExifNumericPreservation.restore(source: source, output: &matched, gpsChanges: .matchedLocation)
            XCTAssertEqual(matched, rationalJPEG(little: little, aperture: originalAperture,
                latitude: newLatitude, direction: originalDirection))
            var clearedGPS = rounded
            try ExifNumericPreservation.restore(source: source, output: &clearedGPS, gpsChanges: .all)
            XCTAssertEqual(clearedGPS, rationalJPEG(little: little, aperture: originalAperture,
                latitude: newLatitude, direction: [937313, 2693]))
            var clearWritten = rounded
            try ExifNumericPreservation.restore(source: source, output: &clearWritten, gpsChanges: .none)
            XCTAssertEqual(clearWritten, rationalJPEG(little: little, aperture: originalAperture,
                latitude: [35, 1, 0, 1, 0, 1], direction: originalDirection))
        }
    }

    func testCameraRationalRestorationRejectsMalformedOffsetsWithoutMutatingOutput() throws {
        let valid = rationalJPEG(little: true, aperture: [633985, 100000],
            latitude: [45, 1, 40, 1, 12, 1], direction: [1107164, 3181])
        let tiff = try XCTUnwrap(ExifNumericPreservation.exifRanges(valid).first)
        for offset in [tiff.lowerBound + 4, tiff.lowerBound + 48] {
            var malformed = valid
            malformed.replaceSubrange(offset..<(offset + 4), with: [0xff, 0xff, 0xff, 0xff])
            var output = valid
            XCTAssertThrowsError(try ExifNumericPreservation.restore(source: malformed, output: &output, gpsChanges: .none))
            XCTAssertEqual(output, valid)
            let before = malformed
            XCTAssertThrowsError(try ExifNumericPreservation.restore(source: valid, output: &malformed, gpsChanges: .none))
            XCTAssertEqual(malformed, before)
        }
        for length in 0..<valid.count - 2 {
            XCTAssertThrowsError(try ExifNumericPreservation.exifRanges(Data(valid.prefix(length))))
        }
        // A short iinf full-box header must reject without constructing an invalid range.
        let malformedHEIF = Data([0,0,0,8] + Array("ftyp".utf8)
            + [0,0,0,25] + Array("meta".utf8) + [0,0,0,0]
            + [0,0,0,13] + Array("iinf".utf8) + [0,0,0,0,0])
        XCTAssertThrowsError(try ExifNumericPreservation.exifRanges(malformedHEIF))
    }

    private func jpegWithEXIFBlocks(_ blocks: [Data]) -> Data {
        var result = Data([0xff, 0xd8])
        for block in blocks {
            let length = block.count + 8
            result.append(Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]))
            result.append(Data("Exif\0\0".utf8)); result.append(block)
        }
        // Unrelated camera data and encoded scan bytes must survive the merge.
        return result + Data([0xff, 0xe2, 0, 6, 1, 3, 5, 7,
                              0xff, 0xda, 0, 2, 13, 21, 0xff, 0, 34, 0xff, 0xd9])
    }

    private func nativeGPSWords(_ tag: Int, tiff: Data) throws -> [UInt32] {
        let little = tiff[0] == 0x49
        func number(_ offset: Int, _ size: Int) -> Int {
            (0..<size).reduce(0) { value, index in
                (value << 8) | Int(tiff[offset + (little ? size - index - 1 : index)])
            }
        }
        func entry(_ tag: Int, in directory: Int) throws -> Int {
            try XCTUnwrap((0..<number(directory, 2)).map { directory + 2 + $0 * 12 }
                .first { number($0, 2) == tag })
        }
        let root = number(4, 4), gpsEntry = try entry(0x8825, in: root)
        let field = try entry(tag, in: number(gpsEntry + 8, 4))
        XCTAssertEqual(number(field + 2, 2), 5)
        let count = number(field + 4, 4), offset = number(field + 8, 4)
        return (0..<(count * 2)).map { UInt32(number(offset + $0 * 4, 4)) }
    }

    func testJPEGMultipleEXIFBlocksRetainIndependentCameraDataThroughWriteClearRematch() throws {
        let directions: [[UInt32]] = [[1107164, 3181], [1400, 4]]
        let newLatitude: [UInt32] = [45, 1, 40, 1, 12, 1]
        let blocks = try [true, false].enumerated().map { index, little in
            let jpeg = rationalJPEG(little: little, aperture: index == 0 ? [35, 10] : [7, 2],
                latitude: [35 + UInt32(index), 1, 0, 1, 0, 1], direction: directions[index])
            let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(jpeg).first)
            return jpeg.subdata(in: range) + Data("OPAQUE_CAMERA_BLOCK_\(index)".utf8)
        }
        let source = jpegWithEXIFBlocks(blocks)
        let donorJPEG = rationalJPEG(little: false, aperture: [3, 7],
            latitude: newLatitude, direction: [350, 1])
        let donor = jpegWithEXIFBlocks([donorJPEG.subdata(in:
            try XCTUnwrap(ExifNumericPreservation.exifRanges(donorJPEG).first))])
        let cleanBlocks = blocks.enumerated().map { index, original in
            var clean = original
            clean.replaceSubrange(8..<10, with: index == 0 ? [1, 0] : [0, 1])
            clean.replaceSubrange(22..<38, with: Data(count: 16))
            clean.replaceSubrange(56..<86, with: Data(count: 30))
            clean.replaceSubrange(94..<126, with: Data(count: 32))
            return clean
        }
        let matched = try EXIFOriginalDirectoryPreservation.merge(source: source, donor: donor,
            gpsChanges: .matchedLocation)
        var current = matched
        for _ in 0..<4 {
            let ranges = try ExifNumericPreservation.exifRanges(current)
            XCTAssertEqual(ranges.count, 2)
            for (index, range) in ranges.enumerated() {
                let block = current.subdata(in: range)
                XCTAssertEqual(block.prefix(4), blocks[index].prefix(4), "Keep each block's byte order")
                XCTAssertEqual(block.subdata(in: 8..<blocks[index].count),
                    cleanBlocks[index].subdata(in: 8..<blocks[index].count),
                    "Keep native offsets, exact aperture fractions and opaque camera bytes")
                XCTAssertEqual(try nativeGPSWords(2, tiff: block), newLatitude)
                XCTAssertEqual(try nativeGPSWords(17, tiff: block), directions[index],
                    "Retained GPS fractions belong to their individual source block")
            }
            let roundedJPEG = rationalJPEG(little: true, aperture: [3, 7],
                latitude: [1, 1, 2, 1, 3, 1], direction: [350, 1])
            let rounded = jpegWithEXIFBlocks([roundedJPEG.subdata(in:
                try XCTUnwrap(ExifNumericPreservation.exifRanges(roundedJPEG).first))])
            XCTAssertEqual(try EXIFOriginalDirectoryPreservation.merge(source: current, donor: rounded,
                gpsChanges: ExifNumericPreservation.GPSChanges.none), current,
                "Removing written information must leave both original GPS trees exact")
            XCTAssertEqual(try EXIFOriginalDirectoryPreservation.merge(source: current, donor: donor,
                gpsChanges: .matchedLocation), current, "Repeated writes must reuse each owned allocation")
        }
        let emptyTIFF = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8]) + Data(count: 6)
        var locationOnly = donor.subdata(in: try XCTUnwrap(ExifNumericPreservation.exifRanges(donor).first))
        locationOnly.replaceSubrange(56..<58, with: [0, 1])
        locationOnly.replaceSubrange(70..<86, with: Data(count: 16))
        let rematchDonor = jpegWithEXIFBlocks([locationOnly])
        var rematched: Data?
        for _ in 0..<4 {
            let cleared = try EXIFOriginalDirectoryPreservation.merge(source: current,
                donor: jpegWithEXIFBlocks([emptyTIFF]), gpsChanges: .all)
            XCTAssertEqual(cleared, jpegWithEXIFBlocks(cleanBlocks), "Erase every managed allocation")
            current = try EXIFOriginalDirectoryPreservation.merge(source: cleared,
                donor: rematchDonor, gpsChanges: .matchedLocation)
            let ranges = try ExifNumericPreservation.exifRanges(current)
            XCTAssertEqual(ranges.count, 2)
            for range in ranges {
                XCTAssertEqual(try nativeGPSWords(2, tiff: current.subdata(in: range)), newLatitude)
            }
            if let rematched { XCTAssertEqual(current, rematched, "Rematching must reuse both blocks") }
            else { rematched = current }
        }
        let singleRange = try XCTUnwrap(ExifNumericPreservation.exifRanges(matched).last)
        XCTAssertEqual(matched.suffix(19), source.suffix(19))
        var corrupt = matched; corrupt[singleRange.upperBound - 1] ^= 1
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: corrupt,
            donor: donor, gpsChanges: .matchedLocation), "Validate the second block's checksum too")
    }

    func testJPEGMultipleEXIFBlocksRejectMalformedSourceAndAmbiguousDonor() throws {
        let one = rationalJPEG(little: true, aperture: [3, 7],
            latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
        let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(one).first)
        let valid = one.subdata(in: range)
        var invalid = valid
        invalid.replaceSubrange(4..<8, with: [0xff, 0xff, 0xff, 0xff])
        let malformed = jpegWithEXIFBlocks([valid, invalid])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: malformed,
            donor: one, gpsChanges: .matchedLocation))
        let multiple = jpegWithEXIFBlocks([valid, valid])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: one, donor: multiple))
        var unchanged = one
        XCTAssertThrowsError(try ExifNumericPreservation.restore(source: multiple,
            output: &unchanged, gpsChanges: .none))
        XCTAssertEqual(unchanged, one, "The generic patcher must never guess which source tree to use")
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
            source: jpegWithEXIFBlocks(Array(repeating: valid, count: 33)), donor: one))
    }

    func testJPEGMalformedHiddenEXIFPointersCannotPassNoOpClear() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let empty = Data([0x49,0x49,42,0,8,0,0,0,0,0,0,0,0,0])
        let invalidDirectories: [(String, Data)] = [
            ("outside-exif-child", Data([0x49,0x49,42,0,8,0,0,0,1,0,
                0x69,0x87,4,0,1,0,0,0,0xf0,0xff,0xff,0xff,0,0,0,0])),
            ("outside-next", Data([0x49,0x49,42,0,8,0,0,0,0,0,0xf0,0xff,0xff,0xff]))
        ]
        for (name, invalid) in invalidDirectories {
            let source = root.appendingPathComponent("hidden-pointer-\(name).jpg")
            try syntheticJPEG(at: source, includesAuthor: false, includesXMP: false)
            let image = try Data(contentsOf: source)
            let metadata = jpegWithEXIFBlocks([empty, invalid])
            var original = Data([0xff, 0xd8]) + metadata.subdata(in: 2..<metadata.count - 19)
            var cursor = 2
            while cursor < image.count {
                let start = cursor
                guard image[cursor] == 0xff else { throw CocoaError(.fileReadCorruptFile) }
                while cursor < image.count, image[cursor] == 0xff { cursor += 1 }
                guard cursor < image.count else { throw CocoaError(.fileReadCorruptFile) }
                let marker = image[cursor]; cursor += 1
                if marker == 0xda || marker == 0xd9 { original.append(image[start...]); break }
                guard cursor + 2 <= image.count else { throw CocoaError(.fileReadCorruptFile) }
                let length = Int(image[cursor]) * 256 + Int(image[cursor + 1])
                guard length >= 2, length <= image.count - cursor else { throw CocoaError(.fileReadCorruptFile) }
                if marker != 0xe1 { original.append(image[start..<cursor + length]) }
                cursor += length
            }
            try original.write(to: source)
            let readable = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetStatus(readable), .statusComplete, name)
            XCTAssertEqual(try ExifNumericPreservation.exifRanges(original).count, 2)
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(readable, 0, nil) as? [String: Any])
            XCTAssertEqual((properties[kCGImagePropertyGPSDictionary as String] as? NSDictionary)?.count ?? 0, 0)
            let results = await PhotoMetadataService.shared.clearLocations(
                urls: [source], scope: .location, outputDirectory: root)
            if case .success = try XCTUnwrap(results.first).outcome {
                XCTFail("A valid IFD0 must not hide an invalid child/next pointer in a successful no-op: \(name)")
            }
            XCTAssertEqual(try Data(contentsOf: source), original, name)
        }
    }

    func testJPEGMultipleEXIFBlocksRejectConflictingOrMissingUneditedGPSReference() throws {
        func block(little: Bool, reference: UInt8) throws -> Data {
            let jpeg = rationalJPEG(little: little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            var tiff = jpeg.subdata(in: try XCTUnwrap(ExifNumericPreservation.exifRanges(jpeg).first))
            // Replace GPSImgDirection's entry with the ASCII direction reference.
            tiff.replaceSubrange(70..<78, with: little ? [16, 0, 2, 0, 2, 0, 0, 0]
                : [0, 16, 0, 2, 0, 0, 0, 2])
            tiff.replaceSubrange(78..<82, with: [reference, 0, 0, 0])
            return tiff
        }
        let northLittle = try block(little: true, reference: 78)
        let northBig = try block(little: false, reference: 78)
        let trueBig = try block(little: false, reference: 84)
        let donor = jpegWithEXIFBlocks([northBig])
        XCTAssertNoThrow(try EXIFOriginalDirectoryPreservation.merge(
            source: jpegWithEXIFBlocks([northLittle, northBig]), donor: donor, gpsChanges: .matchedLocation))
        let conflicting = jpegWithEXIFBlocks([northLittle, trueBig])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: conflicting,
            donor: donor, gpsChanges: .matchedLocation))
        let retained = try EXIFOriginalDirectoryPreservation.merge(source: conflicting,
            donor: donor, gpsChanges: ExifNumericPreservation.GPSChanges.none)
        let retainedSecond = retained.subdata(in: try XCTUnwrap(ExifNumericPreservation.exifRanges(retained).last))
        XCTAssertNotNil(retainedSecond.range(of: Data([0, 16, 0, 2, 0, 0, 0, 2, 84, 0, 0, 0])),
            "An unchanged GPS directory must use this block's own reference, not the donor's")
        let noReference = rationalJPEG(little: true, aperture: [3, 7],
            latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
            source: jpegWithEXIFBlocks([northLittle, northBig]), donor: noReference, gpsChanges: .matchedLocation))
        let empty = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8]) + Data(count: 6)
        XCTAssertNoThrow(try EXIFOriginalDirectoryPreservation.merge(source: conflicting,
            donor: jpegWithEXIFBlocks([empty]), gpsChanges: .all), "A full GPS clear need not retain conflicting fields")
    }

    func testJPEGMultipleEXIFServiceWriteClearRematchAndFileUndo() async throws {
        for blockCount in [2, 3, 32] {
            try await assertJPEGMultipleEXIFServiceWriteClearRematchAndFileUndo(blockCount: blockCount)
        }
    }

    private func assertJPEGMultipleEXIFServiceWriteClearRematchAndFileUndo(blockCount: Int) async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("multi-exif-\(blockCount).jpg")
        try syntheticJPEG(at: source)
        var original = try Data(contentsOf: source)
        let primary = try XCTUnwrap(ExifNumericPreservation.exifRanges(original).first)
        let native = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]) + Data(count: 6)
            + Data("SECOND_CAMERA_BLOCK_MUST_SURVIVE".utf8)
        let secondary = jpegWithEXIFBlocks(Array(repeating: native, count: blockCount - 1))
        original.insert(contentsOf: secondary[2..<(secondary.count - 19)], at: primary.upperBound)
        try original.write(to: source)
        XCTAssertEqual(try ExifNumericPreservation.exifRanges(original).count, blockCount)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Test Author", email: "mail@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Test Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point],
            profile: profile, fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source],
            fileReplacementURLs: [source], outputDirectory: root)
        let result = try XCTUnwrap(results.first)
        guard case .success(let output?, _, _, _, true, .photo) = result.outcome else {
            return XCTFail("\(blockCount) EXIF blocks match failed: \(result.outcome)")
        }
        func verifyBlocks(_ url: URL) throws {
            let data = try Data(contentsOf: url)
            let ranges = try ExifNumericPreservation.exifRanges(data)
            XCTAssertEqual(ranges.count, blockCount)
            for range in ranges.dropFirst() {
                let preserved = data.subdata(in: range)
                XCTAssertEqual(preserved.subdata(in: 8..<native.count), native.subdata(in: 8..<native.count))
            }
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: url)
        }
        try verifyBlocks(output)
        try requireDownloadedImageFields(output, profile: profile, hasWritten: true, hasLocation: true)
        let undo = PhotoEditUndoBatch()
        try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: output,
            expectedFingerprint: result.sourceFingerprint, undoBatch: undo)
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                outputDirectory: root)
            guard case .success(let cleared, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("\(blockCount) EXIF blocks clear failed: \(scope)")
            }
            try verifyBlocks(cleared)
            try requireDownloadedImageFields(cleared, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            let rematched = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: cleared,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            try verifyBlocks(rematched)
            try requireDownloadedImageFields(rematched, profile: profile, hasWritten: true, hasLocation: true)
        }
        let report = await undo.undo()
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}

extension MediaAuditRegressionTests {
    func testHEIFEncodingHintExceptionDoesNotSkipUserMetadataOrChangedValues() throws {
        func metadata(_ name: String, _ value: Int) throws -> CGImageMetadata {
            let result = CGImageMetadataCreateMutable()
            let tag = try XCTUnwrap(CGImageMetadataTagCreate(kCGImageMetadataNamespaceTIFF,
                kCGImageMetadataPrefixTIFF, name as CFString, .string, String(value) as CFString))
            XCTAssertTrue(CGImageMetadataSetTagWithPath(result, nil, "tiff:\(name)" as CFString, tag))
            return result
        }
        let expected = try metadata("_YCbCrPositioning", 1), empty = CGImageMetadataCreateMutable()
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: empty))
        XCTAssertTrue(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected, in: empty,
            allowHEIFEncodingNormalization: true))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(expected,
            in: try metadata("_YCbCrPositioning", 2), allowHEIFEncodingNormalization: true))
        XCTAssertFalse(PhotoLibraryRenderedPhotoWriter.preservesMetadata(try metadata("Artist", 1),
            in: empty, allowHEIFEncodingNormalization: true))
    }

    func testHEIFExifLocationsSupportFileAndItemDataOffsetsAndRejectOutsidePayloads() throws {
        func bytes(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * (size - 1 - $0))) })
        }
        func box(_ type: String, _ payload: Data) -> Data {
            bytes(payload.count + 8, 4) + Data(type.utf8) + payload
        }
        let jpeg = rationalJPEG(little: true, aperture: [633985,100000],
            latitude: [45,1,40,1,12,1], direction: [1107164,3181])
        let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(jpeg).first)
        let tiff = jpeg.subdata(in: range), exif = bytes(0, 4) + tiff
        let fileType = box("ftyp", Data())
        for version in [0, 1, 2] {
            for itemData in [false, true] where !itemData || version != 0 {
                let idSize = version == 2 ? 4 : 2
                let infoEntry = box("infe", bytes(version == 2 ? 3 : 2, 1) + bytes(0, 3)
                    + bytes(12, idSize) + bytes(0, 2) + Data("Exif\0".utf8))
                let info = box("iinf", bytes(0, 4) + bytes(1, 2) + infoEntry)
                func locations(offset: Int) -> Data {
                    box("iloc", bytes(version, 1) + bytes(0, 3) + Data([0x44, 0x00])
                        + bytes(1, idSize) + bytes(12, idSize)
                        + (version == 0 ? Data() : bytes(itemData ? 1 : 0, 2))
                        + bytes(0, 2) + bytes(1, 2) + bytes(offset, 4) + bytes(exif.count, 4))
                }
                let preview = box("meta", bytes(0, 4) + info + locations(offset: 0))
                let offset = itemData ? 0 : fileType.count + preview.count + 8
                let meta = box("meta", bytes(0, 4) + info + locations(offset: offset)
                    + (itemData ? box("idat", exif) : Data()))
                let valid = fileType + meta + (itemData ? Data() : box("mdat", exif))
                let ranges = try ExifNumericPreservation.exifRanges(valid)
                XCTAssertEqual(ranges.count, 1)
                XCTAssertEqual(valid.subdata(in: try XCTUnwrap(ranges.first)), tiff)
                if !itemData {
                    let malformed = fileType + box("meta", bytes(0, 4) + info + locations(offset: 1)) + box("mdat", exif)
                    XCTAssertThrowsError(try ExifNumericPreservation.exifRanges(malformed))
                }
            }
        }
    }
}


extension MediaAuditRegressionTests {
    func testJPEGStaleSourceXMPDoesNotHideNewMetadataOrChangeImageSegments() throws {
        func segment(_ marker: UInt8, _ payload: Data) -> Data {
            let length = payload.count + 2
            return Data([0xff, marker, UInt8(length >> 8), UInt8(length & 255)]) + payload
        }
        let prefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        let old = segment(0xe1, prefix + Data("old tree".utf8))
        let fresh = segment(0xe1, prefix + Data("new contact and GPS tree".utf8))
        let unrelated = segment(0xe2, Data("ICC profile must remain".utf8))
        let scan = Data([0xff, 0xda, 0, 2, 5, 8, 13, 0xff, 0x00, 0xff, 0xd9])
        let start = Data([0xff, 0xd8])
        let source = start + old + unrelated + scan
        let output = start + fresh + unrelated + old + scan
        XCTAssertEqual(try JPEGCopiedXMPPreservation.removingStalePackets(source: source, output: output),
                       start + fresh + unrelated + scan)
        XCTAssertEqual(try JPEGCopiedXMPPreservation.removingStalePackets(source: source, output: source), source)
        let ambiguous = start + fresh + segment(0xe1, prefix + Data("another new tree".utf8)) + old + scan
        XCTAssertThrowsError(try JPEGCopiedXMPPreservation.removingStalePackets(source: source, output: ambiguous))
        XCTAssertThrowsError(try JPEGCopiedXMPPreservation.removingStalePackets(source: source,
            output: start + Data([0xff, 0xe1, 0xff, 0xff, 0])))
    }

    func testEXIFUserCommentTerminatorDoesNotDiscardTextOrWhitespace() throws {
        func signature(_ text: String) throws -> String {
            let tag = try XCTUnwrap(CGImageMetadataTagCreate(kCGImageMetadataNamespaceExif,
                kCGImageMetadataPrefixExif, "UserComment" as CFString, .string, text as CFString))
            return try XCTUnwrap(PNGEmbeddedXMPPolicy.semanticSignature(of: tag))
        }
        XCTAssertEqual(try signature("Comment\0"), try signature("Comment"))
        XCTAssertEqual(try signature("  \0\0"), try signature("  "))
        XCTAssertNotEqual(try signature("Comment \0"), try signature("Comment"))
        XCTAssertNotEqual(try signature("Before\0After"), try signature("Before"))
        XCTAssertNotEqual(try signature("Before\0After"), try signature("BeforeAfter"))
    }
}


extension MediaAuditRegressionTests {
    func testNativeEXIFPreservationErasesOnlyManagedFieldsAndReusesOwnedSpace() throws {
func bytes(_ n:Int,_ count:Int,_ little:Bool)->Data {Data((0..<count).map{UInt8(truncatingIfNeeded:n>>((little ? $0 : count-1-$0)*8))})}
func synthetic(little:Bool,shared:Bool=false,large:Bool=false)->Data {
    let author=Data("PRIVATE_AUTHOR_TO_ERASE\0".utf8),gps=Data("PRIVATE_GPS_TO_ERASE\0".utf8)
    var tiff=Data(little ? [0x49,0x49] : [0x4d,0x4d])+bytes(42,2,little)+bytes(8,4,little)
    func entry(_ tag:Int,_ type:Int,_ count:Int,_ slot:Int)->Data {bytes(tag,2,little)+bytes(type,2,little)+bytes(count,4,little)+bytes(slot,4,little)}
    let count=shared ? 3 : 2,authorOffset=8+2+count*12+4,gpsDirectory=authorOffset+author.count+(author.count%2),gpsPayload=gpsDirectory+18
    tiff.append(bytes(count,2,little))
    if shared {tiff.append(entry(0x010f,2,author.count,authorOffset))}
    tiff.append(entry(0x013b,2,author.count,authorOffset));tiff.append(entry(0x8825,4,1,gpsDirectory));tiff.append(Data(count:4))
    tiff.append(author);if author.count%2 != 0 {tiff.append(0)}
    tiff.append(bytes(1,2,little));tiff.append(entry(0x1b,7,gps.count,gpsPayload));tiff.append(Data(count:4));tiff.append(gps)
    tiff.append(Data("UNRECOGNIZED_ORIGINAL_TRAILING_DATA".utf8))
    if large {tiff.append(Data(count:65520-tiff.count))}
    return Data([0xff,0xd8,0xff,0xe1])+bytes(tiff.count+8,2,false)+Data("Exif\0\0".utf8)+tiff+Data([0xff,0xd9])
}
        for little in [true, false] {
            let raw = synthetic(little: little)
            // A replacement GPS directory exercises the owned footer and its
            // reuse/integrity checks. Clearing all fields needs no footer.
            let donor = rationalJPEG(little: !little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            var cleared = try EXIFOriginalDirectoryPreservation.merge(source: raw, donor: donor)
            XCTAssertNil(cleared.range(of: Data("PRIVATE_AUTHOR_TO_ERASE".utf8)))
            XCTAssertNil(cleared.range(of: Data("PRIVATE_GPS_TO_ERASE".utf8)))
            XCTAssertNotNil(cleared.range(of: Data("UNRECOGNIZED_ORIGINAL_TRAILING_DATA".utf8)))
            let size = cleared.count
            for _ in 0..<24 { cleared = try EXIFOriginalDirectoryPreservation.merge(source: cleared, donor: donor) }
            XCTAssertEqual(cleared.count, size)
            var corrupt = cleared; corrupt[corrupt.count - 3] ^= 1
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: corrupt, donor: donor))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: synthetic(little: little, shared: true), donor: donor))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: synthetic(little: little, large: true), donor: donor))
            var invalid = raw
            invalid.replaceSubrange(16..<20, with: bytes(0xffffff00, 4, little))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: invalid, donor: donor))
        }
    }

    func testNativeEXIFPreservesRepeatedOpaqueMakerNotesThroughWriteClearAndRematch() throws {
        for little in [true, false] {
            func bytes(_ value: Int, _ size: Int) -> Data {
                Data((0..<size).map { UInt8(truncatingIfNeeded:
                    value >> ((little ? $0 : size - 1 - $0) * 8)) })
            }
            func entry(_ tag: Int, _ type: Int, _ count: Int, _ slot: Int) -> Data {
                bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(slot, 4)
            }
            func jpeg(_ tiff: Data) -> Data {
                let length = tiff.count + 8
                return Data([0xff, 0xd8, 0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)])
                    + Data("Exif\0\0".utf8) + tiff + Data([0xff, 0xd9])
            }
            // Four distinct MakerNote entries, including inline and external
            // allocations, reproduce the structure of the reported phone JPEG.
            func source(tag: Int = 0x927c, secondType: Int = 7) -> Data {
                var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                    + bytes(42, 2) + bytes(8, 4)
                tiff.append(bytes(1, 2))
                tiff.append(entry(0x8769, 4, 1, 26)); tiff.append(Data(count: 4))
                tiff.append(bytes(4, 2))
                tiff.append(entry(tag, 7, 5, 80))
                tiff.append(entry(tag, secondType, secondType == 7 ? 4 : 1, 0x5e000000))
                tiff.append(entry(tag, 7, 9, 85))
                tiff.append(entry(tag, 7, 6, 94)); tiff.append(Data(count: 4))
                tiff.append(Data("ABCDE123456789uvwxyz".utf8))
                return tiff
            }
            let original = source()
            let donor = rationalJPEG(little: !little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            let emptyTIFF = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                + bytes(42, 2) + bytes(8, 4) + Data(count: 6)
            var current = jpeg(original)
            for _ in 0..<3 {
                current = try EXIFOriginalDirectoryPreservation.merge(source: current, donor: donor)
                let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(current).first)
                let merged = current.subdata(in: range)
                XCTAssertEqual(merged.subdata(in: 8..<original.count), original.subdata(in: 8..<original.count),
                    "Every MakerNote entry, its order, offsets and opaque bytes must stay unchanged")
                current = try EXIFOriginalDirectoryPreservation.merge(source: current, donor: jpeg(emptyTIFF))
                XCTAssertEqual(current, jpeg(original), "Clearing GPS must restore the unchanged native metadata")
            }
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: jpeg(source(tag: 0x8825)), donor: donor))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: jpeg(source(tag: 0x013b)), donor: donor))
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: jpeg(source(secondType: 4)), donor: donor))
        }
    }

    func testNativeEXIFArrayValuesRetainExactIntegersAndOrder() throws {
        func tag(_ values: NSArray, _ type: CGImageMetadataType = .arrayOrdered) throws -> CGImageMetadataTag {
            try XCTUnwrap(CGImageMetadataTagCreate(kCGImageMetadataNamespaceExif,
                kCGImageMetadataPrefixExif, "ISOSpeedRatings" as CFString, type, values))
        }
        func canonical(_ tag: CGImageMetadataTag) throws -> CGImageMetadataTag {
            let m = CGImageMetadataCreateMutable()
            XCTAssertTrue(CGImageMetadataSetTagWithPath(m, nil, "exif:ISOSpeedRatings" as CFString, tag))
            let packet = try XCTUnwrap(CGImageMetadataCreateXMPData(m, nil))
            let parsed = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet))
            return try XCTUnwrap(CGImageMetadataCopyTagWithPath(parsed, nil, "exif:ISOSpeedRatings" as CFString))
        }
        let original = try tag([NSNumber(value: 50), NSNumber(value: 100)])
        let expected = PNGEmbeddedXMPPolicy.semanticSignature(of: original)
        XCTAssertNotNil(expected)
        XCTAssertEqual(expected, try PNGEmbeddedXMPPolicy.semanticSignature(of: canonical(original)))
        XCTAssertNotEqual(expected, try PNGEmbeddedXMPPolicy.semanticSignature(of: tag([100, 50])))
        XCTAssertNotEqual(expected, try PNGEmbeddedXMPPolicy.semanticSignature(of: tag([50])))
        XCTAssertNil(try PNGEmbeddedXMPPolicy.semanticSignature(of: tag([NSNumber(value: true)])))
        XCTAssertNil(try PNGEmbeddedXMPPolicy.semanticSignature(of: tag([NSNumber(value: 1.23456789)])))
        let first = try tag(["first", "second"], .alternateArray)
        let reversed = try tag(["second", "first"], .alternateArray)
        XCTAssertNotEqual(PNGEmbeddedXMPPolicy.semanticSignature(of: first), PNGEmbeddedXMPPolicy.semanticSignature(of: reversed))
    }
}


extension MediaAuditRegressionTests {
    func testJPEGNativeMergeRetainsUnknownRationalFieldsOmittedByImageIO() throws {
        for little in [true, false] {
            var source = rationalJPEG(little: little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            source.replaceSubrange(52..<54, with: little ? [0xa1, 0xc7] : [0xc7, 0xa1])
            var donor = rationalJPEG(little: little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            XCTAssertThrowsError(try ExifNumericPreservation.restore(source: source, output: &donor, gpsChanges: .none))
            try ExifNumericPreservation.restore(source: source, output: &donor, gpsChanges: .none, restoringGPSOnly: true)
            var merged = try EXIFOriginalDirectoryPreservation.merge(source: source, donor: donor)
            let expected = merged
            try ExifNumericPreservation.restore(source: source, output: &merged, gpsChanges: .none)
            XCTAssertEqual(merged, expected)
        }
    }
}

extension MediaAuditRegressionTests {
    func testPublicRAWExportUndoDeletesOnlyLatestSidecarAndKeepsOriginalBytes() async throws {
        struct Manifest: Decodable { let samples: [Sample] }
        struct Sample: Decodable {
            let id: String
            let path: String
            let sha256: String
            let captureDate: String
        }
        guard let manifestPath = ProcessInfo.processInfo.environment["SHUTTERMAP_PUBLIC_RAW_MANIFEST"] else {
            throw XCTSkip("RAW export undo requires SHUTTERMAP_PUBLIC_RAW_MANIFEST")
        }
        let manifest = try JSONDecoder().decode(Manifest.self,
            from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        XCTAssertFalse(manifest.samples.isEmpty)
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for sample in manifest.samples {
            let external = URL(fileURLWithPath: sample.path)
            let originalBytes = try Data(contentsOf: external)
            XCTAssertEqual(SHA256.hash(data: originalBytes).map { String(format: "%02x", $0) }.joined(),
                sample.sha256.lowercased(), sample.id)
            let directory = root.appendingPathComponent(sample.id, isDirectory: true)
            let earlierDirectory = directory.appendingPathComponent("earlier", isDirectory: true)
            let latestDirectory = directory.appendingPathComponent("latest", isDirectory: true)
            for folder in [directory, earlierDirectory, latestDirectory] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let input = directory.appendingPathComponent(external.lastPathComponent)
            try originalBytes.write(to: input)
            let existing = input.deletingPathExtension().appendingPathExtension("xmp")
            let existingBytes = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Existing user sidecar"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
            try existingBytes.write(to: existing)
            // Camera reference dates retain the original EXIF subsecond precision.
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let date = try XCTUnwrap(formatter.date(from: sample.captureDate)
                ?? ISO8601DateFormatter().date(from: sample.captureDate), sample.id)
            let history = PhotoEditUndoHistory()
            var outputs: [URL] = []
            var outputBytes: [Data] = []
            for (index, outputDirectory) in [earlierDirectory, latestDirectory].enumerated() {
                let batch = PhotoEditUndoBatch()
                let point = LocationPoint(timestamp: date, latitude: index == 0 ? 35 : -33,
                    longitude: index == 0 ? 110 : -70, altitude: 7, horizontalAccuracy: 3,
                    source: .importedGPX)
                let profile = MetadataProfile(author: "RAW Undo \(index)", email: "raw\(index)@example.invalid",
                    website: "https://example.invalid/raw/\(index)", copyrightOverride: "RAW Copyright \(index)",
                    cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
                // The actual processing path must register its own sidecar with undo.
                let results = await PhotoMetadataService.shared.process(urls: [input], points: [point],
                    profile: profile, outputDirectory: outputDirectory,
                    exportedCopySourceURLs: [input], undoBatch: batch)
                guard case .success(let sidecar?, _, let parsedDate, let difference, let embedded, .rawPhoto)
                    = try XCTUnwrap(results.first, sample.id).outcome else {
                    return XCTFail("RAW export did not create a sidecar: \(sample.id)")
                }
                XCTAssertFalse(embedded, sample.id)
                XCTAssertEqual(parsedDate.timeIntervalSince(date), 0, accuracy: 0.001, sample.id)
                XCTAssertEqual(difference, 0, accuracy: 0.001, sample.id)
                XCTAssertEqual(sidecar, outputDirectory.appendingPathComponent(existing.lastPathComponent))
                let bytes = try Data(contentsOf: sidecar)
                let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(bytes as CFData), sample.id)
                for (path, expected) in [("dc:creator[0]", profile.author),
                    ("dc:rights[x-default]", profile.copyrightOverride),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?,
                        expected, "\(sample.id): \(path)")
                }
                XCTAssertEqual(batch.changeCount, 1, sample.id)
                history.register(batch)
                outputs.append(sidecar)
                outputBytes.append(bytes)
            }
            XCTAssertEqual(history.operationCount, 2, sample.id)
            let latest = await history.undo()
            XCTAssertEqual(latest.restoredCount, 1, "\(sample.id): \(latest.errors)")
            XCTAssertEqual(latest.remainingCount, 0, sample.id)
            XCTAssertTrue(latest.errors.isEmpty, sample.id)
            XCTAssertEqual(history.operationCount, 1, sample.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: outputs[1].path), sample.id)
            XCTAssertEqual(try Data(contentsOf: outputs[0]), outputBytes[0], sample.id)
            XCTAssertEqual(try Data(contentsOf: existing), existingBytes, sample.id)
            XCTAssertEqual(try Data(contentsOf: input), originalBytes, sample.id)
            let earlier = await history.undo()
            XCTAssertEqual(earlier.restoredCount, 1, "\(sample.id): \(earlier.errors)")
            XCTAssertTrue(earlier.errors.isEmpty, sample.id)
            XCTAssertFalse(history.hasChanges, sample.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: outputs[0].path), sample.id)
            XCTAssertEqual(try Data(contentsOf: existing), existingBytes, sample.id)
            XCTAssertEqual(try Data(contentsOf: input), originalBytes, sample.id)
            XCTAssertEqual(try Data(contentsOf: external), originalBytes, sample.id)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: earlierDirectory.path).isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: latestDirectory.path).isEmpty)
            print("RAW_UNDO_READBACK \(sample.id) \(external.pathExtension.uppercased())")
        }
    }

    func testRAWXMPContactFieldsSurviveNativeMetadataReadbackAndReserialization() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_789_043_696)
        let point = LocationPoint(timestamp: date, latitude: 35, longitude: 110,
            altitude: 7, horizontalAccuracy: 3, source: .importedGPX)
        let email = "raw+qa&contact@example.invalid"
        let website = "https://example.invalid/raw?one=1&two=2"
        for (index, values) in [(email, website), (email, ""), ("", website), ("", "")].enumerated() {
            let profile = MetadataProfile(author: "RAW & <Author>", email: values.0,
                website: values.1, copyrightOverride: "RAW Copyright © & <Original>",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
            let output = root.appendingPathComponent("contact-\(index).xmp")
            try RAWXMPWriter.write(to: output, point: point, captureDate: date, profile: profile)
            let original = try Data(contentsOf: output)
            let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(original as CFData))
            let normalized = try XCTUnwrap(CGImageMetadataCreateXMPData(metadata, nil))
            for packet in [original, normalized as Data] {
                let readback = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
                for (path, expected) in [("dc:creator[0]", profile.author),
                    ("dc:rights[x-default]", profile.copyrightOverride),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                    ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, path as CFString) as String?,
                        expected.isEmpty ? nil : expected, "variant \(index): \(path)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: output), original)
        }
    }
}

extension MediaAuditRegressionTests {
    func testSelectionRefreshInvalidatesOnlyOwnedVideoCacheAndKeepsPhotoSnapshot() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = PhotoLibraryTemporaryFileRegistry(batchDirectoryURL: root)
        let video = root.appendingPathComponent("cached.mov")
        let photo = root.appendingPathComponent("cached.jpg")
        let oldVideo = Data("previous video version".utf8), photoBytes = Data("retained photo snapshot".utf8)
        try oldVideo.write(to: video); try photoBytes.write(to: photo)
        registry.register(video); registry.register(photo)
        XCTAssertFalse(PhotoLibrarySelectionRefreshPolicy.invalidateVideoCache(mediaKind: .photo,
            sourceURL: photo, registry: registry))
        XCTAssertEqual(try Data(contentsOf: photo), photoBytes)
        XCTAssertTrue(PhotoLibrarySelectionRefreshPolicy.invalidateVideoCache(mediaKind: .video,
            sourceURL: video, registry: registry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
        XCTAssertTrue(registry.registeredURLs.contains(video), "The deferred URL remains owned for re-download")
        try Data("fresh downloaded version".utf8).write(to: video)
        XCTAssertNotEqual(try Data(contentsOf: video), oldVideo)
        XCTAssertEqual(try Data(contentsOf: photo), photoBytes)
        for kind: TaggedMediaKind in [.photo, .rawPhoto, .video] {
            XCTAssertEqual(PhotoLibrarySelectionRefreshPolicy.needsPhotoBytes(mediaKind: kind,
                hasCachedFile: true, copyUnavailable: false), kind == .photo)
            XCTAssertFalse(PhotoLibrarySelectionRefreshPolicy.needsPhotoBytes(mediaKind: kind,
                hasCachedFile: false, copyUnavailable: true))
        }
    }

    func testReadableProviderCopyDoesNotRequireUnavailableLibrarySnapshot() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("provider.jpg")
        try syntheticJPEG(at: source)
        let original = try Data(contentsOf: source)
        let allowsProvider = PhotoLibrarySelectionRefreshPolicy.allowsProviderOnlyCopy(
            hasLibraryVersion: false, hasReadableProviderFile: true, mediaKind: .photo)
        XCTAssertTrue(allowsProvider)
        // An established library snapshot never receives this import-only
        // eligibility, even if its version later becomes stale or unavailable.
        XCTAssertFalse(PhotoLibrarySelectionRefreshPolicy.allowsProviderOnlyCopy(
            hasLibraryVersion: true, hasReadableProviderFile: true, mediaKind: .photo))
        XCTAssertFalse(PhotoLibrarySelectionRefreshPolicy.allowsProviderOnlyCopy(
            hasLibraryVersion: false, hasReadableProviderFile: false, mediaKind: .video))
        XCTAssertFalse(PhotoLibrarySelectionRefreshPolicy.allowsProviderOnlyCopy(
            hasLibraryVersion: false, hasReadableProviderFile: true, mediaKind: .rawPhoto))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 35, longitude: 110,
            altitude: 4, horizontalAccuracy: 3, source: .importedGPX)
        let profile = MetadataProfile(author: "Provider Copy", email: "copy@example.invalid",
            website: "https://example.invalid", copyrightOverride: "Provider Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let routing: [URL: PhotoLibraryCopySource] = allowsProvider ? [:]
            : [source: PhotoLibraryCopySource(identifier: "inaccessible-picker-identifier", modificationDate: nil)]
        let batch = PhotoEditUndoBatch()
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], knownMediaKinds: [source: .photo],
            preferFallbackCaptureDates: [source], outputDirectory: root, exportedCopySourceURLs: [source],
            libraryCopySources: routing, undoBatch: batch)
        guard case .success(let output?, _, _, _, true, .photo) = try XCTUnwrap(results.first).outcome else {
            return XCTFail("Readable provider representation must export without fetching its inaccessible PHAsset")
        }
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "dc:creator[0]" as CFString) as String?, profile.author)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let report = await batch.undo()
        XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    #if os(iOS)
    func testLibraryVideoSelectionVersionSupportsUpdateClearUndoAndExport() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1",
            "Opt-in owned simulator PhotoKit test")
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertTrue(status == .authorized || status == .limited)
        guard status == .authorized || status == .limited else { return }
        let root = try temporaryRoot()
        let source = try ReviewSampleTestResources.videoURL()
        let original = try Data(contentsOf: source)
        let holder = UndoTestAssetIdentifier()
        try await PHPhotoLibrary.shared().performChanges {
            holder.value = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: source)?
                .placeholderForCreatedAsset?.localIdentifier
        }
        let identifier = try XCTUnwrap(holder.value)
        addTeardownBlock {
            let identifiers = Set([identifier, holder.value].compactMap { $0 })
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            try? FileManager.default.removeItem(at: root)
        }
        let opened = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
        let date = opened.captureDate ?? Date()
        let point = LocationPoint(timestamp: date, latitude: 35, longitude: 110,
            altitude: 4, horizontalAccuracy: 3, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let update = PhotoEditUndoBatch()
        let replacement = PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: identifier,
            taggedURL: nil, point: point, mediaKind: .video,
            expectedModificationDate: opened.modificationDate, metadataProfile: profile)
        let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([replacement], undoBatch: update)
        guard case .locationOnly = outcomes[replacement.resultID] else { return XCTFail("\(outcomes)") }
        print("LIBRARY_VIDEO_SELECTION_STAGE location-update-complete")
        // A stop arriving after commit must not prevent the lightweight refresh.
        let refreshed = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
        }.value
        let current = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject)
        XCTAssertEqual(refreshed.modificationDate, current.modificationDate)
        XCTAssertEqual(refreshed.captureDate, opened.captureDate)
        let fingerprint = try PhotoSourceFingerprint.capture(at: source)
        func verifyFileAndLocation(_ expected: CLLocation?) async throws {
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject)
            XCTAssertEqual(asset.localIdentifier, identifier)
            if let expected {
                let location = try XCTUnwrap(asset.location)
                XCTAssertEqual(location.coordinate.latitude, expected.coordinate.latitude, accuracy: 0.000001)
                XCTAssertEqual(location.coordinate.longitude, expected.coordinate.longitude, accuracy: 0.000001)
            } else {
                XCTAssertNil(asset.location)
            }
            let resource = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .video })
            let currentFingerprint = try await PhotoSourceFingerprint.capture(resource: resource)
            XCTAssertEqual(currentFingerprint, fingerprint)
        }
        for scope: PhotoMetadataClearScope in [.location, .all] {
            let clear = PhotoEditUndoBatch()
            let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
            let cleared = await PhotoLibrarySaver.clearInformation(assetIdentifier: identifier, scope: scope,
                expectedModificationDate: version.modificationDate, undoBatch: clear, beforeReplacement: {
                    XCTFail("Clearing only the Photos location must never ask to replace or delete this video")
                    throw CancellationError()
                })
            // Collect an unexpected committed replacement before failing the verification.
            holder.value = clear.replacementIdentifiers[identifier] ?? identifier
            guard case .success(let summary) = cleared else { return XCTFail("Refreshed selection could not clear: \(cleared)") }
            XCTAssertTrue(summary.hadLocation)
            XCTAssertFalse(summary.hadWrittenInformation)
            XCTAssertTrue(clear.replacementIdentifiers.isEmpty)
            try await verifyFileAndLocation(nil)
            let undo = await clear.undo()
            XCTAssertEqual(undo.restoredCount, 1, "\(undo.errors)")
            XCTAssertTrue(undo.errors.isEmpty)
            XCTAssertTrue(undo.libraryIdentifierChanges.isEmpty)
            try await verifyFileAndLocation(PhotoLibraryLocationFactory.location(for: point))
            print("LIBRARY_VIDEO_SELECTION_STAGE \(scope.rawValue) clear-and-undo-same-asset-and-bytes")
        }
        let restoredIdentifier = identifier
        let restored = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
        let output = try await PhotoLibraryAssetReplacement.exportCopy(identifier: restoredIdentifier,
            expectedModificationDate: restored.modificationDate, point: point, profile: profile, outputDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.photo.path))
        print("LIBRARY_VIDEO_SELECTION_STAGE export-complete")
        let downloaded = root.appendingPathComponent("refreshed-video.mov")
        try await PhotoLibraryVideoCopyLoader.load(assetIdentifier: restoredIdentifier, to: downloaded, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: downloaded), original)
        do {
            _ = try await PhotoLibraryAssetReplacement.exportCopy(identifier: restoredIdentifier,
                expectedModificationDate: restored.modificationDate.addingTimeInterval(-10),
                point: point, profile: profile, outputDirectory: root)
            XCTFail("A real version conflict must never fall back to a provider copy")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: source), original)
        print("LIBRARY_VIDEO_SELECTION_STAGE original-bytes-and-version-conflict-verified")
    }

    func testLibraryVideoEmbeddedGPSRequiresConfirmedReplacementAndRestoresOriginal() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1",
            "Opt-in owned simulator PhotoKit test")
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertEqual(status, .authorized)
        guard status == .authorized else { return }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try ReviewSampleTestResources.videoURL()
        let point = LocationPoint(timestamp: Date(timeIntervalSince1970: 1_800_000_000), latitude: 35, longitude: 110,
            altitude: 4, horizontalAccuracy: 3, source: .importedGPX)
        let profile = MetadataProfile(author: "PhotoKit fixture", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: true, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let tagged = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: "embedded-gps.mov", point: point, captureDate: point.timestamp,
            profile: profile, outputDirectory: root)
        let original = try PhotoSourceFingerprint.capture(at: tagged)
        let before = try await PhotoMetadataService.shared.inspectVideoInformation(sourceURL: tagged, scope: .all)
        XCTAssertTrue(before.hadLocation && before.hadWrittenInformation)
        let holder = UndoTestAssetIdentifier()
        try await PHPhotoLibrary.shared().performChanges {
            holder.value = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tagged)?.placeholderForCreatedAsset?.localIdentifier
        }
        let identifier = try XCTUnwrap(holder.value)
        addTeardownBlock {
            let ids = Set([identifier, holder.value].compactMap { $0 })
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
            if assets.count > 0 { try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) } }
        }
        let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
        let batch = PhotoEditUndoBatch()
        let cancelled = await PhotoLibrarySaver.clearInformation(assetIdentifier: identifier, scope: .location,
            expectedModificationDate: version.modificationDate, undoBatch: batch,
            beforeReplacement: { throw CancellationError() })
        guard case .failure = cancelled else { return XCTFail("Cancelled deletion must not be committed") }
        XCTAssertFalse(batch.hasChanges)
        XCTAssertEqual(try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier).modificationDate, version.modificationDate)

        let confirmation = expectation(description: "Actual embedded GPS rewrite requests confirmation once")
        let cleared = await PhotoLibrarySaver.clearInformation(assetIdentifier: identifier, scope: .location,
            expectedModificationDate: version.modificationDate, undoBatch: batch, beforeReplacement: { confirmation.fulfill() })
        holder.value = batch.replacementIdentifiers[identifier] ?? identifier
        guard case .success = cleared else { return XCTFail("Could not clear embedded GPS: \(cleared)") }
        await fulfillment(of: [confirmation], timeout: 2)
        let replacement = try XCTUnwrap(batch.replacementIdentifiers[identifier])
        let clearedFile = root.appendingPathComponent("readback.mov")
        try await PhotoLibraryVideoCopyLoader.load(assetIdentifier: replacement, to: clearedFile, progress: { _ in })
        let after = try await PhotoMetadataService.shared.inspectVideoInformation(sourceURL: clearedFile, scope: .all)
        XCTAssertFalse(after.hadLocation)
        XCTAssertTrue(after.hadWrittenInformation, "Clearing GPS must preserve the author")
        let undo = await batch.undo()
        holder.value = undo.libraryIdentifierChanges[replacement] ?? replacement
        XCTAssertEqual(undo.restoredCount, 1, "\(undo.errors)")
        XCTAssertTrue(undo.errors.isEmpty)
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [try XCTUnwrap(holder.value)], options: nil).firstObject)
        let resource = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .video })
        let restored = try await PhotoSourceFingerprint.capture(resource: resource)
        XCTAssertEqual(restored, original)
        print("LIBRARY_VIDEO_EMBEDDED_GPS confirmed-replacement-kept-author-and-restored-bytes")
    }
    #endif
}

extension MediaAuditRegressionTests {
    private struct DownloadedMediaFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    private nonisolated func requireDownloadedMedia(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw DownloadedMediaFailure(message: message) }
    }
    private func downloadedFileHash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
    }
    private struct DownloadedVideoContent {
        let duration: Double
        let tracks: [String]
    }
    private func downloadedFormatValue(_ value: Any) throws -> String {
        if let data = value as? Data {
            return "data:\(data.count):\(Data(SHA256.hash(data: data)).base64EncodedString())"
        }
        if let text = value as? String { return "text:\(text.utf8.count):\(text)" }
        if let number = value as? NSNumber { return "number:\(number.stringValue)" }
        if let array = value as? [Any] { return try "[" + array.map(downloadedFormatValue).joined(separator: ";") + "]" }
        if let dictionary = value as? [String: Any] {
            return try "{" + dictionary.keys.sorted().map {
                "\($0):\(try downloadedFormatValue(dictionary[$0]!))"
            }.joined(separator: ";") + "}"
        }
        throw DownloadedMediaFailure(message: "Cannot independently compare format extension \(type(of: value))")
    }
    private func downloadedVideoContent(_ url: URL) async throws -> DownloadedVideoContent {
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        try requireDownloadedMedia(duration.isFinite && duration > 0, "Invalid duration: \(url.lastPathComponent)")
        var signatures: [String] = []
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            try requireDownloadedMedia(reader.canAdd(output), "Cannot read original encoded track \(track.mediaType)")
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? DownloadedMediaFailure(message: "Reader did not start") }
            var digest = SHA256(), count = 0
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let buffer = CMSampleBufferGetDataBuffer(sample) else {
                    try requireDownloadedMedia(CMSampleBufferGetNumSamples(sample) == 0, "Missing compressed sample bytes")
                    continue
                }
                var bytes = Data(count: CMBlockBufferGetDataLength(buffer))
                if !bytes.isEmpty {
                    let status = bytes.withUnsafeMutableBytes {
                        CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                    }
                    try requireDownloadedMedia(status == kCMBlockBufferNoErr, "Cannot copy compressed sample bytes")
                }
                digest.update(data: bytes)
                count += CMSampleBufferGetNumSamples(sample)
            }
            guard reader.status == .completed else {
                throw reader.error ?? DownloadedMediaFailure(message: "Compressed sample read did not complete")
            }
            let descriptions = try await track.load(.formatDescriptions)
            let formats = try descriptions.map { description in
                let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
                // Encoded samples alone cannot detect loss of HDR color data,
                // alpha interpretation or the second eye of spatial video.
                let keys = ["BitsPerComponent", "CVFieldCount", "CVImageBufferColorPrimaries",
                    "CVImageBufferTransferFunction", "CVImageBufferYCbCrMatrix", "FullRangeVideo",
                    "ContainsAlphaChannel", "AlphaChannelMode", "HasLeftStereoEyeView", "HasRightStereoEyeView",
                    "HorizontalDisparityAdjustment", "HorizontalFieldOfView", "ProjectionKind",
                    "StereoCameraBaseline", "SampleDescriptionExtensionAtoms", "MetadataKeyTable"]
                let retained = Dictionary(uniqueKeysWithValues: keys.compactMap { key in extensions[key].map { (key, $0) } })
                return "\(CMFormatDescriptionGetMediaSubType(description)):\(try downloadedFormatValue(retained))"
            }
            let transform = try await track.load(.preferredTransform)
            let size = try await track.load(.naturalSize)
            signatures.append("\(track.mediaType.rawValue)|\(formats)|\(transform)|\(size)|\(count)|\(Data(digest.finalize()).base64EncodedString())")
        }
        try requireDownloadedMedia(!signatures.isEmpty, "Video contains no readable tracks")
        return DownloadedVideoContent(duration: duration, tracks: signatures.sorted())
    }
    private func requireDownloadedVideoContent(_ output: URL, matches baseline: DownloadedVideoContent) async throws {
        let current = try await downloadedVideoContent(output)
        try requireDownloadedMedia(abs(current.duration - baseline.duration) < 0.001, "Output duration changed")
        try requireDownloadedMedia(current.tracks == baseline.tracks, "Output encoded samples, tracks or transform changed")
    }
    private func requireDownloadedVideoFields(_ url: URL, profile: MetadataProfile,
                                             hasWritten: Bool, hasLocation: Bool) async throws {
        let items = try await downloadedAllVideoMetadata(url)
        let packet = try VideoXMPBox.read(at: url)
        let xmp = packet.flatMap { CGImageMetadataCreateFromXMPData($0 as CFData) }
        let expected: [(VideoWrittenMetadata.Field, String, String)] = [
            (.author, profile.author, "dc:creator[0]"),
            (.copyright, profile.copyrightOverride, "dc:rights[x-default]"),
            (.email, profile.email, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork"),
            (.website, profile.website, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork")]
        for (field, value, path) in expected {
            var actual: [String] = []
            for item in items where VideoWrittenMetadata.field(for: item.identifier) == field {
                if let text = try await item.load(.stringValue), !text.isEmpty { actual.append(text) }
            }
            if let xmp, let text = CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?, !text.isEmpty {
                actual.append(text)
            }
            try requireDownloadedMedia(hasWritten ? !actual.isEmpty && actual.allSatisfy { $0 == value } : actual.isEmpty,
                "Incorrect \(field) after write/clear: \(actual)")
        }
        let actualLocation = items.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) }
            || xmp.flatMap { CGImageMetadataCopyTagWithPath($0, nil, "exif:GPSLatitude" as CFString) } != nil
        try requireDownloadedMedia(actualLocation == hasLocation, "Location presence did not follow selected clear scope")
    }
    private func downloadedAllVideoMetadata(_ url: URL) async throws -> [AVMetadataItem] {
        let asset = AVURLAsset(url: url)
        var items = try await asset.load(.metadata)
        for track in try await asset.load(.tracks) {
            for format in try await track.load(.availableMetadataFormats) {
                items.append(contentsOf: try await track.loadMetadata(for: format))
            }
        }
        return items
    }
    private func downloadedNonTargetMetadata(_ url: URL) async throws -> [String] {
        var values: [String] = []
        for item in try await downloadedAllVideoMetadata(url) {
            guard let identifier = item.identifier,
                  VideoWrittenMetadata.field(for: identifier) == nil,
                  !VideoMetadataRetentionPolicy.isLocationIdentifier(identifier) else { continue }
            if let value = try await item.load(.stringValue) { values.append(identifier.rawValue + "|" + value) }
        }
        return values.sorted()
    }
    private func requireDownloadedImageFields(_ url: URL, profile: MetadataProfile,
                                             hasWritten: Bool, hasLocation: Bool) throws {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(image, 0, nil) else {
            throw DownloadedMediaFailure(message: "Cannot read written image metadata")
        }
        for (path, value) in [("dc:creator[0]", profile.author), ("dc:rights[x-default]", profile.copyrightOverride),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)] {
            let actual = CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String? ?? ""
            try requireDownloadedMedia(actual == (hasWritten ? value : ""), "Incorrect still-image field: \(path)")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
        let gps = properties?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        try requireDownloadedMedia((gps?[kCGImagePropertyGPSLatitude] != nil) == hasLocation,
            "Still-image GPS did not follow selected clear scope")
    }

    func testDownloadedVideoCorpusWriteClearRematchAndUndo() async throws {
        guard let path = ProcessInfo.processInfo.environment["SHUTTERMAP_DOWNLOADED_VIDEO_CORPUS"] else {
            throw XCTSkip("Requires original downloaded video corpus")
        }
        let corpus = URL(fileURLWithPath: path, isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: corpus,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
        let sources = try enumerator.compactMap { item -> URL? in
            guard let url = item as? URL, ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            return url
        }.sorted { $0.path < $1.path }
        try requireDownloadedMedia(!sources.isEmpty, "Enabled downloaded corpus contains no MOV/MP4/M4V")
        // These are format-writer checks. A fixed date deliberately avoids
        // claiming that external video capture-date matching was tested here.
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "下载测试 & Author", email: "video+qa@example.invalid",
            website: "https://example.invalid/video?one=1&two=2", copyrightOverride: "© 2026 Video QA",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for external in sources {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let originalHash = try downloadedFileHash(external)
            var stage = "original encoded tracks", failure: String?
            do {
                let baseline = try await downloadedVideoContent(external)
                let source = root.appendingPathComponent(external.lastPathComponent)
                try FileManager.default.copyItem(at: external, to: source)
                let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
                try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
                let history = PhotoEditUndoHistory()
                stage = "initial match and write"
                let first = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                    fallbackCaptureDates: [source: date], knownMediaKinds: [source: .video], preferFallbackCaptureDates: [source],
                    fileReplacementURLs: [source], outputDirectory: outputDirectory)
                let result = try XCTUnwrap(first.first)
                guard case .success(let written?, _, _, _, true, .video) = result.outcome else {
                    throw DownloadedMediaFailure(message: "Initial write rejected: \(result.outcome)")
                }
                try await requireDownloadedVideoContent(written, matches: baseline)
                try await requireDownloadedVideoFields(written, profile: profile, hasWritten: true, hasLocation: true)
                let firstUndo = PhotoEditUndoBatch()
                try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: written,
                    expectedFingerprint: result.sourceFingerprint, undoBatch: firstUndo)
                history.register(firstUndo)
                let writtenHash = try downloadedFileHash(source)
                for scope in PhotoMetadataClearScope.allCases {
                    stage = "clear \(scope)"
                    let clearResults = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                        knownMediaKinds: [source: .video], fileReplacementURLs: [source], outputDirectory: outputDirectory)
                    let clearResult = try XCTUnwrap(clearResults.first)
                    guard case .success(let cleared, .video) = clearResult.outcome else {
                        throw DownloadedMediaFailure(message: "Clear rejected: \(clearResult.outcome)")
                    }
                    try await requireDownloadedVideoContent(cleared, matches: baseline)
                    try await requireDownloadedVideoFields(cleared, profile: profile,
                        hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
                    if scope == .all, ["mp4", "m4v"].contains(source.pathExtension.lowercased()) {
                        let bytes = try Data(contentsOf: cleared, options: .mappedIfSafe)
                        for value in [profile.author, profile.email, profile.website, profile.copyrightOverride] {
                            try requireDownloadedMedia(bytes.range(of: Data(value.utf8)) == nil,
                                "Cleared value remains in an inactive movie header or XMP packet: \(value)")
                        }
                    }
                    let clearHash = try downloadedFileHash(cleared)
                    let clearUndo = PhotoEditUndoBatch()
                    try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: cleared,
                        expectedFingerprint: clearResult.sourceFingerprint, undoBatch: clearUndo)
                    history.register(clearUndo)
                    stage = "rematch after \(scope)"
                    let rematch = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
                        fallbackCaptureDates: [source: date], knownMediaKinds: [source: .video], preferFallbackCaptureDates: [source],
                        fileReplacementURLs: [source], outputDirectory: outputDirectory)
                    let rematchResult = try XCTUnwrap(rematch.first)
                    guard case .success(let rewritten?, _, _, _, true, .video) = rematchResult.outcome else {
                        throw DownloadedMediaFailure(message: "Rematch rejected: \(rematchResult.outcome)")
                    }
                    try await requireDownloadedVideoContent(rewritten, matches: baseline)
                    try await requireDownloadedVideoFields(rewritten, profile: profile, hasWritten: true, hasLocation: true)
                    let rematchUndo = PhotoEditUndoBatch()
                    try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: rewritten,
                        expectedFingerprint: rematchResult.sourceFingerprint, undoBatch: rematchUndo)
                    history.register(rematchUndo)
                    stage = "undo rematch and clear \(scope)"
                    let undoRematch = await history.undo()
                    try requireDownloadedMedia(undoRematch.restoredCount == 1 && undoRematch.errors.isEmpty,
                        "Undo rematch failed: \(undoRematch.errors)")
                    try requireDownloadedMedia(try downloadedFileHash(source) == clearHash, "Undo rematch did not restore exact cleared bytes")
                    let undoClear = await history.undo()
                    try requireDownloadedMedia(undoClear.restoredCount == 1 && undoClear.errors.isEmpty,
                        "Undo clear failed: \(undoClear.errors)")
                    try requireDownloadedMedia(try downloadedFileHash(source) == writtenHash, "Undo clear did not restore exact written bytes")
                }
                stage = "undo initial write"
                let undoFirst = await history.undo()
                try requireDownloadedMedia(undoFirst.restoredCount == 1 && undoFirst.errors.isEmpty && !history.hasChanges,
                    "Undo initial write failed: \(undoFirst.errors)")
                try requireDownloadedMedia(try downloadedFileHash(source) == originalHash, "Undo did not restore imported video bytes")
            } catch { failure = error.localizedDescription }
            let originalUnchanged = (try? downloadedFileHash(external)) == originalHash
            if !originalUnchanged { failure = [failure, "Downloaded original changed"].compactMap { $0 }.joined(separator: "; ") }
            let receipt: [String: Any] = ["file": external.path, "sha256": originalHash, "stage": stage,
                "status": failure == nil ? "passed" : "failed", "originalUnchanged": originalUnchanged,
                "fixedWriterDate": true, "error": failure ?? ""]
            print("DOWNLOADED_VIDEO_RESULT " + String(decoding: try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]), as: UTF8.self))
            if let failure { XCTFail("\(external.lastPathComponent) / \(stage): \(failure)") }
        }
    }

    func testDownloadedLivePhotoPairRetainsPairingThroughWriteAndClear() async throws {
        guard let imagePath = ProcessInfo.processInfo.environment["SHUTTERMAP_DOWNLOADED_LIVE_PHOTO_IMAGE"],
              let videoPath = ProcessInfo.processInfo.environment["SHUTTERMAP_DOWNLOADED_LIVE_PHOTO_VIDEO"] else {
            throw XCTSkip("Requires original downloaded Live Photo image and paired video")
        }
        let image = URL(fileURLWithPath: imagePath), video = URL(fileURLWithPath: videoPath)
        let imageHash = try downloadedFileHash(image), videoHash = try downloadedFileHash(video)
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        defer {
            XCTAssertEqual(try? downloadedFileHash(image), imageHash)
            XCTAssertEqual(try? downloadedFileHash(video), videoHash)
        }
        try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: image, video: video)
        let videoBaseline = try await downloadedVideoContent(video)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "实况测试 & Author", email: "live+qa@example.invalid",
            website: "https://example.invalid/live?a=1&b=2", copyrightOverride: "© 2026 Live QA",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let writtenImage = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: image,
            originalFilename: image.lastPathComponent, point: point, captureDate: date, profile: profile, outputDirectory: root)
        let writtenVideo = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: video,
            originalFilename: video.lastPathComponent, point: point, captureDate: date, profile: profile, outputDirectory: root)
        try PhotoLibraryImagePreservation.verify(sourceURL: image, outputURL: writtenImage)
        try await requireDownloadedVideoContent(writtenVideo, matches: videoBaseline)
        try requireDownloadedImageFields(writtenImage, profile: profile, hasWritten: true, hasLocation: true)
        try await requireDownloadedVideoFields(writtenVideo, profile: profile, hasWritten: true, hasLocation: true)
        try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: writtenImage, video: writtenVideo)
        for scope in PhotoMetadataClearScope.allCases {
            let imageResults = await PhotoMetadataService.shared.clearLocations(urls: [writtenImage], scope: scope, outputDirectory: root)
            let imageResult = try XCTUnwrap(imageResults.first)
            guard case .success(let clearedImage, .photo) = imageResult.outcome else {
                return XCTFail("Downloaded Live still clear failed: \(scope) \(imageResult.outcome)")
            }
            let (clearedVideo, _) = try await PhotoMetadataService.shared.clearVideoInformation(sourceURL: writtenVideo,
                scope: scope, outputDirectory: root)
            try PhotoLibraryImagePreservation.verify(sourceURL: image, outputURL: clearedImage)
            try await requireDownloadedVideoContent(clearedVideo, matches: videoBaseline)
            try requireDownloadedImageFields(clearedImage, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            try await requireDownloadedVideoFields(clearedVideo, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: clearedImage, video: clearedVideo)
        }
        print("DOWNLOADED_LIVE_RESULT \(image.lastPathComponent) \(video.lastPathComponent) passed")
    }

    private nonisolated func generatedTrackMOV(in root: URL, writtenFields: Bool) async throws -> URL {
        let output = root.appendingPathComponent("generated-tracks.mov")
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        func item(_ identifier: AVMetadataIdentifier, _ text: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = text as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        writer.metadata = [item(.quickTimeMetadataTitle, "GLOBAL_RETAIN_TITLE"),
            item(.quickTimeMetadataCreationDate, "2023-11-14T22:13:20Z")]
        var inputs: [AVAssetWriterInput] = []
        var adaptors: [AVAssetWriterInputPixelBufferAdaptor] = []
        for index in 0..<2 {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
                AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]])
            input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 48, ty: 0)
            input.metadata = [item(.quickTimeMetadataLocationISO6709,
                index == 0 ? "+30.0000+120.0000+000.000/" : "+31.0000+121.0000+000.000/"),
                item(.quickTimeMetadataTitle, "TRACK_RETAIN_TITLE_\(index)")]
            if writtenFields {
                input.metadata += [item(.quickTimeMetadataAuthor, "TRACK_OLD_AUTHOR_SECRET"),
                    item(.quickTimeMetadataCopyright, "TRACK_OLD_COPYRIGHT_SECRET")]
            }
            try requireDownloadedMedia(writer.canAdd(input), "Cannot create generated video track")
            writer.add(input)
            inputs.append(input)
            adaptors.append(AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48]))
        }
        guard writer.startWriting() else { throw writer.error ?? DownloadedMediaFailure(message: "Writer did not start") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<4 {
            for index in inputs.indices {
                let deadline = Date().addingTimeInterval(10)
                while !inputs[index].isReadyForMoreMediaData {
                    try requireDownloadedMedia(Date() < deadline, "Generated video writer timed out")
                    try await Task.sleep(for: .milliseconds(5))
                }
                var optionalBuffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA,
                    nil, &optionalBuffer)
                try requireDownloadedMedia(status == kCVReturnSuccess, "Cannot create generated pixels")
                let buffer = try XCTUnwrap(optionalBuffer)
                CVPixelBufferLockBaseAddress(buffer, [])
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                for row in 0..<48 {
                    for column in 0..<64 {
                        let position = row * rowBytes + column * 4
                        bytes[position] = UInt8(frame * 30 + index * 20)
                        bytes[position + 1] = UInt8(column * 3)
                        bytes[position + 2] = UInt8(row * 4)
                        bytes[position + 3] = 255
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard adaptors[index].append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                    throw writer.error ?? DownloadedMediaFailure(message: "Cannot append generated frame")
                }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 4, timescale: 30))
        inputs.forEach { $0.markAsFinished() }
        await writer.finishWriting()
        try requireDownloadedMedia(writer.status == .completed, "Generated MOV did not finish")
        let asset = AVURLAsset(url: output)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable, "The fixture must be a real playable compressed movie")
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 2)
        for track in tracks {
            let tags = try await track.load(.metadata)
            XCTAssertTrue(tags.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) },
                "The fixture must reproduce native track GPS, not only movie-level metadata")
            XCTAssertEqual(tags.contains { VideoWrittenMetadata.field(for: $0.identifier) == .author }, writtenFields)
            let descriptions = try await track.load(.formatDescriptions)
            XCTAssertTrue(descriptions.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
        }
        return output
    }

    private func generatedMOVTiming(_ url: URL) async throws -> [String] {
        let asset = AVURLAsset(url: url)
        var tracks: [String] = []
        func time(_ value: CMTime) -> String { "\(value.value)/\(value.timescale)/\(value.flags.rawValue)/\(value.epoch)" }
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? DownloadedMediaFailure(message: "Timing reader did not start") }
            var samples: [String] = []
            while let sample = output.copyNextSampleBuffer() {
                samples.append("\(time(CMSampleBufferGetPresentationTimeStamp(sample)))|\(time(CMSampleBufferGetDecodeTimeStamp(sample)))|\(time(CMSampleBufferGetDuration(sample)))")
            }
            try requireDownloadedMedia(reader.status == .completed && !samples.isEmpty, "Cannot read generated sample timing")
            tracks.append(samples.joined(separator: ";"))
        }
        return tracks.sorted()
    }

    private func requireGeneratedMOVLocations(_ url: URL, expected: Set<String>) async throws {
        var locations: Set<String> = []
        for item in try await downloadedAllVideoMetadata(url)
            where VideoMetadataRetentionPolicy.isLocationIdentifier(item.identifier) {
            let value = try await item.load(.stringValue)
            locations.insert(try XCTUnwrap(value))
        }
        XCTAssertEqual(locations, expected, "Every global and track coordinate must follow the selected operation")
    }

    func testGeneratedMOVTrackGPSWriteReplacesEveryLocationAndRematches() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try await generatedTrackMOV(in: root, writtenFields: false)
        let original = try Data(contentsOf: source)
        let baseline = try await downloadedVideoContent(source)
        let timing = try await generatedMOVTiming(source)
        let retained = try await downloadedNonTargetMetadata(source)
        let point = LocationPoint(timestamp: Date(timeIntervalSince1970: 1_700_000_000), latitude: 40,
            longitude: 130, altitude: 0, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        var input = source
        for _ in 0..<2 {
            let results = await PhotoMetadataService.shared.process(urls: [input], points: [point], profile: profile,
                outputDirectory: root)
            guard case .success(let optionalOutput, let matched, let date, let difference, let embedded, let kind) = results.first?.outcome,
                  let output = optionalOutput else { return XCTFail("Generated MOV must export successfully: \(results)") }
            XCTAssertEqual(matched, point); XCTAssertEqual(date, point.timestamp)
            XCTAssertEqual(difference, 0); XCTAssertTrue(embedded); XCTAssertEqual(kind, .video)
            try await requireGeneratedMOVLocations(output, expected: ["+40.00000+130.00000+0.000/"])
            try await requireDownloadedVideoContent(output, matches: baseline)
            let outputTiming = try await generatedMOVTiming(output)
            let outputRetained = try await downloadedNonTargetMetadata(output)
            XCTAssertEqual(outputTiming, timing); XCTAssertEqual(outputRetained, retained)
            let bytes = try Data(contentsOf: output)
            for old in ["+30.0000+120.0000+000.000/", "+31.0000+121.0000+000.000/"] {
                XCTAssertNil(bytes.range(of: Data(old.utf8)), "Old GPS must not remain in an inactive header")
            }
            input = output
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testGeneratedMOVTrackAuthorRewriteAndClearPreserveMedia() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try await generatedTrackMOV(in: root, writtenFields: true)
        let original = try Data(contentsOf: source)
        let baseline = try await downloadedVideoContent(source)
        let timing = try await generatedMOVTiming(source)
        let retained = try await downloadedNonTargetMetadata(source)
        let point = LocationPoint(timestamp: Date(timeIntervalSince1970: 1_700_000_000), latitude: 40,
            longitude: 130, altitude: 0, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "New & Author", email: "new@example.invalid",
            website: "https://example.invalid/new", copyrightOverride: "New Copyright",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: source.lastPathComponent, point: point, captureDate: point.timestamp, profile: profile,
            outputDirectory: root)
        try await requireDownloadedVideoFields(written, profile: profile, hasWritten: true, hasLocation: true)
        try await requireGeneratedMOVLocations(written, expected: ["+40.00000+130.00000+0.000/"])
        for scope in PhotoMetadataClearScope.allCases {
            let (cleared, _) = try await PhotoMetadataService.shared.clearVideoInformation(sourceURL: written,
                scope: scope, outputDirectory: root)
            try await requireDownloadedVideoFields(cleared, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            try await requireDownloadedVideoContent(cleared, matches: baseline)
            let outputTiming = try await generatedMOVTiming(cleared)
            let outputRetained = try await downloadedNonTargetMetadata(cleared)
            XCTAssertEqual(outputTiming, timing); XCTAssertEqual(outputRetained, retained)
            for secret in ["TRACK_OLD_AUTHOR_SECRET", "TRACK_OLD_COPYRIGHT_SECRET"] {
                XCTAssertNil(try Data(contentsOf: cleared).range(of: Data(secret.utf8)))
            }
        }
        try await requireDownloadedVideoContent(written, matches: baseline)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testGeneratedMOVTrackScopedClearingPreservesUnselectedFields() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try await generatedTrackMOV(in: root, writtenFields: true)
        let original = try Data(contentsOf: source)
        let baseline = try await downloadedVideoContent(source)
        let timing = try await generatedMOVTiming(source)
        let retained = try await downloadedNonTargetMetadata(source)
        for scope in PhotoMetadataClearScope.allCases {
            let (cleared, summary) = try await PhotoMetadataService.shared.clearVideoInformation(sourceURL: source,
                scope: scope, outputDirectory: root)
            XCTAssertTrue(summary.hadLocation); XCTAssertTrue(summary.hadWrittenInformation)
            try await requireGeneratedMOVLocations(cleared, expected: scope.removesLocation ? [] :
                ["+30.0000+120.0000+000.000/", "+31.0000+121.0000+000.000/"])
            let tags = try await downloadedAllVideoMetadata(cleared)
            XCTAssertEqual(tags.contains { VideoWrittenMetadata.field(for: $0.identifier) == .author },
                !scope.removesWrittenInformation)
            XCTAssertEqual(tags.contains { VideoWrittenMetadata.field(for: $0.identifier) == .copyright },
                !scope.removesWrittenInformation)
            try await requireDownloadedVideoContent(cleared, matches: baseline)
            let outputTiming = try await generatedMOVTiming(cleared)
            let outputRetained = try await downloadedNonTargetMetadata(cleared)
            XCTAssertEqual(outputTiming, timing); XCTAssertEqual(outputRetained, retained)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testVideoTrackMetadataWriteClearAndNonTargetRetention() async throws {
        guard let path = ProcessInfo.processInfo.environment["SHUTTERMAP_TRACK_METADATA_VIDEO"] else {
            throw XCTSkip("Requires a real encoded video fixture with track-level metadata")
        }
        let source = URL(fileURLWithPath: path), root = try temporaryRoot()
        let originalHash = try downloadedFileHash(source)
        defer {
            try? FileManager.default.removeItem(at: root)
            XCTAssertEqual(try? downloadedFileHash(source), originalHash)
        }
        let playable = try await AVURLAsset(url: source).load(.isPlayable)
        XCTAssertTrue(playable)
        let before = try await downloadedAllVideoMetadata(source)
        XCTAssertTrue(before.contains { VideoWrittenMetadata.field(for: $0.identifier) == .author })
        let retained = try await downloadedNonTargetMetadata(source)
        XCTAssertTrue(retained.contains { $0.contains("TRACK_RETAIN_TITLE") })
        let baseline = try await downloadedVideoContent(source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.6, longitude: 126.5,
            altitude: 4, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Track First & Author", email: "track@example.invalid",
            website: "https://example.invalid/track", copyrightOverride: "© Track Metadata QA",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let (directClear, summary) = try await PhotoMetadataService.shared.clearVideoInformation(
            sourceURL: source, scope: .all, outputDirectory: root)
        XCTAssertTrue(summary.hadWrittenInformation)
        try await requireDownloadedVideoFields(directClear, profile: profile, hasWritten: false, hasLocation: false)
        try await requireDownloadedVideoContent(directClear, matches: baseline)
        let directlyClearedRetained = try await downloadedNonTargetMetadata(directClear)
        XCTAssertEqual(directlyClearedRetained, retained)
        let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: source.lastPathComponent, point: point, captureDate: date, profile: profile,
            outputDirectory: root)
        try await requireDownloadedVideoFields(written, profile: profile, hasWritten: true, hasLocation: true)
        try await requireDownloadedVideoContent(written, matches: baseline)
        for scope in PhotoMetadataClearScope.allCases {
            let (cleared, _) = try await PhotoMetadataService.shared.clearVideoInformation(
                sourceURL: written, scope: scope, outputDirectory: root)
            try await requireDownloadedVideoFields(cleared, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            try await requireDownloadedVideoContent(cleared, matches: baseline)
            let clearedRetained = try await downloadedNonTargetMetadata(cleared)
            XCTAssertEqual(clearedRetained, retained)
        }
        let renamedProfile = MetadataProfile(author: "Track Second Longer & Author", email: profile.email,
            website: profile.website, copyrightOverride: profile.copyrightOverride,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let renamed = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: written,
            originalFilename: source.lastPathComponent, point: point, captureDate: date, profile: renamedProfile,
            outputDirectory: root)
        try await requireDownloadedVideoFields(renamed, profile: renamedProfile, hasWritten: true, hasLocation: true)
        let (cleared, _) = try await PhotoMetadataService.shared.clearVideoInformation(
            sourceURL: renamed, scope: .all, outputDirectory: root)
        try await requireDownloadedVideoContent(cleared, matches: baseline)
        try await requireDownloadedVideoFields(cleared, profile: profile, hasWritten: false, hasLocation: false)
        let renamedThenClearedRetained = try await downloadedNonTargetMetadata(cleared)
        XCTAssertEqual(renamedThenClearedRetained, retained)
        let bytes = try Data(contentsOf: cleared)
        for value in ["TRACK_OLD_AUTHOR_SECRET", "TRACK_OLD_COPYRIGHT_SECRET", profile.author,
                      renamedProfile.author, profile.email, profile.website, profile.copyrightOverride] {
            XCTAssertNil(bytes.range(of: Data(value.utf8)), "Old value remains in an inactive header: \(value)")
        }
    }

    func testISOVideoMetadataRejectsDuplicateEmptyKeyTablesWithoutChangingFile() throws {
        func atom(_ kind: String, _ payload: Data) -> Data {
            let size = UInt32(payload.count + 8)
            return Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
                + Data(kind.utf8) + payload
        }
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("duplicate-keys.mp4")
        let keys = atom("keys", Data(count: 8))
        let original = atom("ftyp", Data("isom0000isom".utf8))
            + atom("moov", atom("meta", Data(count: 4) + keys + keys))
            + atom("mdat", Data("preserve media".utf8))
        try original.write(to: file)
        XCTAssertThrowsError(try ISOVideoMetadataEditor.rewrite(at: file, point: nil, values: [:], clearScope: .all))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}

extension MediaAuditRegressionTests {
    func testJPEGGPSOnlyRationalRestorationPreservesLargeUnmanagedArraysAndRejectsInvalidGPS() throws {
        for little in [true, false] {
            func bytes(_ value: Int, _ size: Int) -> Data {
                Data((0..<size).map {
                    UInt8(truncatingIfNeeded: value >> ((little ? $0 : size - 1 - $0) * 8))
                })
            }
            func entry(_ tag: Int, _ type: Int, _ count: Int, _ offset: Int) -> Data {
                bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(offset, 4)
            }
            let newLatitude: [UInt32] = [46, 1, 2, 1, 3, 1]
            for count in [257, 1024] {
                let arrayOffset = 86
                var array = Data()
                for index in 0..<count {
                    array.append(bytes(0x12340000 + index, 4))
                    array.append(bytes(0x56780000 + index, 4))
                }
                let latitudeOffset = arrayOffset + array.count
                var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                tiff.append(bytes(42, 2)); tiff.append(bytes(8, 4))
                tiff.append(bytes(2, 2))
                tiff.append(entry(0x8769, 4, 1, 38))
                tiff.append(entry(0x8825, 4, 1, 56)); tiff.append(Data(count: 4))
                tiff.append(bytes(1, 2))
                tiff.append(entry(0xc7a1, 5, count, arrayOffset)); tiff.append(Data(count: 4))
                tiff.append(bytes(2, 2))
                tiff.append(entry(2, 5, 3, latitudeOffset))
                tiff.append(entry(17, 5, 1, latitudeOffset + 24)); tiff.append(Data(count: 4))
                XCTAssertEqual(tiff.count, arrayOffset)
                tiff.append(array)
                for word in [45, 1, 1, 1, 0, 1, 9, 7] { tiff.append(bytes(word, 4)) }
                let segmentLength = tiff.count + 8
                let source = Data([0xff, 0xd8, 0xff, 0xe1,
                    UInt8(segmentLength >> 8), UInt8(segmentLength & 255)])
                    + Data("Exif\0\0".utf8) + tiff + Data([0xff, 0xd9])
                let roundedDonor = rationalJPEG(little: !little, aperture: [111, 9],
                    latitude: newLatitude, direction: [100, 7])
                var restored = roundedDonor
                try ExifNumericPreservation.restore(source: source, output: &restored,
                    gpsChanges: .matchedLocation, restoringGPSOnly: true)
                XCTAssertEqual(restored, rationalJPEG(little: !little, aperture: [111, 9],
                    latitude: newLatitude, direction: [9, 7]),
                    "Only the unedited GPS direction should be restored")

                let merged = try EXIFOriginalDirectoryPreservation.merge(source: source, donor: restored)
                let mergedRange = try XCTUnwrap(ExifNumericPreservation.exifRanges(merged).first)
                let mergedTIFF = merged.subdata(in: mergedRange)
                XCTAssertEqual(mergedTIFF.subdata(in: arrayOffset..<latitudeOffset), array,
                    "The large unmanaged rational array must retain every original word")
                XCTAssertEqual(mergedTIFF.subdata(in: 38..<56), tiff.subdata(in: 38..<56),
                    "Its original EXIF entry and absolute payload offset must remain unchanged")
                var readback = merged
                try ExifNumericPreservation.restore(source: restored, output: &readback,
                    gpsChanges: .none, restoringGPSOnly: true)
                XCTAssertEqual(readback, merged, "The merged GPS must already contain the exact requested values")

                let sourceRange = try XCTUnwrap(ExifNumericPreservation.exifRanges(source).first)
                // The GPS latitude value must not alias an IFD table or point
                // outside the EXIF allocation, even with an unrelated large array.
                for invalidOffset in [8, 0xffffff00] {
                    var invalid = source
                    invalid.replaceSubrange((sourceRange.lowerBound + 66)..<(sourceRange.lowerBound + 70),
                        with: bytes(invalidOffset, 4))
                    var unchanged = roundedDonor
                    XCTAssertThrowsError(try ExifNumericPreservation.restore(source: invalid,
                        output: &unchanged, gpsChanges: .matchedLocation, restoringGPSOnly: true))
                    XCTAssertEqual(unchanged, roundedDonor)
                }
            }
        }
    }

    func testJPEGClearAllNearEXIFCapacityErasesManagedValuesWithoutGrowingOrChangingOtherBytes() throws {
        for little in [true, false] {
            func bytes(_ value: Int, _ size: Int) -> Data {
                Data((0..<size).map {
                    UInt8(truncatingIfNeeded: value >> ((little ? $0 : size - 1 - $0) * 8))
                })
            }
            func entry(_ tag: Int, _ type: Int, _ count: Int, _ offset: Int) -> Data {
                bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(offset, 4)
            }
            func jpeg(_ tiff: Data) -> Data {
                let length = tiff.count + 8
                return Data([0xff, 0xd8, 0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)])
                    + Data("Exif\0\0".utf8) + tiff + Data([0xff, 0xd9])
            }
            let author = Data("OLD_AUTHOR_TO_ERASE\0".utf8)
            let copyright = Data("OLD_COPYRIGHT_TO_ERASE\0".utf8)
            let gps = Data("OLD_GPS_METHOD_TO_ERASE\0".utf8)
            let unknown = Data("KEEP_UNKNOWN_NATIVE_METADATA_EXACTLY\0".utf8)
            for length in [65_520, 65_527] {
                var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                tiff.append(bytes(42, 2)); tiff.append(bytes(8, 4))
                tiff.append(Data(count: 54)) // Four-entry root IFD allocation.
                func append(_ payload: Data) -> Int {
                    if tiff.count % 2 != 0 { tiff.append(0) }
                    let offset = tiff.count
                    tiff.append(payload)
                    return offset
                }
                let authorOffset = append(author)
                let copyrightOffset = append(copyright)
                let unknownOffset = append(unknown)
                let gpsOffset = append(gps)
                var gpsDirectory = bytes(1, 2)
                gpsDirectory.append(entry(0x1b, 7, gps.count, gpsOffset))
                gpsDirectory.append(Data(count: 4))
                let gpsDirectoryOffset = append(gpsDirectory)
                var root = bytes(4, 2)
                root.append(entry(0x013b, 2, author.count, authorOffset))
                root.append(entry(0x8298, 2, copyright.count, copyrightOffset))
                root.append(entry(0x8825, 4, 1, gpsDirectoryOffset))
                root.append(entry(0xc7a1, 7, unknown.count, unknownOffset))
                root.append(Data(count: 4))
                tiff.replaceSubrange(8..<62, with: root)
                let tailOffset = tiff.count
                tiff.append(Data("KEEP_UNRECOGNIZED_ORIGINAL_TRAILER".utf8))
                tiff.append(Data(repeating: 0xa7, count: length - tiff.count))
                let source = jpeg(tiff)
                let emptyTIFF = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                    + bytes(42, 2) + bytes(8, 4) + Data(count: 6)
                let donor = jpeg(emptyTIFF)
                let cleared = try EXIFOriginalDirectoryPreservation.merge(source: source, donor: donor)
                let clearedRange = try XCTUnwrap(ExifNumericPreservation.exifRanges(cleared).first)
                let cleanedTIFF = cleared.subdata(in: clearedRange)
                XCTAssertEqual(cleanedTIFF.count, length, "Clearing all fields must not require extra APP1 space")
                XCTAssertEqual(cleared.count, source.count)
                XCTAssertEqual(cleanedTIFF.subdata(in: unknownOffset..<(unknownOffset + unknown.count)), unknown)
                XCTAssertEqual(cleanedTIFF.subdata(in: tailOffset..<length), tiff.subdata(in: tailOffset..<length))
                XCTAssertEqual(cleanedTIFF.subdata(in: 8..<10), bytes(1, 2))
                XCTAssertEqual(cleanedTIFF.subdata(in: 10..<22), entry(0xc7a1, 7, unknown.count, unknownOffset))
                for marker in [author, copyright, gps] {
                    XCTAssertNil(cleared.range(of: marker), "Managed information must be erased, not merely unlinked")
                }
                for range in [authorOffset..<(authorOffset + author.count),
                              copyrightOffset..<(copyrightOffset + copyright.count),
                              gpsOffset..<(gpsOffset + gps.count),
                              gpsDirectoryOffset..<(gpsDirectoryOffset + gpsDirectory.count)] {
                    XCTAssertEqual(cleanedTIFF.subdata(in: range), Data(count: range.count))
                }
                XCTAssertNil(cleared.range(of: Data("SMExifKeepV1".utf8)))
                XCTAssertEqual(try EXIFOriginalDirectoryPreservation.merge(source: cleared, donor: donor), cleared,
                    "Repeated clearing must be a byte-preserving no-op")
            }
        }
    }

    private func jpegExternalRootLayoutFixture(
        little: Bool, tiled: Bool, offset: Int = 64
    ) -> (source: Data, donor: Data, base: Data) {
        func bytes(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).map {
                UInt8(truncatingIfNeeded: value >> ((little ? $0 : size - 1 - $0) * 8))
            })
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> Data {
            bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(value, 4)
        }
        func jpeg(_ tiff: Data) -> Data {
            let length = tiff.count + 8
            return Data([0xff, 0xd8, 0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)])
                + Data("Exif\0\0".utf8) + tiff + Data([0xff, 0xd9])
        }
        let header = Data(little ? [0x49, 0x49] : [0x4d, 0x4d]) + bytes(42, 2) + bytes(8, 4)
        let layoutTags = tiled ? (0x0144, 0x0145) : (0x0111, 0x0117)
        var base = header + bytes(3, 2)
        base.append(entry(0x010f, 2, 5, 50))
        base.append(entry(layoutTags.0, 4, 1, offset))
        base.append(entry(layoutTags.1, 4, 1, 305_690_256))
        base.append(Data(count: 4)); base.append(Data("KEEP\0".utf8))
        base.append(Data(repeating: 0xa7, count: 64 - base.count))

        let author = Data("WRITTEN_AUTHOR\0".utf8)
        let gpsOffset = 38 + author.count
        var donor = header + bytes(2, 2)
        donor.append(entry(0x013b, 2, author.count, 38))
        donor.append(entry(0x8825, 4, 1, gpsOffset))
        donor.append(Data(count: 4)); donor.append(author)
        donor.append(bytes(1, 2)); donor.append(entry(0, 1, 4, 0))
        donor.append(Data(count: 4))
        return (jpeg(base), jpeg(donor), base)
    }

    func testJPEGOwnedEXIFPreservesExternalLayoutHintsAcrossInspectionAndEveryClearScope() throws {
        let directory = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: directory) }
        for little in [true, false] {
            for tiled in [false, true] {
                for offset in [64, 65] {
                    let fixture = jpegExternalRootLayoutFixture(little: little, tiled: tiled, offset: offset)
                    let matched = try EXIFOriginalDirectoryPreservation.merge(
                        source: fixture.source, donor: fixture.donor, gpsChanges: .all)
                    let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(matched).first)
                    XCTAssertGreaterThan(range.count, offset)
                    try EXIFOriginalDirectoryPreservation.validateTIFF(matched.subdata(in: range))
                    let url = directory.appendingPathComponent("native-\(little)-\(tiled)-\(offset).jpg")
                    try matched.write(to: url)
                    let initial = try EXIFOriginalDirectoryPreservation.managedFields(at: url)
                    XCTAssertTrue(initial.hasLocation); XCTAssertTrue(initial.hasWrittenInformation)
                    for scope in PhotoMetadataClearScope.allCases {
                        let cleared = try EXIFOriginalDirectoryPreservation.merge(
                            source: matched, donor: fixture.donor, clearingScope: scope)
                        try cleared.write(to: url)
                        let fields = try EXIFOriginalDirectoryPreservation.managedFields(at: url)
                        XCTAssertEqual(fields.hasLocation, !scope.removesLocation)
                        XCTAssertEqual(fields.hasWrittenInformation, !scope.removesWrittenInformation)
                        let rematched = try EXIFOriginalDirectoryPreservation.merge(
                            source: cleared, donor: fixture.donor, gpsChanges: .all)
                        XCTAssertEqual(rematched, matched,
                            "Clearing and rematching must reuse the same authenticated native allocation")
                        let clearedAll = try EXIFOriginalDirectoryPreservation.merge(
                            source: rematched, donor: fixture.donor, clearingScope: .all)
                        XCTAssertEqual(clearedAll, fixture.source,
                            "Clearing the added fields must recover every original byte")
                    }
                }
            }
        }
    }

    func testJPEGOwnedEXIFExternalHintsDoNotBypassTailOrManagedAllocationValidation() throws {
        for little in [true, false] {
            func bytes(_ value: Int, _ size: Int) -> Data {
                Data((0..<size).map {
                    UInt8(truncatingIfNeeded: value >> ((little ? $0 : size - 1 - $0) * 8))
                })
            }
            func read(_ data: Data, _ offset: Int, _ size: Int) -> Int {
                (0..<size).reduce(0) {
                    $0 | (Int(data[offset + $1]) << ((little ? $1 : size - 1 - $1) * 8))
                }
            }
            let fixture = jpegExternalRootLayoutFixture(little: little, tiled: false)
            let matched = try EXIFOriginalDirectoryPreservation.merge(
                source: fixture.source, donor: fixture.donor, gpsChanges: .all)
            let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(matched).first)
            let original = matched.subdata(in: range)
            var badHash = original; badHash[badHash.count - 1] ^= 1
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.validateTIFF(badHash))

            let root = read(original, 4, 4), count = read(original, root, 2)
            for tag in [0x0111, 0x013b] {
                var altered = original
                let entry = try XCTUnwrap((0..<count).map { root + 2 + $0 * 12 }
                    .first { read(original, $0, 2) == tag })
                // Changing a retained layout entry must fail exact entry comparison.
                // A managed value pointing into the protected camera Make must
                // still fail overlap checks, even with a recomputed payload hash.
                altered.replaceSubrange(entry + 8..<entry + 12, with: bytes(tag == 0x0111 ? 65 : 50, 4))
                let footer = altered.count - 88
                let digest = Data(SHA256.hash(data: altered.prefix(footer)))
                altered.replaceSubrange(footer + 56..<footer + 88, with: digest)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.validateTIFF(altered))
            }
            let crossing = jpegExternalRootLayoutFixture(little: little, tiled: false, offset: 63)
            XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
                source: crossing.source, donor: crossing.donor, gpsChanges: .all),
                "An unowned allocation starting inside the original prefix must remain fully bounded")
        }
    }

    func testJPEGNativeEXIFRetainsLegacyRootLayoutHintsButRejectsInvalidThumbnailAllocations() throws {
        for little in [true, false] {
            func bytes(_ value: Int, _ size: Int) -> Data {
                Data((0..<size).map {
                    UInt8(truncatingIfNeeded: value >> ((little ? $0 : size - 1 - $0) * 8))
                })
            }
            func entry(_ tag: Int, _ type: Int, _ count: Int, _ offset: Int) -> Data {
                bytes(tag, 2) + bytes(type, 2) + bytes(count, 4) + bytes(offset, 4)
            }
            func jpeg(_ tiff: Data) -> Data {
                let length = tiff.count + 8
                return Data([0xff, 0xd8, 0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)])
                    + Data("Exif\0\0".utf8) + tiff + Data([0xff, 0xd9])
            }
            func fixture(invalidIFD1: Bool = false, invalidThumbnail: Bool = false,
                         invalidArrayStorage: Bool = false) -> Data {
                let count = invalidThumbnail ? 7 : 5
                var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                tiff.append(bytes(42, 2)); tiff.append(bytes(8, 4))
                let rootEnd = 8 + count * 12 + 6
                tiff.append(Data(count: rootEnd - 8))
                let offsets = tiff.count
                tiff.append(bytes(4104, 4)); tiff.append(bytes(5_000_000, 4))
                let counts = tiff.count
                tiff.append(bytes(305_690_256, 4)); tiff.append(bytes(200_000, 4))
                let unknown = Data("KEEP_OPAQUE_NATIVE_CAMERA_INFORMATION\0".utf8)
                let unknownOffset = tiff.count
                tiff.append(unknown)
                if tiff.count % 2 != 0 { tiff.append(0) }
                var next = 0
                if invalidIFD1 {
                    next = tiff.count
                    tiff.append(bytes(2, 2))
                    tiff.append(entry(0x0111, 4, 1, 4104))
                    tiff.append(entry(0x0117, 4, 1, 305_690_256))
                    tiff.append(Data(count: 4))
                }
                var root = bytes(count, 2)
                root.append(entry(0x0111, 4, 2, invalidArrayStorage ? 0xffffff00 : offsets))
                root.append(entry(0x0117, 4, 2, counts))
                root.append(entry(0x0144, 4, 1, 8_000_000))
                root.append(entry(0x0145, 4, 1, 400_000))
                if invalidThumbnail {
                    root.append(entry(0x0201, 4, 1, 4104))
                    root.append(entry(0x0202, 4, 1, 305_690_256))
                }
                root.append(entry(0xc7a1, 7, unknown.count, unknownOffset))
                root.append(bytes(next, 4))
                tiff.replaceSubrange(8..<rootEnd, with: root)
                tiff.append(Data("KEEP_UNKNOWN_ORIGINAL_TRAILING_DATA".utf8))
                tiff.append(Data(repeating: 0xa7, count: 512 - tiff.count))
                return jpeg(tiff)
            }
            func nativeEntries(_ tiff: Data) -> [Data] {
                func read(_ offset: Int, _ size: Int) -> Int {
                    (0..<size).reduce(0) {
                        $0 | (Int(tiff[offset + $1]) << ((little ? $1 : size - 1 - $1) * 8))
                    }
                }
                let root = read(4, 4), count = read(root, 2)
                return (0..<count).compactMap { index in
                    let start = root + 2 + index * 12
                    return [0x013b, 0x8298, 0x8825].contains(read(start, 2))
                        ? nil : tiff.subdata(in: start..<(start + 12))
                }
            }
            let source = fixture()
            let sourceRange = try XCTUnwrap(ExifNumericPreservation.exifRanges(source).first)
            let sourceTIFF = source.subdata(in: sourceRange)
            let writtenDonor = rationalJPEG(little: !little, aperture: [3, 7],
                latitude: [45, 1, 1, 1, 0, 1], direction: [9, 7])
            let emptyTIFF = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
                + bytes(42, 2) + bytes(8, 4) + Data(count: 6)
            let clearDonor = jpeg(emptyTIFF)
            for donor in [writtenDonor, clearDonor] {
                let result = try EXIFOriginalDirectoryPreservation.merge(source: source, donor: donor)
                let range = try XCTUnwrap(ExifNumericPreservation.exifRanges(result).first)
                let actual = result.subdata(in: range)
                XCTAssertEqual(nativeEntries(actual), nativeEntries(sourceTIFF),
                    "Legacy root strip/tile fields must retain their values and external-array offsets")
                XCTAssertEqual(actual.subdata(in: 74..<sourceTIFF.count), sourceTIFF.subdata(in: 74..<sourceTIFF.count),
                    "External arrays, unknown camera metadata and the opaque tail must remain byte-identical")
                XCTAssertEqual(try EXIFOriginalDirectoryPreservation.merge(source: result, donor: clearDonor), source,
                    "Clearing added GPS must recover the unchanged native source information")
            }
            for invalid in [fixture(invalidIFD1: true), fixture(invalidThumbnail: true),
                            fixture(invalidArrayStorage: true)] {
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: invalid, donor: writtenDonor),
                    "Real thumbnail allocations and external array storage must still be validated")
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(source: invalid, donor: clearDonor))
            }
        }
    }
}

extension MediaAuditRegressionTests {
    func testHEICWriteClearRematchRetainsCameraXMPFieldsAndNativeImage() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("synthetic-camera-xmp.HEIC")
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24,
            bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL,
            UTType.heic.identifier as CFString, 1, nil))
        // The original camera fields live in XMP, as in HEICs without a native
        // EXIF item. Do not seed native aliases that could mask this fixture.
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        // Inject a camera-authored primary XMP packet only to construct the
        // fixture. All operations below use the public metadata edit pipeline.
        // ImageIO's metadata donor can omit these valid camera fields even
        // though reading the original HEIC exposes them correctly.
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/audit/"
          xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:exifEX="http://cipa.jp/exif/1.0/"
          xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
          xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/"
          xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
          xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/">
          <audit:Marker>retain-synthetic-camera-xmp</audit:Marker>
          <exif:RecommendedExposureIndex>400</exif:RecommendedExposureIndex>
          <exif:SensitivityType>2</exif:SensitivityType>
          <exif:FocalLengthIn35mmFilm>50</exif:FocalLengthIn35mmFilm>
          <exif:SubjectDistanceRange>0</exif:SubjectDistanceRange>
          <exif:LensMake>Fixture Lens Maker</exif:LensMake>
          <exifEX:LensMake>Fixture Lens Maker</exifEX:LensMake>
          <photoshop:DateCreated>2026-09-12T10:00:00.49+02:00</photoshop:DateCreated>
          <exif:ExposureBiasValue>0</exif:ExposureBiasValue>
          <tiff:XResolution>240</tiff:XResolution><tiff:YResolution>240</tiff:YResolution>
          <dc:creator><rdf:Seq><rdf:li>Test Author</rdf:li></rdf:Seq></dc:creator>
          <tiff:Artist>Test Author</tiff:Artist><tiff:Copyright>Test Copyright</tiff:Copyright>
          <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">Test Copyright</rdf:li></rdf:Alt></dc:rights>
          <xmpRights:WebStatement>https://example.invalid</xmpRights:WebStatement>
          <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource">
            <Iptc4xmpCore:CiEmailWork>test@example.invalid</Iptc4xmpCore:CiEmailWork>
            <Iptc4xmpCore:CiUrlWork>https://example.invalid</Iptc4xmpCore:CiUrlWork>
          </Iptc4xmpCore:CreatorContactInfo>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        let originalContainer = try Data(contentsOf: source)
        let fixture = try HEIFOriginalContainerPreservation.transplant(
            source: originalContainer, donor: originalContainer, mergedTIFF: nil,
            primaryXMP: Data(packet.utf8))
        try fixture.write(to: source)
        let expectedCameraFields = [
            "exif:RecommendedExposureIndex": "400", "exif:SensitivityType": "2",
            "exif:FocalLengthIn35mmFilm": "50", "exif:SubjectDistanceRange": "0",
            "exif:LensMake": "Fixture Lens Maker", "exifEX:LensMake": "Fixture Lens Maker",
            // ImageIO canonicalizes this fixture's capture date to DateCreated.
            "photoshop:DateCreated": "2026-09-12T10:00:00.49+02:00",
            "exif:ExposureBiasValue": "0", "tiff:XResolution": "240", "tiff:YResolution": "240",
            "audit:Marker": "retain-synthetic-camera-xmp"
        ]
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let sourceMetadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
        for (path, expected) in expectedCameraFields {
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(sourceMetadata, nil, path as CFString)
                as String?, expected, "Fixture must expose \(path) before any edit")
        }
        try await verifyStillWriteClearRematch(source: source, root: root,
            preservedMetadataValues: expectedCameraFields)
        XCTAssertEqual(try Data(contentsOf: source), fixture)
    }

    func testContiguousMultiPictureJPEGWriteClearRematchRetainsOpaqueTrailer() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let primaryURL = root.appendingPathComponent("primary.jpg")
        try syntheticJPEG(at: primaryURL, includesXMP: false, orientation: 1)
        let primary = try Data(contentsOf: primaryURL)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(primaryURL as CFURL, nil))
        let auxiliaryData = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(auxiliaryData,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil)), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let auxiliary = auxiliaryData as Data
        func be(_ value: Int, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        // MPF is the first segment, so its TIFF header is at file offset 10.
        let firstSize = primary.count + 78
        var mpf = Data("MPF\0MM\0*".utf8) + be(8, 4) + be(2, 2)
        mpf.append(be(0xb001, 2) + be(4, 2) + be(1, 4) + be(2, 4))
        mpf.append(be(0xb002, 2) + be(7, 2) + be(32, 4) + be(38, 4))
        mpf.append(Data(count: 4))
        mpf.append(be(0x00030000, 4) + be(firstSize, 4) + Data(count: 8))
        mpf.append(be(0, 4) + be(auxiliary.count, 4) + be(firstSize - 10, 4) + Data(count: 4))
        let segment = Data([0xff, 0xe2]) + be(mpf.count + 2, 2) + mpf
        XCTAssertEqual(segment.count, 78)
        // JPEG-looking bytes in the opaque trailer must never be interpreted
        // as another image or silently removed by ImageIO's container copier.
        let trailer = Data("CAMERA_TRAILER_KEEP_EXACTLY".utf8) + Data([0xff, 0xd8, 0, 0xff, 0xd9, 7, 0])
        let original = primary.prefix(2) + segment + primary.dropFirst(2) + auxiliary + trailer
        let source = root.appendingPathComponent("original-name.JPG")
        try original.write(to: source)
        try await verifyStillWriteClearRematch(source: source, root: root, protectedTrailer: trailer)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testExternalStillWriteClearRematchWhenRequested() async throws {
        let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".local-still-image-corpus")
        guard let paths = ProcessInfo.processInfo.environment["SHUTTERMAP_STILL_IMAGE_CORPUS"]
                ?? (try? String(contentsOf: manifest, encoding: .utf8)), !paths.isEmpty else {
            throw XCTSkip("Requires the external still-image corpus")
        }
        for path in paths.split(whereSeparator: { $0 == "|" || $0.isNewline }) {
            let source = URL(fileURLWithPath: String(path))
            let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
            do { try await verifyStillWriteClearRematch(source: source, root: root) }
            catch { XCTFail("\(source.lastPathComponent): \(String(reflecting: error))") }
        }
    }

    private func verifyStillWriteClearRematch(source: URL, root: URL, protectedTrailer: Data? = nil,
                                            preservedMetadataValues: [String: String] = [:],
                                            preservedEXIFSegments: [Data]? = nil) async throws {
        let original = try Data(contentsOf: source)
        defer { XCTAssertEqual(try? Data(contentsOf: source), original) }
        func requirePreservedMetadata(_ url: URL) throws {
            if let preservedEXIFSegments {
                let data = try Data(contentsOf: url)
                let segments = try ExifNumericPreservation.exifRanges(data).map {
                    data.subdata(in: ($0.lowerBound - 10)..<$0.upperBound)
                }
                XCTAssertEqual(segments, preservedEXIFSegments,
                    "Every original EXIF APP1 byte must survive a verbatim-thumbnail metadata edit")
            }
            guard !preservedMetadataValues.isEmpty else { return }
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            for (path, expected) in preservedMetadataValues {
                XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString)
                    as String?, expected, "\(url.lastPathComponent) must retain non-target field \(path)")
            }
        }
        try requirePreservedMetadata(source)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.69399, longitude: 126.63230,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "Regression Author", email: "qa@example.invalid",
            website: "https://example.invalid", copyrightOverride: "© 2026 Regression",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let written = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
            originalFilename: source.lastPathComponent, point: point, captureDate: date,
            profile: profile, outputDirectory: root)
        try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: written)
        try requireDownloadedImageFields(written, profile: profile, hasWritten: true, hasLocation: true)
        try requirePreservedMetadata(written)
        let disabled = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let changedPoint = LocationPoint(timestamp: date, latitude: -33.86, longitude: 151.20,
            altitude: -5, horizontalAccuracy: 3, source: .importedGPX)
        let gpsOnly = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: written,
            originalFilename: source.lastPathComponent, point: changedPoint, captureDate: date,
            profile: disabled, outputDirectory: root)
        try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: gpsOnly)
        try requireDownloadedImageFields(gpsOnly, profile: profile, hasWritten: true, hasLocation: true)
        try requirePreservedMetadata(gpsOnly)
        if let protectedTrailer {
            XCTAssertEqual(try Data(contentsOf: written).suffix(protectedTrailer.count), protectedTrailer)
            XCTAssertEqual(try Data(contentsOf: gpsOnly).suffix(protectedTrailer.count), protectedTrailer)
        }
        for scope in PhotoMetadataClearScope.allCases {
            let results = await PhotoMetadataService.shared.clearLocations(urls: [written], scope: scope, outputDirectory: root)
            let result = try XCTUnwrap(results.first)
            guard case .success(let cleared, .photo) = result.outcome else {
                return XCTFail("Clear \(scope) failed: \(result.outcome)")
            }
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: cleared)
            try requireDownloadedImageFields(cleared, profile: profile,
                hasWritten: !scope.removesWrittenInformation, hasLocation: !scope.removesLocation)
            try requirePreservedMetadata(cleared)
            let rematched = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: cleared,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: rematched)
            try requireDownloadedImageFields(rematched, profile: profile, hasWritten: true, hasLocation: true)
            try requirePreservedMetadata(rematched)
            if let protectedTrailer {
                XCTAssertEqual(try Data(contentsOf: cleared).suffix(protectedTrailer.count), protectedTrailer)
                XCTAssertEqual(try Data(contentsOf: rematched).suffix(protectedTrailer.count), protectedTrailer)
            }
        }
    }

    func testJPEGMultiPictureIndexTracksMetadataGrowthWithoutChangingGainMapOrScans() throws {
        for little in [false, true] {
            for metadataBeforeIndex in [false, true] {
                for gap: [UInt8] in [[], Array(repeating: 0, count: 19),
                                     [0x43, 0x41, 0xff, 0xd8, 0xff, 0xd9, 0x7f, 0x80]] {
                    func word(_ n: Int, _ size: Int) -> [UInt8] {
                        (0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : size - 1 - $0))) }
                    }
                    func app(_ marker: UInt8, _ payload: [UInt8]) -> [UInt8] {
                        let length = payload.count + 2
                        return [0xff, marker, UInt8(length >> 8), UInt8(length & 255)] + payload
                    }
                    let scan: [UInt8] = [0xff,0xda,0,2,0x10,0xff,0,0x20,0xff,0xd0,0x30,0xff,0xd9]
                    let oldMetadata = app(0xe1, [1,2,3,4]), newMetadata = app(0xe1, Array(repeating: 7, count: 31))
                    let auxiliary = [0xff,0xd8] + app(0xe1, Array("gain-map metadata".utf8)) + scan
                    // Two standard MP entries; keep a nonzero dependent-image index
                    // so index repair must preserve more than just the image pixels.
                    let header = (little ? [0x49,0x49,42,0] : [0x4d,0x4d,0,42]) + word(8,4)
                    let imageCount = word(0xb001,2) + word(4,2) + word(1,4) + word(2,4)
                    let table = word(0xb002,2) + word(7,2) + word(32,4) + word(38,4)
                    let mpfSize = 78, originalFirstSize = 2 + oldMetadata.count + mpfSize + scan.count
                    let originalBase = 2 + (metadataBeforeIndex ? oldMetadata.count : 0) + 8
                    let entries = word(0x00030000,4) + word(originalFirstSize - 3,4) + word(0,4) + word(2,2) + word(0,2)
                        + word(0,4) + word(auxiliary.count,4) + word(originalFirstSize + gap.count - originalBase,4) + word(0,2) + word(0,2)
                    let mpf = app(0xe2, Array("MPF\0".utf8) + header + word(2,2) + imageCount + table + word(0,4) + entries)
                    XCTAssertEqual(mpf.count, mpfSize)
                    func jpeg(_ metadata: [UInt8]) -> Data {
                        Data([0xff,0xd8] + (metadataBeforeIndex ? metadata + mpf : mpf + metadata) + scan + gap + auxiliary)
                    }
                    let source = jpeg(oldMetadata)
                    var unchanged = source
                    try JPEGMultiPicturePreservation.preserve(source: source, output: &unchanged)
                    XCTAssertEqual(unchanged, source, "Absent-field clear must not normalize a camera's stale MPF size")
                    var changed = jpeg(newMetadata)
                    try JPEGMultiPicturePreservation.preserve(source: source, output: &changed)
                    let firstSize = 2 + newMetadata.count + mpfSize + scan.count
                    let base = 2 + (metadataBeforeIndex ? newMetadata.count : 0) + 8
                    func read(_ offset: Int) -> Int {
                        (0..<4).reduce(0) { $0 | (Int(changed[offset + $1]) << (8 * (little ? $1 : 3 - $1))) }
                    }
                    XCTAssertEqual(read(base + 38 + 4), firstSize)
                    XCTAssertEqual(read(base + 38 + 16 + 4), auxiliary.count)
                    XCTAssertEqual(read(base + 38 + 16 + 8) + base, firstSize + gap.count)
                    XCTAssertEqual(changed.subdata(in: firstSize..<(firstSize + gap.count)), Data(gap),
                        "Camera inter-image bytes must be preserved, even when they resemble a JPEG")
                    XCTAssertEqual(changed.suffix(auxiliary.count), Data(auxiliary))
                    XCTAssertEqual(try JPEGMultiPicturePreservation.imagePayloads(changed),
                        try JPEGMultiPicturePreservation.imagePayloads(source))
                    XCTAssertEqual(try JPEGMultiPicturePreservation.imagePayloads(changed).count, 2)
                    var expectedIndex = Data(mpf)
                    let segmentStart = base - 8
                    for e in [38, 54] { for byte in 4..<12 { expectedIndex[e + 8 + byte] = changed[base + e + byte] } }
                    XCTAssertEqual(changed.subdata(in: segmentStart..<(segmentStart + mpf.count)), expectedIndex)

                    var corrupt = jpeg(newMetadata); corrupt[corrupt.count - 3] ^= 1
                    let corruptSnapshot = corrupt
                    XCTAssertThrowsError(try JPEGMultiPicturePreservation.preserve(source: source, output: &corrupt))
                    XCTAssertEqual(corrupt, corruptSnapshot)
                    var truncated = jpeg(newMetadata).dropLast()
                    XCTAssertThrowsError(try JPEGMultiPicturePreservation.preserve(source: source, output: &truncated))
                    var badIndexSource = source
                    badIndexSource[originalBase + 38 + 16 + 8] ^= 0x40
                    var staged = jpeg(newMetadata); let stagedSnapshot = staged
                    XCTAssertThrowsError(try JPEGMultiPicturePreservation.preserve(source: badIndexSource, output: &staged))
                    XCTAssertEqual(staged, stagedSnapshot)
                }
            }
        }
    }
}

extension MediaAuditRegressionTests {
    private func heifHDRConfigurationFixture(
        ids: [UInt16] = [1, 2, 3], propertyOrder: [String] = ["hvcC", "colr", "pixi"],
        transfer: UInt16 = 18, primaries: UInt16 = 9, bitDepth: UInt8 = 10,
        pixelDepth: UInt8 = 10, swappedTiles: Bool = false, primaryIsTile: Bool = false,
        cyclicReference: Bool = false, gridColor: Bool = true, tileColor: Bool = false,
        tileTransfer: UInt16? = nil, derivedType: String = "grid",
        derivedPayload: Data? = nil, tileRotation: UInt8? = nil
    ) -> Data {
        func integer(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func box(_ kind: String, _ payload: Data) -> Data {
            integer(UInt64(payload.count + 8), 4) + Data(kind.utf8) + payload
        }
        let full = Data([0, 0, 0, 0])
        let items: [(UInt16, String, Data)] = [
            (ids[0], derivedType, derivedPayload ?? Data([0, 0, 0, 1, 0, 4, 0, 2])),
            (ids[1], "hvc1", Data([0, 0, 0, 2, 0x26, 0x11])),
            (ids[2], "hvc1", Data([0, 0, 0, 2, 0x26, 0x22]))
        ]
        var info = full + integer(UInt64(items.count), 2)
        for (id, kind, _) in items {
            info.append(box("infe", Data([2, 0, 0, 0]) + integer(UInt64(id), 2)
                + integer(0, 2) + Data(kind.utf8) + Data([0])))
        }
        var hvc = Data(repeating: 0, count: 23)
        hvc[0] = 1; hvc[16] = 0xfd; hvc[17] = 0xf8 | (bitDepth - 8); hvc[18] = hvc[17]
        let colors = Data("nclx".utf8) + integer(UInt64(primaries), 2)
            + integer(UInt64(transfer), 2) + integer(9, 2) + Data([0x80])
        var values = ["hvcC": hvc, "colr": colors,
                      "pixi": full + Data([3, pixelDepth, pixelDepth, pixelDepth])]
        var propertyOrder = propertyOrder
        if let tileTransfer {
            values["tileColr"] = Data("nclx".utf8) + integer(UInt64(primaries), 2)
                + integer(UInt64(tileTransfer), 2) + integer(9, 2) + Data([0x80])
            propertyOrder.append("tileColr")
        }
        if let tileRotation {
            values["irot"] = Data([tileRotation]); propertyOrder.append("irot")
        }
        var properties = Data()
        for kind in propertyOrder { properties.append(box(kind == "tileColr" ? "colr" : kind, values[kind]!)) }
        var associations = full + integer(UInt64(items.count), 4)
        for (id, kind, _) in items {
            let selected = kind == "hvc1"
                ? ["hvcC"] + (tileColor ? [tileTransfer == nil ? "colr" : "tileColr"] : [])
                    + (tileRotation == nil ? [] : ["irot"])
                : (gridColor ? ["colr"] : []) + ["pixi"]
            associations.append(integer(UInt64(id), 2)); associations.append(UInt8(selected.count))
            for property in selected {
                associations.append(UInt8(propertyOrder.firstIndex(of: property)! + 1) | 0x80)
            }
        }
        var itemData = Data(), locations = Data([1, 0, 0, 0, 0x44, 0]) + integer(UInt64(items.count), 2)
        for (id, _, payload) in items {
            locations.append(integer(UInt64(id), 2) + integer(1, 2) + integer(0, 2)
                + integer(1, 2) + integer(UInt64(itemData.count), 4) + integer(UInt64(payload.count), 4))
            itemData.append(payload)
        }
        let tileIDs = swappedTiles ? [ids[2], ids[1]] : [ids[1], ids[2]]
        var derived = integer(UInt64(ids[0]), 2) + integer(2, 2)
        tileIDs.forEach { derived.append(integer(UInt64($0), 2)) }
        var references = full + box("dimg", derived)
        if cyclicReference {
            references.append(box("dimg", integer(UInt64(ids[1]), 2) + integer(1, 2) + integer(UInt64(ids[0]), 2)))
        }
        let primary = integer(UInt64(primaryIsTile ? ids[1] : ids[0]), 2)
        let meta = full + box("pitm", full + primary) + box("iinf", info)
            + box("iprp", box("ipco", properties) + box("ipma", associations))
            + box("iref", references) + box("iloc", locations) + box("idat", itemData)
        return box("ftyp", Data("heix".utf8) + integer(0, 4) + Data("mif1heix".utf8)) + box("meta", meta)
    }

    func testHEIFHDRConfigurationAcceptsItemAndPropertyRenumbering() throws {
        let source = heifHDRConfigurationFixture()
        let relocated = heifHDRConfigurationFixture(ids: [91, 17, 42], propertyOrder: ["pixi", "hvcC", "colr"])
        XCTAssertNotEqual(source, relocated)
        XCTAssertNoThrow(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: relocated))
    }

    func testHEIFHDRConfigurationAcceptsOnlyUnchangedInheritedGridColor() throws {
        let source = heifHDRConfigurationFixture(gridColor: false, tileColor: true)
        let repeated = heifHDRConfigurationFixture(gridColor: true, tileColor: true)
        XCTAssertNoThrow(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: repeated))
        let changedGrid = heifHDRConfigurationFixture(transfer: 16, gridColor: true,
            tileColor: true, tileTransfer: 18)
        XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: changedGrid))
        let changedTiles = heifHDRConfigurationFixture(gridColor: true, tileColor: true, tileTransfer: 16)
        XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: repeated, output: changedTiles))
    }

    func testHEIFHDRConfigurationPreservesToneMapPayloadAndReferences() throws {
        let parameters = Data([0, 0, 0, 0, 0, 0, 0, 1])
        let source = heifHDRConfigurationFixture(derivedType: "tmap", derivedPayload: parameters)
        let renumbered = heifHDRConfigurationFixture(ids: [91, 17, 42],
            derivedType: "tmap", derivedPayload: parameters)
        XCTAssertNoThrow(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: renumbered))
        var changedParameters = parameters; changedParameters[7] = 2
        let changed = heifHDRConfigurationFixture(derivedType: "tmap", derivedPayload: changedParameters)
        XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: changed))
        let swapped = heifHDRConfigurationFixture(swappedTiles: true,
            derivedType: "tmap", derivedPayload: parameters)
        XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: swapped))
    }

    func testHEIFHDRConfigurationAcceptsOnlyZeroRotationElision() throws {
        let source = heifHDRConfigurationFixture(tileRotation: 0)
        XCTAssertNoThrow(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source,
            output: heifHDRConfigurationFixture()))
        XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source,
            output: heifHDRConfigurationFixture(tileRotation: 1)))
    }

    func testHEIFHDRConfigurationRejectsChangedTransferPrimariesAndBitDepth() throws {
        let source = heifHDRConfigurationFixture()
        for changed in [heifHDRConfigurationFixture(transfer: 16),
                        heifHDRConfigurationFixture(primaries: 1),
                        heifHDRConfigurationFixture(bitDepth: 8),
                        heifHDRConfigurationFixture(pixelDepth: 8)] {
            // Encoded image items remain identical; HDR interpretation changes.
            XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: changed))
        }
    }

    func testHEIFHDRConfigurationRejectsTileSwapPrimaryChangeAndReferenceCycle() throws {
        let source = heifHDRConfigurationFixture()
        for changed in [heifHDRConfigurationFixture(swappedTiles: true),
                        heifHDRConfigurationFixture(primaryIsTile: true),
                        heifHDRConfigurationFixture(cyclicReference: true)] {
            XCTAssertThrowsError(try ExifNumericPreservation.verifyHEIFImageConfiguration(source: source, output: changed))
        }
    }
}


extension MediaAuditRegressionTests {
    func testExtendedXMPRebuildKeepsOpaqueCameraPayloadAndRemovesStaleAuthor() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let donor = root.appendingPathComponent("donor.jpg")
        try syntheticJPEG(at: donor, includesXMP: false, orientation: 1)
        let plain = try Data(contentsOf: donor)
        for count in [52_000, 140_000] {
            let payload = String(repeating: "aB7+", count: count / 4)
            let xml = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:camera=\"https://example.invalid/camera/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" camera:OpaquePayload=\"\(payload)\"><dc:creator><rdf:Seq><rdf:li>OLD AUTHOR</rdf:li></rdf:Seq></dc:creator></rdf:Description></rdf:RDF></x:xmpmeta>"
            let source = root.appendingPathComponent("source-\(count).jpg")
            let original = plain.prefix(2) + (try JPEGXMPPacketWriter.segments(xmp: Data(xml.utf8))) + plain.dropFirst(2)
            try original.write(to: source)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "camera:OpaquePayload" as CFString) as String?, payload)
            let edited = try XCTUnwrap(CGImageMetadataCreateMutableCopy(metadata))
            XCTAssertTrue(CGImageMetadataRemoveTagWithPath(edited, nil, "dc:creator" as CFString))
            let output = root.appendingPathComponent("output-\(count).jpg")
            try plain.write(to: output)
            try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL: source, metadataURL: output,
                replacingXMPWith: edited)
            let result = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            let actual = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(result, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(actual, nil, "camera:OpaquePayload" as CFString) as String?, payload)
            XCTAssertNil(CGImageMetadataCopyTagWithPath(actual, nil, "dc:creator" as CFString))
            XCTAssertNil((try Data(contentsOf: output)).range(of: Data("OLD AUTHOR".utf8)))
            XCTAssertEqual(try JPEGMultiPicturePreservation.imagePayloads(Data(contentsOf: output)),
                try JPEGMultiPicturePreservation.imagePayloads(original))
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }
}

extension MediaAuditRegressionTests {
    func testRecoveryResourceComparisonRequiresEveryResourceButNotEnumerationOrder() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = root.appendingPathComponent("first.bin")
        let secondURL = root.appendingPathComponent("second.bin")
        try Data([1, 2, 3]).write(to: firstURL)
        try Data([4, 5, 6]).write(to: secondURL)
        typealias Identity = PhotoLibraryAssetReplacement.ResourceIdentity
        let first = Identity(type: 1, filename: "original.jpg", fingerprint: try .capture(at: firstURL))
        let second = Identity(type: 9, filename: "motion.mov", fingerprint: try .capture(at: secondURL))
        let changed = Identity(type: 1, filename: "original.jpg", fingerprint: second.fingerprint)
        XCTAssertTrue(PhotoLibraryAssetReplacement.sameResourceIdentities([first, second], [second, first]))
        XCTAssertFalse(PhotoLibraryAssetReplacement.sameResourceIdentities([first, second], [first]))
        XCTAssertFalse(PhotoLibraryAssetReplacement.sameResourceIdentities([first, second], [changed, second]))
        XCTAssertFalse(PhotoLibraryAssetReplacement.sameResourceIdentities([first, first], [first, second]))
    }

    #if os(iOS)
    @MainActor
    func testFailedReplacementReadbackCanUndoUsingCapturedCommittedResources() async throws {
        try await exerciseRecoveryBaseline(changesAfterCapture: false)
    }

    @MainActor
    func testRecoveryBaselineNeverAllowsDeletionOfLaterUserEdits() async throws {
        try await exerciseRecoveryBaseline(changesAfterCapture: true)
    }

    @MainActor
    private func exerciseRecoveryBaseline(changesAfterCapture: Bool) async throws {
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt-in simulator PhotoKit integration")
        }
        guard try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite) == .authorized else {
            throw XCTSkip("Full Photos authorization required")
        }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("recovery-original.png")
        try syntheticJPEG(at: source, type: .png, includesAuthor: false, includesXMP: false)
        let owned = ReplacementTestAssets()
        try await PHPhotoLibrary.shared().performChanges {
            for _ in 0..<2 {
                let request = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: source)!
                owned.identifiers.append(request.placeholderForCreatedAsset!.localIdentifier)
            }
        }
        addTeardownBlock {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: owned.identifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
        }
        let original = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [owned.identifiers[0]], options: nil).firstObject)
        let current = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [owned.identifiers[1]], options: nil).firstObject)
        let backup = try await PhotoLibraryAssetReplacement.prepareBackup(for: original)
        // Simulate the precise failure: the committed resource differs from the
        // submitted descriptor. The original strict verification cannot pass.
        let submitted = PhotoLibraryAssetReplacement.Resource(type: .photo, url: source,
            filename: "different-submitted-name.png", uniformTypeIdentifier: UTType.png.identifier,
            fingerprint: try .capture(at: source))
        let change = PhotoLibraryAssetReplacement.Change(backup: backup,
            current: try .init(current), appliedResources: [submitted])
        try await change.captureRecoveryBaseline()
        if changesAfterCapture {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: current).isFavorite = !current.isFavorite
            }
            do { _ = try await change.undo(); XCTFail("Later edits must prevent deletion") }
            catch PhotoLibraryAssetReplacement.ReplacementError.changed {}
            let preserved = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [current.localIdentifier], options: nil).firstObject)
            XCTAssertEqual(preserved.isFavorite, !current.isFavorite)
        } else {
            let (restored, mappings) = try await change.undo()
            owned.identifiers.append(restored.identifier)
            XCTAssertEqual(mappings[current.localIdentifier], restored.identifier)
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [restored.identifier], options: nil).firstObject)
            let resource = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .photo })
            let fingerprint = try await PhotoSourceFingerprint.capture(resource: resource)
            XCTAssertEqual(fingerprint, backup.resources.first { $0.type == .photo }?.fingerprint)
            XCTAssertNil(PHAsset.fetchAssets(withLocalIdentifiers: [current.localIdentifier], options: nil).firstObject)
        }
    }
    #endif
}

extension MediaAuditRegressionTests {
    private func independentEXIFBlock(little: Bool, artist: String? = nil,
                                      copyright: String? = nil, includesGPS: Bool = false) -> Data {
        func word(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded:
                value >> (8 * (little ? $0 : size - 1 - $0))) })
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> Data {
            var result = word(tag, 2)
            result.append(word(type, 2)); result.append(word(count, 4)); result.append(word(value, 4))
            return result
        }
        let fieldCount = (artist == nil ? 0 : 1) + (copyright == nil ? 0 : 1)
            + (includesGPS ? 1 : 0)
        let payloadStart = 8 + 2 + fieldCount * 12 + 4
        var entries: [(Int, Data)] = [], payload = Data()
        for (tag, text) in [(0x013b, artist), (0x8298, copyright)] {
            guard let text else { continue }
            let value = Data(text.utf8) + Data([0])
            if value.count > 4 {
                entries.append((tag, entry(tag, 2, value.count, payloadStart + payload.count)))
                payload.append(value)
            } else {
                var field = word(tag, 2)
                field.append(word(2, 2)); field.append(word(value.count, 4)); field.append(value)
                field.append(Data(count: 4 - value.count))
                entries.append((tag, field))
            }
        }
        if includesGPS {
            if (payloadStart + payload.count) % 2 != 0 { payload.append(0) }
            let gpsOffset = payloadStart + payload.count
            let rationalOffset = gpsOffset + 2 + 4 * 12 + 4
            entries.append((0x8825, entry(0x8825, 4, 1, gpsOffset)))
            var gps = word(4, 2)
            for (tag, ref) in [(1, UInt8(78)), (3, UInt8(69))] {
                var field = word(tag, 2)
                field.append(word(2, 2)); field.append(word(2, 4)); field.append(Data([ref, 0, 0, 0]))
                gps.append(field)
                gps.append(entry(tag + 1, 5, 3, rationalOffset + (tag == 1 ? 0 : 24)))
            }
            gps.append(word(0, 4))
            for value in [31, 1, 12, 1, 0, 1, 121, 1, 24, 1, 0, 1] { gps.append(word(value, 4)) }
            payload.append(gps)
        }
        var result = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
        result.append(word(42, 2)); result.append(word(8, 4)); result.append(word(fieldCount, 2))
        for field in entries.sorted(by: { $0.0 < $1.0 }) { result.append(field.1) }
        result.append(word(0, 4)); result.append(payload)
        return result
    }

    /// A real JPEG scan with independent EXIF roots and no XMP alias which
    /// could otherwise hide the first-root-only behavior of ImageIO.
    private func syntheticJPEG(at url: URL, replacingEXIFWith blocks: [Data]) throws {
        try syntheticJPEG(at: url, includesAuthor: false, includesXMP: false, orientation: 1)
        let source = try Data(contentsOf: url)
        let ranges = try ExifNumericPreservation.exifRanges(source)
        var stripped = source
        for range in ranges.reversed() { stripped.removeSubrange((range.lowerBound - 10)..<range.upperBound) }
        var output = Data([0xff, 0xd8])
        for block in blocks {
            let length = block.count + 8
            output.append(Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]))
            output.append(Data("Exif\0\0".utf8)); output.append(block)
        }
        output.append(stripped.dropFirst(2))
        try output.write(to: url)
    }

    private func independentEXIFRootFields(_ data: Data) throws -> [[Int: Data]] {
        try ExifNumericPreservation.exifRanges(data).map { range in
            let block = data.subdata(in: range), little = block[0] == 0x49
            func word(_ offset: Int, _ size: Int) throws -> Int {
                guard offset >= 0, offset <= block.count - size else { throw CocoaError(.fileReadCorruptFile) }
                return (0..<size).reduce(0) { result, index in
                    (result << 8) | Int(block[offset + (little ? size - index - 1 : index)])
                }
            }
            let root = try word(4, 4), count = try word(root, 2)
            var fields: [Int: Data] = [:]
            for index in 0..<count {
                let entry = root + 2 + index * 12
                let tag = try word(entry, 2), type = try word(entry + 2, 2)
                let count = try word(entry + 4, 4)
                if type == 2 {
                    let offset = count > 4 ? try word(entry + 8, 4) : entry + 8
                    guard count >= 0, offset >= 0, offset <= block.count - count else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    fields[tag] = block.subdata(in: offset..<(offset + count))
                } else if tag == 0x8825 {
                    fields[tag] = block.subdata(in: entry..<(entry + 12))
                }
            }
            return fields
        }
    }

    func testHiddenSecondaryEXIFLocationAndWrittenFieldsAreInspectedAndCleared() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("hidden-secondary.jpg")
        let empty = independentEXIFBlock(little: true)
        let hidden = independentEXIFBlock(little: false, artist: "HIDDEN SECOND AUTHOR",
            copyright: "HIDDEN SECOND COPYRIGHT", includesGPS: true)
        try syntheticJPEG(at: source, replacingEXIFWith: [empty, hidden])
        let original = try Data(contentsOf: source)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let creator = CGImageSourceCopyMetadataAtIndex(image, 0, nil).flatMap {
            CGImageMetadataCopyTagWithPath($0, nil, "dc:creator" as CFString)
        }
        XCTAssertNil(creator,
            "The fixture must keep its secondary author invisible to ImageIO")
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String],
            "The fixture must keep its secondary GPS invisible to ImageIO")
        for scope: PhotoMetadataClearScope in [.location, .writtenInformation, .all] {
            let native = try EXIFOriginalDirectoryPreservation.merge(
                source: original, donor: original, clearingScope: scope)
            let nativeFields = try independentEXIFRootFields(native)
            XCTAssertEqual(nativeFields.count, 2)
            for (index, field) in nativeFields.enumerated() {
                XCTAssertEqual(field[0x8825] != nil, index == 1 && !scope.removesLocation)
                XCTAssertEqual(field[0x013b] != nil, index == 1 && !scope.removesWrittenInformation)
                XCTAssertEqual(field[0x8298] != nil, index == 1 && !scope.removesWrittenInformation)
            }
            let summary = try PhotoMetadataClearSummary.inspect(at: source, scope: scope)
            XCTAssertTrue(summary.hadLocation)
            if scope.removesWrittenInformation { XCTAssertTrue(summary.hadWrittenInformation) }
            XCTAssertNotNil(summary.effectiveScope)
            let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: scope,
                outputDirectory: root)
            guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
                return XCTFail("Hidden secondary EXIF clear failed for \(scope): \(results.first!.outcome)")
            }
            let fields = try independentEXIFRootFields(Data(contentsOf: output))
            XCTAssertEqual(fields.count, 2)
            for (index, field) in fields.enumerated() {
                XCTAssertEqual(field[0x8825] != nil, index == 1 && !scope.removesLocation)
                XCTAssertEqual(field[0x013b] != nil, index == 1 && !scope.removesWrittenInformation)
                XCTAssertEqual(field[0x8298] != nil, index == 1 && !scope.removesWrittenInformation)
            }
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: output)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testLocationClearRetainsIndependentEXIFAuthorsAndCopyrights() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("independent-authors.jpg")
        try syntheticJPEG(at: source, replacingEXIFWith: [
            independentEXIFBlock(little: true, artist: "FIRST ORIGINAL AUTHOR",
                copyright: "FIRST ORIGINAL COPYRIGHT", includesGPS: true),
            independentEXIFBlock(little: false, artist: "SECOND ORIGINAL AUTHOR",
                copyright: "SECOND ORIGINAL COPYRIGHT", includesGPS: true)
        ])
        let original = try Data(contentsOf: source), before = try independentEXIFRootFields(original)
        let results = await PhotoMetadataService.shared.clearLocations(urls: [source], scope: .location,
            outputDirectory: root)
        guard case .success(let output, _) = try XCTUnwrap(results.first).outcome else {
            return XCTFail("Clearing location failed: \(results.first!.outcome)")
        }
        let after = try independentEXIFRootFields(Data(contentsOf: output))
        XCTAssertEqual(after.count, before.count)
        for (index, field) in after.enumerated() {
            XCTAssertNil(field[0x8825])
            XCTAssertEqual(field[0x013b], before[index][0x013b])
            XCTAssertEqual(field[0x8298], before[index][0x8298])
        }
        try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: output)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testDisabledAuthorAndCopyrightWritesRetainEachEXIFBlocksOwnValues() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("disabled-independent-authors.jpg")
        try syntheticJPEG(at: source, replacingEXIFWith: [
            independentEXIFBlock(little: true, artist: "FIRST KEPT AUTHOR", copyright: "FIRST KEPT COPYRIGHT", includesGPS: true),
            independentEXIFBlock(little: false, artist: "SECOND KEPT AUTHOR", copyright: "SECOND KEPT COPYRIGHT", includesGPS: true)
        ])
        let original = try Data(contentsOf: source), before = try independentEXIFRootFields(original)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        for enableContactFields in [false, true] {
            let profile = MetadataProfile(author: "DISABLED NEW AUTHOR", email: "new@example.invalid",
                website: "https://example.invalid/new", copyrightOverride: "DISABLED NEW COPYRIGHT",
                isAuthorEnabled: false, isEmailEnabled: enableContactFields, isWebsiteEnabled: enableContactFields,
                isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0,
                maxMatchInterval: 1)
            let output = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                originalFilename: source.lastPathComponent, point: point, captureDate: date,
                profile: profile, outputDirectory: root)
            let after = try independentEXIFRootFields(Data(contentsOf: output))
            XCTAssertEqual(after.count, before.count)
            for (index, field) in after.enumerated() {
                XCTAssertNotNil(field[0x8825])
                XCTAssertEqual(field[0x013b], before[index][0x013b])
                XCTAssertEqual(field[0x8298], before[index][0x8298])
            }
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: output)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}

extension MediaAuditRegressionTests {
    func testFirstBatchCancellationPreservesCompletedCopyAndRetriesEveryUnprocessedItem() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = (0..<10).map { root.appendingPathComponent("cancel-first-\($0).jpg") }
        for url in urls {
            try syntheticJPEG(at: url, includesAuthor: false, includesXMP: false)
        }
        let originalBytes = try urls.map { try Data(contentsOf: $0) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let dates = Dictionary(uniqueKeysWithValues: urls.map { ($0, date) })
        let kinds = Dictionary(uniqueKeysWithValues: urls.map { ($0, TaggedMediaKind.photo) })
        let gate = MediaAuditConsumerGate()
        let secondURL = urls[1]
        let batch = PhotoEditUndoBatch()
        let task = Task {
            await PhotoMetadataService.shared.process(urls: urls, points: [point], profile: profile,
                fallbackCaptureDates: dates, knownMediaKinds: kinds,
                preferFallbackCaptureDates: Set(urls), outputDirectory: root,
                exportedCopySourceURLs: Set(urls), undoBatch: batch,
                prepareSource: { url in
                    if url == secondURL { await gate.hold() }
                })
        }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.release()
        let output = await task.value

        XCTAssertEqual(output.map(\.sourceURL), urls)
        guard case .success(let completedCopy?, _, _, _, true, .photo)
            = try XCTUnwrap(output.first).outcome else {
            return XCTFail("First JPEG must finish before cancellation: \(output)")
        }
        XCTAssertFalse(output[0].wasUnprocessedWhenCancelled)
        for result in output.dropFirst() {
            XCTAssertTrue(result.wasUnprocessedWhenCancelled)
            guard case .failure(let message) = result.outcome else {
                return XCTFail("Cancelled item must remain explicitly retryable: \(result)")
            }
            XCTAssertEqual(message, L10n.text("已停止处理，可重试。"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: completedCopy.path))
        XCTAssertEqual(batch.changeCount, 1, "Cancellation must not write later outputs")
        let filesAfterCancellation = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(filesAfterCancellation.map { $0.resolvingSymlinksInPath().standardizedFileURL })
            .subtracting(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL }),
            [completedCopy.resolvingSymlinksInPath().standardizedFileURL])

        let retry = PhotoTaggerRetryPolicy.retryableURLs(results: output, availableURLs: Set(urls),
            mode: .copy, modeByURL: [:], replacementOutcomes: [:],
            copyDeliveryOutcomes: nil, savedResultIDs: [])
        XCTAssertEqual(retry, Set(urls.dropFirst()))
        let summary = PhotoTaggerResultSummaryPolicy.summary(results: output, mode: .copy,
            replacementOutcomes: [:])
        XCTAssertEqual(summary.totalCount, 10)
        XCTAssertEqual(summary.matchedCount, 1)
        XCTAssertEqual(summary.resultFailureCount, 9)
        XCTAssertEqual(summary.unmatchedOrUnprocessedCount, 9)
        XCTAssertEqual(summary.completedOutputCount, 1)

        let retryOutput = await PhotoMetadataService.shared.process(
            urls: urls.filter { retry.contains($0) }, points: [point], profile: profile,
            fallbackCaptureDates: dates, knownMediaKinds: kinds,
            preferFallbackCaptureDates: retry, outputDirectory: root)
        let merged = PhotoTaggerRetryPolicy.merging(previous: output, output: retryOutput)
        XCTAssertEqual(merged.map(\.sourceURL), urls)
        XCTAssertEqual(merged.first?.id, output.first?.id,
            "Retry must keep the completed output rather than duplicate it")
        for result in merged {
            guard case .success(let copy?, _, _, _, true, .photo) = result.outcome else {
                return XCTFail("All rows should complete after retry: \(result)")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        }
        let filesAfterRetry = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(filesAfterRetry.map { $0.resolvingSymlinksInPath().standardizedFileURL })
            .subtracting(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL }).count, 10)
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, originalBytes)
        let completedSummary = PhotoTaggerResultSummaryPolicy.summary(results: merged, mode: .copy,
            replacementOutcomes: [:])
        XCTAssertEqual(completedSummary.totalCount, 10)
        XCTAssertEqual(completedSummary.completedOutputCount, 10)
        XCTAssertEqual(completedSummary.unmatchedOrUnprocessedCount, 0)
        XCTAssertTrue(PhotoTaggerRetryPolicy.retryableURLs(results: merged, availableURLs: Set(urls),
            mode: .copy, modeByURL: [:], replacementOutcomes: [:],
            copyDeliveryOutcomes: nil, savedResultIDs: []).isEmpty)
    }

    func testPrecancelledPhotoBatchReturnsEverySelectedItemWithoutReadingOrWriting() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // These sources intentionally do not exist. A cancelled batch must
        // represent them without trying to read or prepare their media bytes.
        let urls = (0..<10).map { root.appendingPathComponent("pre-cancelled-\($0).jpg") }
        let names = Dictionary(uniqueKeysWithValues: urls.enumerated().map {
            ($0.element, "Original \($0.offset).jpg")
        })
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let gate = MediaAuditConsumerGate()
        let batch = PhotoEditUndoBatch()
        let task = Task {
            await gate.hold()
            return await PhotoMetadataService.shared.process(urls: urls, points: [], profile: profile,
                sourceNames: names, outputDirectory: root, exportedCopySourceURLs: Set(urls),
                undoBatch: batch, prepareSource: { _ in
                    XCTFail("A precancelled batch must not prepare a source")
                })
        }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.release()
        let output = await task.value
        XCTAssertEqual(output.map(\.sourceURL), urls)
        XCTAssertEqual(output.map(\.sourceName), urls.map { names[$0]! })
        for result in output {
            XCTAssertTrue(result.wasUnprocessedWhenCancelled)
            guard case .failure(let message) = result.outcome else {
                return XCTFail("Every precancelled item must remain retryable: \(result)")
            }
            XCTAssertEqual(message, L10n.text("已停止处理，可重试。"))
        }
        XCTAssertFalse(batch.hasChanges)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(PhotoTaggerRetryPolicy.retryableURLs(results: output, availableURLs: Set(urls),
            mode: .copy, modeByURL: [:], replacementOutcomes: [:],
            copyDeliveryOutcomes: nil, savedResultIDs: []), Set(urls))
        let summary = PhotoTaggerResultSummaryPolicy.summary(results: output, mode: .copy,
            replacementOutcomes: [:])
        XCTAssertEqual(summary.totalCount, 10)
        XCTAssertEqual(summary.matchedCount, 0)
        XCTAssertEqual(summary.unmatchedOrUnprocessedCount, 10)
        XCTAssertEqual(summary.completedOutputCount, 0)
    }

    func testCancelledRetryKeepsPriorMatchesFailuresAndCompletedCopies() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["completed", "retry-completes", "matched-only", "specific-failure"]
            .map { root.appendingPathComponent($0 + ".jpg") }
        for url in urls {
            try syntheticJPEG(at: url, includesAuthor: false, includesXMP: false)
        }
        let originalBytes = try urls.map { try Data(contentsOf: $0) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let dates = Dictionary(uniqueKeysWithValues: urls.map { ($0, date) })
        let kinds = Dictionary(uniqueKeysWithValues: urls.map { ($0, TaggedMediaKind.photo) })
        let batch = PhotoEditUndoBatch()
        let firstOutput = await PhotoMetadataService.shared.process(urls: [urls[0]],
            points: [point], profile: profile, fallbackCaptureDates: dates,
            knownMediaKinds: kinds, preferFallbackCaptureDates: Set(urls), outputDirectory: root,
            exportedCopySourceURLs: [urls[0]], undoBatch: batch)
        let completed = try XCTUnwrap(firstOutput.first)
        guard case .success(let completedCopy?, _, _, _, true, .photo) = completed.outcome else {
            return XCTFail("Fixture's completed output must be real: \(completed)")
        }
        let priorMatch = TaggedPhotoResult(sourceURL: urls[2], sourceName: urls[2].lastPathComponent,
            outcome: .matchedOnly(point: point, captureDate: date, timeDifference: 0,
                mediaKind: .photo, outputMessage: "Previous output could not be written"))
        let priorFailure = TaggedPhotoResult(sourceURL: urls[3], sourceName: urls[3].lastPathComponent,
            outcome: .failure(message: "Previous specific matching failure"))
        let previous = [completed,
            TaggedPhotoResult(sourceURL: urls[1], sourceName: urls[1].lastPathComponent,
                outcome: .failure(message: "Previous retryable failure")),
            priorMatch, priorFailure]
        let retry = PhotoTaggerRetryPolicy.retryableURLs(results: previous, availableURLs: Set(urls),
            mode: .copy, modeByURL: [:], replacementOutcomes: [:],
            copyDeliveryOutcomes: nil, savedResultIDs: [])
        XCTAssertEqual(retry, Set(urls.dropFirst()))
        let retryURLs = urls.filter { retry.contains($0) }
        let gate = MediaAuditConsumerGate()
        let interruptedURL = urls[2]
        let task = Task {
            await PhotoMetadataService.shared.process(urls: retryURLs,
                points: [point], profile: profile, fallbackCaptureDates: dates,
                knownMediaKinds: kinds, preferFallbackCaptureDates: retry, outputDirectory: root,
                exportedCopySourceURLs: retry, undoBatch: batch, prepareSource: { url in
                    if url == interruptedURL { await gate.hold() }
                })
        }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.release()
        let retryOutput = await task.value
        guard retryOutput.count == retryURLs.count else {
            return XCTFail("Cancelled retry must still represent each requested item: \(retryOutput)")
        }
        XCTAssertEqual(retryOutput.map(\.sourceURL), retryURLs)
        XCTAssertFalse(retryOutput[0].wasUnprocessedWhenCancelled)
        XCTAssertTrue(retryOutput[1].wasUnprocessedWhenCancelled)
        XCTAssertTrue(retryOutput[2].wasUnprocessedWhenCancelled)

        let merged = PhotoTaggerRetryPolicy.merging(previous: previous, output: retryOutput)
        XCTAssertEqual(merged.map(\.sourceURL), urls)
        XCTAssertEqual(merged[0].id, completed.id)
        XCTAssertEqual(merged[1].id, retryOutput[0].id)
        XCTAssertEqual(merged[2].id, priorMatch.id)
        XCTAssertEqual(merged[3].id, priorFailure.id)
        guard case .matchedOnly(let keptPoint, let keptDate, let keptDifference, .photo,
            let keptMessage) = merged[2].outcome else {
            return XCTFail("An unfinished retry must retain its prior matched location")
        }
        XCTAssertEqual(keptPoint, point)
        XCTAssertEqual(keptDate, date)
        XCTAssertEqual(keptDifference, 0)
        XCTAssertEqual(keptMessage, "Previous output could not be written")
        guard case .failure(let keptFailure) = merged[3].outcome else {
            return XCTFail("An unfinished retry must retain its prior failure")
        }
        XCTAssertEqual(keptFailure, "Previous specific matching failure")
        let summary = PhotoTaggerResultSummaryPolicy.summary(results: merged, mode: .copy,
            replacementOutcomes: [:])
        XCTAssertEqual(summary.totalCount, 4)
        XCTAssertEqual(summary.matchedCount, 3)
        XCTAssertEqual(summary.resultFailureCount, 1)
        XCTAssertEqual(summary.completedOutputCount, 2)
        XCTAssertEqual(summary.failedOutputCount, 1)
        XCTAssertEqual(PhotoTaggerRetryPolicy.retryableURLs(results: merged, availableURLs: Set(urls),
            mode: .copy, modeByURL: [:], replacementOutcomes: [:],
            copyDeliveryOutcomes: nil, savedResultIDs: []), Set(urls.suffix(2)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: completedCopy.path))
        XCTAssertEqual(batch.changeCount, 2)
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(files.map { $0.resolvingSymlinksInPath().standardizedFileURL })
            .subtracting(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL }).count, 2,
            "Retry must not regenerate an already completed copy or write cancelled ones")
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, originalBytes)
    }
}

extension MediaAuditRegressionTests {
    func testMOVCoordinatesUseASCIILeadingZerosAndPreserveVideoThroughCopyUpdateAndUndo() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReviewSampleTestResources.videoURL()
        let fixtureHash = try downloadedFileHash(fixture)
        let baseline = try await downloadedVideoContent(fixture)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let cases: [(Double, Double, Double, String)] = [
            (1.3, 103.8, -4.125, "+01.30000+103.80000-4.125/"),
            (40.7, -74, 0, "+40.70000-074.00000+0.000/"),
            (-5.7, -40.2, -0.0, "-05.70000-040.20000-0.000/"),
            (0, 0, 0, "+00.00000+000.00000+0.000/"),
            (-0.0, -0.0, -0.0, "-00.00000-000.00000-0.000/"),
            (9.9999996, 99.9999996, 0.0006, "+10.00000+100.00000+0.001/"),
            (89.9999996, 179.9999996, 123.4567, "+90.00000+180.00000+123.457/"),
            (-89.9999996, -179.9999996, -123.4567, "-90.00000-180.00000-123.457/"),
            (90, 180, 0, "+90.00000+180.00000+0.000/"),
            (-90, -180, 0, "-90.00000-180.00000+0.000/"),
            (45.6, 126.5, 4, "+45.60000+126.50000+4.000/")
        ]
        for (index, entry) in cases.enumerated() {
            let (latitude, longitude, altitude, expected) = entry
            let source = root.appendingPathComponent("coordinate-\(index).mov")
            try FileManager.default.copyItem(at: fixture, to: source)
            let originalHash = try downloadedFileHash(source)
            let point = LocationPoint(timestamp: date, latitude: latitude, longitude: longitude,
                altitude: altitude, horizontalAccuracy: 5, source: .importedGPX)
            let output = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                profile: profile, fallbackCaptureDates: [source: date],
                preferFallbackCaptureDates: [source], fileReplacementURLs: [source], outputDirectory: root)
            let result = try XCTUnwrap(output.first)
            guard case .success(let copy?, _, _, _, true, .video) = result.outcome else {
                return XCTFail("MOV coordinate \(index) was not written: \(result.outcome)")
            }
            XCTAssertNotEqual(copy, source)
            XCTAssertEqual(try downloadedFileHash(source), originalHash,
                "Generating a GPS copy must not update its source")
            try await requireGeneratedMOVLocations(copy, expected: [expected])
            for item in try await downloadedAllVideoMetadata(copy)
                where VideoMetadataRetentionPolicy.isLocationIdentifier(item.identifier) {
                let value = try await item.load(.stringValue)
                let actual = try XCTUnwrap(value)
                XCTAssertTrue(actual.utf8.allSatisfy { $0 < 128 && $0 != 32 },
                    "Written ISO 6709 coordinates must contain only ASCII and no padding spaces")
            }
            try await requireDownloadedVideoContent(copy, matches: baseline)

            // The same verified copy is also the UI's staged file-update output.
            // Exercise its atomic replacement and byte-exact undo at a small
            // latitude, negative zero, and the rounded pole/dateline boundary.
            if [0, 4, 6].contains(index) {
                let undo = PhotoEditUndoBatch()
                try await PhotoMetadataService.shared.replaceOriginalFile(at: source, with: copy,
                    expectedFingerprint: result.sourceFingerprint, undoBatch: undo)
                try await requireGeneratedMOVLocations(source, expected: [expected])
                try await requireDownloadedVideoContent(source, matches: baseline)
                let report = await undo.undo()
                XCTAssertEqual(report.restoredCount, 1, "\(report.errors)")
                XCTAssertEqual(report.remainingCount, 0)
                XCTAssertTrue(report.errors.isEmpty)
                XCTAssertEqual(try downloadedFileHash(source), originalHash)
            }
        }
        XCTAssertEqual(try downloadedFileHash(fixture), fixtureHash)
    }

    func testISOVideoSmallLatitudeAndLongitudeStillPreserveEncodedContent() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReviewSampleTestResources.videoURL()
        let fixtureHash = try downloadedFileHash(fixture)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        for type: AVFileType in [.mp4, .m4v] {
            let source = root.appendingPathComponent(type == .mp4 ? "source.mp4" : "source.m4v")
            let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: fixture),
                presetName: AVAssetExportPresetPassthrough))
            try await exporter.export(to: source, as: type)
            let originalHash = try downloadedFileHash(source)
            let baseline = try await downloadedVideoContent(source)
            for (latitude, longitude) in [(1.3, 103.8), (40.7, -74.0)] {
                let point = LocationPoint(timestamp: date, latitude: latitude, longitude: longitude,
                    horizontalAccuracy: 5, source: .importedGPX)
                let output = await PhotoMetadataService.shared.process(urls: [source], points: [point],
                    profile: profile, fallbackCaptureDates: [source: date],
                    preferFallbackCaptureDates: [source], outputDirectory: root)
                guard case .success(let copy?, _, _, _, true, .video) = try XCTUnwrap(output.first).outcome else {
                    return XCTFail("\(type.rawValue) no longer writes GPS at \(latitude), \(longitude)")
                }
                let metadata = try await downloadedAllVideoMetadata(copy)
                XCTAssertTrue(metadata.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) })
                try await requireDownloadedVideoContent(copy, matches: baseline)
                XCTAssertEqual(try downloadedFileHash(source), originalHash)
            }
        }
        XCTAssertEqual(try downloadedFileHash(fixture), fixtureHash)
    }
}

extension MediaAuditRegressionTests {
    func testMovieHeaderCreationDatesMatchExactGPXAndApplyClockCorrectionOnlyOnce() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embeddedDate = Date(timeIntervalSince1970: 1_262_908_262)
        let fileDate = Date(timeIntervalSince1970: 1_750_000_000)
        for (type, version) in [(AVFileType.mov, UInt8(0)), (.mov, 1), (.mp4, 0), (.mp4, 1)] {
            let source = try await generatedMovieDateFixture(in: root, type: type,
                headerDate: embeddedDate, headerVersion: version)
            let asset = AVURLAsset(url: source)
            let common = try await asset.load(.commonMetadata)
            XCTAssertTrue(AVMetadataItem.metadataItems(from: common,
                filteredByIdentifier: .commonIdentifierCreationDate).isEmpty,
                "The regression must exercise a real movie-header date absent from common metadata")
            let creationItem = try await asset.load(.creationDate)
            let creation = try XCTUnwrap(creationItem)
            let actualEmbeddedDate = try await creation.load(.dateValue)
            XCTAssertEqual(actualEmbeddedDate, embeddedDate)
            try FileManager.default.setAttributes([.creationDate: fileDate, .modificationDate: fileDate],
                ofItemAtPath: source.path)
            let original = try Data(contentsOf: source)
            let baseline = try await downloadedVideoContent(source)
            for clock in [-3_600, 3_600] {
                let point = try exactMovieDateGPXPoint(embeddedDate.addingTimeInterval(Double(clock)))
                let profile = movieDateProfile(clock: clock)
                let copy = try await requireMovieDateMatch(source, point: point, profile: profile, root: root)
                try await requireDownloadedVideoContent(copy, matches: baseline)
                let copyBytes = try Data(contentsOf: copy)
                _ = try await requireMovieDateMatch(copy, point: point, profile: profile, root: root)
                XCTAssertEqual(try Data(contentsOf: copy), copyBytes,
                    "Rematching must not update its input or apply the clock offset twice")
                XCTAssertEqual(try Data(contentsOf: source), original)
            }
        }
    }

    func testExplicitVideoCreationMetadataAndPhotosDatePrecedeConflictingMovieHeader() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let explicitDate = Date(timeIntervalSince1970: 1_700_000_000)
        let photosDate = Date(timeIntervalSince1970: 1_600_000_000)
        for type: AVFileType in [.mov, .mp4] {
            let source = try await generatedMovieDateFixture(in: root, type: type,
                headerDate: Date(timeIntervalSince1970: 1_262_908_262),
                explicitCreationDate: "2023-11-14T17:13:20-0500")
            let common = try await AVURLAsset(url: source).load(.commonMetadata)
            let creation = try XCTUnwrap(AVMetadataItem.metadataItems(from: common,
                filteredByIdentifier: .commonIdentifierCreationDate).first)
            let actualExplicitDate = try await creation.load(.dateValue)
            XCTAssertEqual(actualExplicitDate, explicitDate,
                "The explicit offset must stay absolute despite the configured camera zone")
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_750_000_000)],
                ofItemAtPath: source.path)
            let original = try Data(contentsOf: source)
            _ = try await requireMovieDateMatch(source, point: exactMovieDateGPXPoint(explicitDate),
                profile: movieDateProfile(clock: 0), root: root)
            _ = try await requireMovieDateMatch(source, point: exactMovieDateGPXPoint(photosDate),
                profile: movieDateProfile(clock: 0), root: root, photosDate: photosDate)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testVideoZeroMovieHeaderWithoutCreationMetadataUsesFilesystemDate() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (type, version) in [(AVFileType.mov, UInt8(0)), (.mov, 1), (.mp4, 0), (.mp4, 1)] {
            let source = try await generatedMovieDateFixture(in: root, type: type,
                headerDate: nil, headerVersion: version)
            let asset = AVURLAsset(url: source)
            let common = try await asset.load(.commonMetadata)
            XCTAssertTrue(AVMetadataItem.metadataItems(from: common,
                filteredByIdentifier: .commonIdentifierCreationDate).isEmpty)
            let creation = try await asset.load(.creationDate)
            XCTAssertNil(creation, "An unknown zero movie-header date must not become a 1904 observation")
            try FileManager.default.setAttributes([.creationDate: fileDate, .modificationDate: fileDate],
                ofItemAtPath: source.path)
            let original = try Data(contentsOf: source)
            let point = try exactMovieDateGPXPoint(fileDate)
            let copy = try await requireMovieDateMatch(source, point: point,
                profile: movieDateProfile(clock: 0), root: root)
            let copiedCreation = try await AVURLAsset(url: copy).load(.creationDate)
            XCTAssertNil(copiedCreation, "Passthrough must preserve an unknown zero header")
            _ = try await requireMovieDateMatch(copy, point: point,
                profile: movieDateProfile(clock: 0), root: root)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }

    func testMovieCreationPreservationHandlesHeaderVersionsAndRejectsUnsafeTargetsWithoutMutation() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_262_908_262)
        for (inputVersion, outputVersion) in [(UInt8(0), UInt8(1)), (1, 0), (1, 1), (0, 0)] {
            let source = try await generatedMovieDateFixture(in: root, type: .mov,
                headerDate: date, headerVersion: inputVersion)
            let target = try await generatedMovieDateFixture(in: root, type: .mov,
                headerDate: Date(timeIntervalSince1970: 1_700_000_000), headerVersion: outputVersion)
            let sourceBytes = try Data(contentsOf: source)
            let before = try Data(contentsOf: target)
            try ISOVideoMetadataEditor.preserveMovieCreationDate(from: source, at: target)
            let item = try await AVURLAsset(url: target).load(.creationDate)
            let actualDate = try await XCTUnwrap(item).load(.dateValue)
            XCTAssertEqual(actualDate, date)
            var after = try Data(contentsOf: target)
            let marker = try XCTUnwrap(before.range(of: Data("mvhd".utf8)))
            let start = marker.upperBound + 4
            let creation = start..<(start + (outputVersion == 0 ? 4 : 8))
            after.replaceSubrange(creation, with: before[creation])
            XCTAssertEqual(after, before,
                "Preserving creation must leave all track, timing and modification bytes unchanged")
            XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        }

        let future = try await generatedMovieDateFixture(in: root, type: .mov,
            headerDate: Date(timeIntervalSince1970: 3_000_000_000), headerVersion: 1)
        let futureTarget = try await generatedMovieDateFixture(in: root, type: .mov,
            headerDate: date, headerVersion: 1)
        try ISOVideoMetadataEditor.preserveMovieCreationDate(from: future, at: futureTarget)
        let futureItem = try await AVURLAsset(url: futureTarget).load(.creationDate)
        let retainedFutureDate = try await XCTUnwrap(futureItem).load(.dateValue)
        XCTAssertEqual(retainedFutureDate, Date(timeIntervalSince1970: 3_000_000_000))
        let target = try await generatedMovieDateFixture(in: root, type: .mov, headerDate: date)
        let before = try Data(contentsOf: target)
        XCTAssertThrowsError(try ISOVideoMetadataEditor.preserveMovieCreationDate(from: future, at: target),
            "A v1 date that cannot fit v0 must fail instead of truncating")
        XCTAssertEqual(try Data(contentsOf: target), before)

        let valid = try await generatedMovieDateFixture(in: root, type: .mov, headerDate: date)
        let validBytes = try Data(contentsOf: valid)
        var unsupported = before
        let header = try XCTUnwrap(unsupported.range(of: Data("mvhd".utf8)))
        unsupported[header.upperBound] = 2
        try unsupported.write(to: target)
        XCTAssertThrowsError(try ISOVideoMetadataEditor.preserveMovieCreationDate(from: valid, at: target))
        XCTAssertEqual(try Data(contentsOf: target), unsupported)

        // Duplicate only the generated fixture's terminal mvhd box. Both an
        // ambiguous source and an ambiguous output must fail before any write.
        var duplicated = validBytes
        let marker = try XCTUnwrap(duplicated.range(of: Data("mvhd".utf8)))
        let movie = try XCTUnwrap(duplicated.range(of: Data("moov".utf8)))
        func word(_ start: Int) -> Int {
            duplicated[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let headerStart = marker.lowerBound - 4
        let headerSize = word(headerStart)
        let movieStart = movie.lowerBound - 4
        let movieSize = word(movieStart)
        XCTAssertEqual(movieStart + movieSize, duplicated.count)
        duplicated.append(Data(duplicated[headerStart..<(headerStart + headerSize)]))
        let size = UInt32(movieSize + headerSize)
        duplicated.replaceSubrange(movieStart..<(movieStart + 4), with: [
            UInt8(size >> 24), UInt8(truncatingIfNeeded: size >> 16),
            UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)
        ])
        try duplicated.write(to: target)
        XCTAssertThrowsError(try ISOVideoMetadataEditor.preserveMovieCreationDate(from: valid, at: target))
        XCTAssertEqual(try Data(contentsOf: target), duplicated)
        try before.write(to: target)
        try duplicated.write(to: valid)
        XCTAssertThrowsError(try ISOVideoMetadataEditor.preserveMovieCreationDate(from: valid, at: target))
        XCTAssertEqual(try Data(contentsOf: target), before)
        XCTAssertEqual(try Data(contentsOf: valid), duplicated)
    }

    private func movieDateProfile(clock: Int) -> MetadataProfile {
        MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "Asia/Shanghai", cameraClockOffsetSeconds: clock, maxMatchInterval: 0.001)
    }

    private func exactMovieDateGPXPoint(_ date: Date) throws -> LocationPoint {
        let text = """
        <gpx version="1.1" creator="Movie date regression" xmlns="http://www.topografix.com/GPX/1/1">
        <trk><trkseg><trkpt lat="31.2" lon="121.4"><ele>4</ele>
        <time>\(ISO8601DateFormatter().string(from: date))</time></trkpt></trkseg></trk></gpx>
        """
        return try XCTUnwrap(GPXImporter.points(from: Data(text.utf8)).first)
    }

    private func requireMovieDateMatch(_ source: URL, point: LocationPoint, profile: MetadataProfile,
                                       root: URL, photosDate: Date? = nil) async throws -> URL {
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: photosDate.map { [source: $0] } ?? [:],
            knownMediaKinds: [source: .video], outputDirectory: root)
        guard case .success(let copy?, let matched, let date, let difference, true, .video) = results.first?.outcome else {
            XCTFail("Real movie date did not match and export: \(results)")
            throw DownloadedMediaFailure(message: "Movie date match failed")
        }
        XCTAssertEqual(matched.id, point.id)
        XCTAssertEqual(date, point.timestamp)
        XCTAssertEqual(difference, 0, accuracy: 0.000_001)
        return copy
    }

    /// Repackages four existing compressed sample frames with the SDK. Header
    /// dates are set independently of metadata and filesystem dates below.
    private func generatedMovieDateFixture(in root: URL, type: AVFileType, headerDate: Date?,
                                            explicitCreationDate: String? = nil,
                                            headerVersion: UInt8 = 0) async throws -> URL {
        let source = try ReviewSampleTestResources.videoURL()
        let originalHash = try downloadedFileHash(source)
        defer { XCTAssertEqual(try? downloadedFileHash(source), originalHash) }
        let outputURL = root.appendingPathComponent("movie-date-\(UUID().uuidString).\(type == .mov ? "mov" : "mp4")")
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        try requireDownloadedMedia(reader.canAdd(output), "Cannot read compressed movie fixture")
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: type)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        input.metadata = []
        writer.metadata = []
        if let explicitCreationDate {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataCreationDate
            item.value = explicitCreationDate as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = [item]
        }
        try requireDownloadedMedia(writer.canAdd(input), "Cannot create compressed movie fixture")
        writer.add(input)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting(), reader.startReading() else {
            throw writer.error ?? reader.error ?? DownloadedMediaFailure(message: "Movie fixture did not start")
        }
        writer.startSession(atSourceTime: .zero)
        let deadline = Date().addingTimeInterval(15)
        var count = 0
        while let buffer = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData {
                try requireDownloadedMedia(writer.status == .writing && Date() < deadline,
                    "Movie fixture writer timed out")
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.append(buffer) else {
                throw writer.error ?? DownloadedMediaFailure(message: "Movie fixture append failed")
            }
            count += 1
            if count == 4 { break }
        }
        XCTAssertEqual(count, 4)
        reader.cancelReading()
        input.markAsFinished()
        await writer.finishWriting()
        try requireDownloadedMedia(writer.status == .completed, "Movie fixture did not finish")
        try setMovieFixtureHeaderDate(headerDate, at: outputURL, version: headerVersion)
        return outputURL
    }

    private func setMovieFixtureHeaderDate(_ date: Date?, at url: URL, version desiredVersion: UInt8) throws {
        var bytes = try Data(contentsOf: url)
        func number(_ start: Int, width: Int) -> UInt64 {
            bytes[start..<(start + width)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        func payload(_ kind: String, in range: Range<Int>) throws -> Range<Int> {
            var cursor = range.lowerBound
            while cursor + 8 <= range.upperBound {
                let shortSize = number(cursor, width: 4)
                let header = shortSize == 1 ? 16 : 8
                try requireDownloadedMedia(cursor + header <= range.upperBound, "Truncated fixture box")
                let size = shortSize == 0 ? UInt64(range.upperBound - cursor)
                    : shortSize == 1 ? number(cursor + 8, width: 8) : shortSize
                try requireDownloadedMedia(size >= UInt64(header) && size <= UInt64(range.upperBound - cursor),
                    "Invalid fixture box size")
                let end = cursor + Int(size)
                if String(decoding: bytes[(cursor + 4)..<(cursor + 8)], as: UTF8.self) == kind {
                    return (cursor + header)..<end
                }
                cursor = end
            }
            throw DownloadedMediaFailure(message: "Missing \(kind) movie fixture box")
        }
        let movie = try payload("moov", in: 0..<bytes.count)
        var header = try payload("mvhd", in: movie)
        try requireDownloadedMedia(header.count >= 12, "Missing movie-header date fields")
        try requireDownloadedMedia(desiredVersion == 0 || desiredVersion == 1, "Invalid fixture header version")
        if desiredVersion == 1 && bytes[header.lowerBound] == 0 {
            // AVAssetWriter emits v0 with moov at EOF. Upgrade only this
            // generated fixture; compressed media stays before the movie box.
            try requireDownloadedMedia(movie.upperBound == bytes.count && header.count >= 100,
                "Fixture must have a complete terminal v0 movie header")
            let start = header.lowerBound
            func word(_ value: UInt64, width: Int) -> Data {
                Data((0..<width).map { UInt8(truncatingIfNeeded: value >> ((width - 1 - $0) * 8)) })
            }
            var upgraded = Data([1]) + bytes[(start + 1)..<(start + 4)]
            upgraded.append(word(number(start + 4, width: 4), width: 8))
            upgraded.append(word(number(start + 8, width: 4), width: 8))
            upgraded.append(bytes[(start + 12)..<(start + 16)])
            upgraded.append(word(number(start + 16, width: 4), width: 8))
            upgraded.append(bytes[(start + 20)..<header.upperBound])
            bytes.replaceSubrange(header, with: upgraded)
            bytes.replaceSubrange((start - 8)..<(start - 4), with: word(UInt64(upgraded.count + 8), width: 4))
            bytes.replaceSubrange((movie.lowerBound - 8)..<(movie.lowerBound - 4),
                with: word(UInt64(movie.count + 8 + 12), width: 4))
            header = try payload("mvhd", in: payload("moov", in: 0..<bytes.count))
        }
        let version = bytes[header.lowerBound]
        try requireDownloadedMedia(version == 0 || version == 1, "Unsupported fixture movie header version")
        try requireDownloadedMedia(version == desiredVersion, "Fixture header version did not match its requested form")
        let width = version == 0 ? 4 : 8
        let value = date.map { $0.timeIntervalSince1970 + 2_082_844_800 } ?? 0
        try requireDownloadedMedia(value.isFinite && value >= 0
            && value <= (width == 4 ? Double(UInt32.max) : Double(Int64.max)),
            "Fixture movie date is out of its bounded test range")
        let seconds = UInt64(value)
        let start = header.lowerBound + 4
        try requireDownloadedMedia(start + width <= header.upperBound, "Truncated movie date")
        bytes.replaceSubrange(start..<(start + width), with: (0..<width).map {
            UInt8(truncatingIfNeeded: seconds >> ((width - 1 - $0) * 8))
        })
        try bytes.write(to: url)
    }
}

extension MediaAuditRegressionTests {
    private func photoshopTestResource(_ id: UInt16, data: Data, padding: UInt8? = 0) -> Data {
        var block = Data("8BIM".utf8)
        block.append(contentsOf: [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 0, 0])
        block.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: data.count >> (24 - $0 * 8)) })
        block.append(data)
        if data.count % 2 == 1, let padding { block.append(padding) }
        return block
    }

    private func jpegWithPhotoshopTestPayload(_ base: Data, payload: Data) throws -> Data {
        let bytes = [UInt8](base)
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let header = Data("Photoshop 3.0\0".utf8)
        let length = payload.count + 2
        var output = Data([0xff, 0xd8, 0xff, 0xed, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]) + payload
        var cursor = 2
        while cursor < bytes.count {
            let start = cursor
            guard bytes[cursor] == 0xff else { throw CocoaError(.fileReadCorruptFile) }
            while cursor < bytes.count, bytes[cursor] == 0xff { cursor += 1 }
            guard cursor < bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let marker = bytes[cursor]
            cursor += 1
            if marker == 0xda || marker == 0xd9 {
                output.append(contentsOf: bytes[start...])
                return output
            }
            guard cursor + 2 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let count = Int(bytes[cursor]) * 256 + Int(bytes[cursor + 1])
            guard count >= 2, cursor + count <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let body = Data(bytes[(cursor + 2)..<(cursor + count)])
            if marker != 0xed || !body.starts(with: header) {
                output.append(contentsOf: bytes[start..<(cursor + count)])
            }
            cursor += count
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private func photoshopTestPayload(in jpeg: Data) throws -> Data {
        let bytes = [UInt8](jpeg)
        let header = Data("Photoshop 3.0\0".utf8)
        var cursor = 2
        while cursor + 4 <= bytes.count {
            guard bytes[cursor] == 0xff else { throw CocoaError(.fileReadCorruptFile) }
            while cursor < bytes.count, bytes[cursor] == 0xff { cursor += 1 }
            guard cursor < bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let marker = bytes[cursor]
            cursor += 1
            if marker == 0xda || marker == 0xd9 { break }
            guard cursor + 2 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let count = Int(bytes[cursor]) * 256 + Int(bytes[cursor + 1])
            guard count >= 2, cursor + count <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let body = Data(bytes[(cursor + 2)..<(cursor + count)])
            cursor += count
            if marker == 0xed, body.starts(with: header) { return body }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func testJPEGPhotoshopPaddingRetainsPrivateResourcesAndImageData() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let baseURL = root.appendingPathComponent("base.jpeg")
        try syntheticJPEG(at: baseURL, userComment: "Field notes\nsecond line")
        let base = try Data(contentsOf: baseURL)
        let header = Data("Photoshop 3.0\0".utf8)
        let privateData = Data([0, 0xff, 0x10]) + Data("opaque-camera".utf8)
        let privateBlock = photoshopTestResource(0x0fa1, data: privateData)
        let oldIIM = Data([0x1c, 2, 0x50, 0, 2]) + Data("OA".utf8)
        let newIIM = Data([0x1c, 2, 0x50, 0, 2]) + Data("NA".utf8)
        let digest = Data(repeating: 0x4d, count: 16)
        func witnessed(_ iim: Data, includesPrivate: Bool) -> Data {
            header + (includesPrivate ? privateBlock : Data())
                + photoshopTestResource(0x0404, data: iim, padding: nil)
                + photoshopTestResource(0x0425, data: digest) + Data([0xbe])
        }
        func canonical(_ iim: Data, includesPrivate: Bool, padding: UInt8, includesDigest: Bool = true) -> Data {
            header + (includesPrivate ? privateBlock : Data())
                + photoshopTestResource(0x0404, data: iim, padding: padding)
                + (includesDigest ? photoshopTestResource(0x0425, data: digest) : Data())
        }
        let cases: [(String, Data, Data, Bool)] = [
            ("both-witnessed", witnessed(oldIIM, includesPrivate: true), witnessed(newIIM, includesPrivate: false), true),
            ("source-witnessed", witnessed(oldIIM, includesPrivate: true), canonical(newIIM, includesPrivate: false, padding: 0), true),
            ("donor-witnessed", canonical(oldIIM, includesPrivate: true, padding: 0), witnessed(newIIM, includesPrivate: false), true),
            ("canonical-nonzero-between", canonical(oldIIM, includesPrivate: true, padding: 0xbe), canonical(newIIM, includesPrivate: false, padding: 0xa7), true),
            ("canonical-nonzero-final", canonical(oldIIM, includesPrivate: true, padding: 0xbe, includesDigest: false), canonical(newIIM, includesPrivate: false, padding: 0xa7, includesDigest: false), false),
            ("legacy-zero-tail", canonical(oldIIM, includesPrivate: true, padding: 0) + Data([0]), canonical(newIIM, includesPrivate: false, padding: 0) + Data([0]), true)
        ]
        for (label, sourcePayload, donorPayload, includesDigest) in cases {
            let source = root.appendingPathComponent("\(label)-source.jpg")
            let donor = root.appendingPathComponent("\(label)-donor.jpg")
            let original = try jpegWithPhotoshopTestPayload(base, payload: sourcePayload)
            try original.write(to: source)
            try jpegWithPhotoshopTestPayload(base, payload: donorPayload).write(to: donor)
            try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL: source, metadataURL: donor)
            let result = try Data(contentsOf: donor)
            let expected = header + privateBlock + photoshopTestResource(0x0404, data: newIIM)
                + (includesDigest ? photoshopTestResource(0x0425, data: digest) : Data())
            XCTAssertEqual(try photoshopTestPayload(in: result), expected, label)
            XCTAssertEqual(try Data(contentsOf: source), original, "The source must remain unchanged")
            XCTAssertEqual(try PhotoLibraryImagePreservation.jpegImageData(at: source),
                           try PhotoLibraryImagePreservation.jpegImageData(at: donor), label)
            try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: donor)
            let before = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
            let after = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
            let beforeXMP = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(before, 0, nil))
            let afterXMP = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(after, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(beforeXMP, nil, "audit:Marker" as CFString) as String?, "preserve-custom")
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(afterXMP, nil, "audit:Marker" as CFString) as String?, "preserve-custom", label)
        }
    }

    func testJPEGPhotoshopMalformedResourceTailsRefuseWithoutModifyingFiles() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let baseURL = root.appendingPathComponent("base.jpeg")
        try syntheticJPEG(at: baseURL, userComment: "Field notes\nsecond line")
        let base = try Data(contentsOf: baseURL)
        let header = Data("Photoshop 3.0\0".utf8)
        let oldIIM = Data([0x1c, 2, 0x50, 0, 2]) + Data("OA".utf8)
        let newIIM = Data([0x1c, 2, 0x50, 0, 2]) + Data("NA".utf8)
        let digest = Data(repeating: 0x4d, count: 16)
        let validSource = header + photoshopTestResource(0x0404, data: oldIIM) + photoshopTestResource(0x0425, data: digest)
        let validDonor = header + photoshopTestResource(0x0404, data: newIIM) + photoshopTestResource(0x0425, data: digest)
        let even = header + photoshopTestResource(0x0404, data: Data([1, 2, 3, 4])) + photoshopTestResource(0x0425, data: digest)
        var truncated = photoshopTestResource(0x0404, data: newIIM)
        truncated.removeLast(3)
        let witnessed = header + photoshopTestResource(0x0404, data: newIIM, padding: nil)
            + photoshopTestResource(0x0425, data: digest) + Data([0xbe])
        let cases: [(String, Data)] = [
            ("no-layout-nonzero-tail", even + Data([0xbe])),
            ("two-byte-tail", even + Data([0xbe, 0xbe])),
            ("witnessed-two-byte-tail", witnessed + Data([0xbe])),
            ("truncated-resource", header + truncated),
            ("out-of-bounds-name", header + Data("8BIM".utf8) + Data([0x04, 0x04, 0xff, 0, 0, 0, 0, 0])),
            ("out-of-bounds-data-size", header + Data("8BIM".utf8) + Data([0x04, 0x04, 0, 0, 0xff, 0xff, 0xff, 0xff, 1, 2])),
            ("invalid-resource-header", header + Data("8BIN".utf8) + Data(repeating: 0, count: 12)),
            ("missing-pad-invalid-next-header", header + photoshopTestResource(0x0404, data: newIIM, padding: nil)
                + Data("8BIN".utf8) + Data(repeating: 0, count: 24) + Data([0xbe]))
        ]
        for (label, payload) in cases {
            for side in ["source", "donor"] {
                let source = root.appendingPathComponent("\(label)-\(side)-source.jpg")
                let donor = root.appendingPathComponent("\(label)-\(side)-donor.jpg")
                let original = try jpegWithPhotoshopTestPayload(base, payload: side == "source" ? payload : validSource)
                let donorBefore = try jpegWithPhotoshopTestPayload(base, payload: side == "donor" ? payload : validDonor)
                try original.write(to: source)
                try donorBefore.write(to: donor)
                var rejected = false
                do { try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL: source, metadataURL: donor) }
                catch { rejected = true }
                XCTAssertTrue(rejected, "Malformed layout unexpectedly accepted: \(label) \(side)")
                XCTAssertEqual(try Data(contentsOf: source), original, label)
                XCTAssertEqual(try Data(contentsOf: donor), donorBefore, label)
            }
        }
    }
}

extension MediaAuditRegressionTests {
    /// Anonymous EXIF with a valid primary graph and an empty IFD1 whose final
    /// YResolution lacks only its denominator. There is no thumbnail payload.
    private func emptyTruncatedThumbnailEXIF(
        little: Bool, artist: Bool = false, copyright: Bool = false,
        nativeGPS: Bool = false, thumbnailPayload: Bool = false,
        corruptPrimary: Bool = false, missingTailBytes: Int = 4
    ) -> Data {
        func word(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).map { UInt8(truncatingIfNeeded:
                value >> (8 * (little ? $0 : size - 1 - $0))) })
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> Data {
            var result = word(tag, 2) + word(type, 2) + word(count, 4)
            if type == 3, count == 1 { result.append(word(value, 2) + Data(count: 2)) }
            else { result.append(word(value, 4)) }
            return result
        }
        let rootCount = 5 + (artist ? 1 : 0) + (copyright ? 1 : 0) + (nativeGPS ? 1 : 0)
        let rootEnd = 8 + 2 + rootCount * 12 + 4
        var tiff = Data(little ? [0x49, 0x49] : [0x4d, 0x4d]) + word(42, 2) + word(8, 4)
        tiff.append(Data(count: rootEnd - 8))
        let rootX = tiff.count
        tiff.append(word(72, 4) + word(1, 4))
        let rootY = tiff.count
        tiff.append(word(72, 4) + word(1, 4))
        let exifOffset = tiff.count
        tiff.append(word(2, 2))
        tiff.append(entry(0xa002, 4, 1, 8))
        tiff.append(entry(0xa003, 4, 1, 12))
        tiff.append(word(0, 4))
        var rootEntries: [(Int, Data)] = [
            (0x0112, entry(0x0112, 3, 1, 1)),
            (0x011a, entry(0x011a, 5, 1, rootX)),
            (0x011b, entry(0x011b, 5, 1, rootY)),
            (0x0128, entry(0x0128, 3, 1, 2)),
            (0x8769, entry(0x8769, 4, 1, corruptPrimary ? 0xffffff00 : exifOffset))
        ]
        for (tag, enabled, value) in [(0x013b, artist, "Native fixture author"),
                                       (0x8298, copyright, "Native fixture copyright")] where enabled {
            let text = Data(value.utf8) + Data([0])
            rootEntries.append((tag, entry(tag, 2, text.count, tiff.count)))
            tiff.append(text)
        }
        if nativeGPS {
            if tiff.count % 2 != 0 { tiff.append(0) }
            rootEntries.append((0x8825, entry(0x8825, 4, 1, tiff.count)))
            tiff.append(Data(count: 6))
        }
        var thumbnailOffset = 0
        if thumbnailPayload {
            thumbnailOffset = tiff.count
            tiff.append(Data([0xff, 0xd8, 0xff, 0xd9]))
        }
        if tiff.count % 2 != 0 { tiff.append(0) }
        let ifd1Offset = tiff.count
        var root = word(rootCount, 2)
        for field in rootEntries.sorted(by: { $0.0 < $1.0 }) { root.append(field.1) }
        root.append(word(ifd1Offset, 4))
        tiff.replaceSubrange(8..<rootEnd, with: root)
        let thumbnailCount = thumbnailPayload ? 9 : 7
        let thumbnailTableEnd = ifd1Offset + 2 + thumbnailCount * 12 + 4
        var thumbnailEntries: [(Int, Data)] = [
            (0x0103, entry(0x0103, 3, 1, 6)),
            (0x0112, entry(0x0112, 3, 1, 1)),
            (0x011a, entry(0x011a, 5, 1, thumbnailTableEnd)),
            (0x011b, entry(0x011b, 5, 1, thumbnailTableEnd + 8)),
            (0x0128, entry(0x0128, 3, 1, 2)),
            (0xa002, entry(0xa002, 4, 1, 8)),
            (0xa003, entry(0xa003, 4, 1, 12))
        ]
        if thumbnailPayload {
            thumbnailEntries.append((0x0201, entry(0x0201, 4, 1, thumbnailOffset)))
            thumbnailEntries.append((0x0202, entry(0x0202, 4, 1, 4)))
        }
        tiff.append(word(thumbnailCount, 2))
        for field in thumbnailEntries.sorted(by: { $0.0 < $1.0 }) { tiff.append(field.1) }
        tiff.append(word(0, 4))
        tiff.append(word(72, 4) + word(1, 4) + word(72, 4) + word(1, 4))
        tiff.removeLast(missingTailBytes)
        return tiff
    }

    func testEmptyTruncatedThumbnailJPEGWritesClearAndRematchWithoutChangingNativeEXIF() async throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let auxiliaryURL = root.appendingPathComponent("auxiliary.jpg")
        try syntheticJPEG(at: auxiliaryURL, includesAuthor: false, includesXMP: false, orientation: 1)
        let auxiliary = try Data(contentsOf: auxiliaryURL)
        func be(_ value: Int, _ size: Int) -> Data {
            Data((0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/audit/"
          audit:Marker="keep-primary-camera-metadata"/>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        for little in [false, true] {
            for multiPicture in [false, true] {
                let block = emptyTruncatedThumbnailEXIF(little: little)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.validateTIFF(block),
                    "General TIFF validation must retain its strict allocation checks")
                XCTAssertNoThrow(try EXIFOriginalDirectoryPreservation.validateTIFF(
                    block, allowingVerbatimEmptyThumbnail: true))
                let source = root.appendingPathComponent("empty-thumbnail-\(little)-\(multiPicture).jpg")
                try syntheticJPEG(at: source, replacingEXIFWith: [block])
                let plain = try Data(contentsOf: source)
                let primary = plain.prefix(2) + (try JPEGXMPPacketWriter.segments(xmp: packet)) + plain.dropFirst(2)
                var original = primary
                if multiPicture {
                    let firstSize = primary.count + 78
                    var mpf = Data("MPF\0MM\0*".utf8) + be(8, 4) + be(2, 2)
                    mpf.append(be(0xb001, 2) + be(4, 2) + be(1, 4) + be(2, 4))
                    mpf.append(be(0xb002, 2) + be(7, 2) + be(32, 4) + be(38, 4))
                    mpf.append(Data(count: 4))
                    mpf.append(be(0x00030000, 4) + be(firstSize, 4) + Data(count: 8))
                    mpf.append(be(0, 4) + be(auxiliary.count, 4) + be(firstSize - 10, 4) + Data(count: 4))
                    let segment = Data([0xff, 0xe2]) + be(mpf.count + 2, 2) + mpf
                    XCTAssertEqual(segment.count, 78)
                    original = primary.prefix(2) + segment + primary.dropFirst(2) + auxiliary
                }
                try original.write(to: source)
                let fields = try EXIFOriginalDirectoryPreservation.managedFields(at: source)
                XCTAssertFalse(fields.hasLocation); XCTAssertFalse(fields.hasWrittenInformation)
                let segments = try ExifNumericPreservation.exifRanges(original).map {
                    original.subdata(in: ($0.lowerBound - 10)..<$0.upperBound)
                }
                try await verifyStillWriteClearRematch(source: source, root: root,
                    preservedMetadataValues: ["audit:Marker": "keep-primary-camera-metadata"],
                    preservedEXIFSegments: segments)
                XCTAssertEqual(try Data(contentsOf: source), original)
            }
        }
    }

    func testTruncatedThumbnailExceptionRejectsUnsafeNearMatches() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let donorURL = root.appendingPathComponent("valid-donor.jpg")
        try syntheticJPEG(at: donorURL, includesAuthor: false, includesXMP: false)
        let donor = try Data(contentsOf: donorURL)
        for little in [false, true] {
            let cases: [(String, Data)] = [
                ("invalid-primary", emptyTruncatedThumbnailEXIF(little: little, corruptPrimary: true)),
                ("native-gps", emptyTruncatedThumbnailEXIF(little: little, nativeGPS: true)),
                ("native-author", emptyTruncatedThumbnailEXIF(little: little, artist: true)),
                ("native-copyright", emptyTruncatedThumbnailEXIF(little: little, copyright: true)),
                ("real-thumbnail-pointer", emptyTruncatedThumbnailEXIF(little: little, thumbnailPayload: true)),
                ("larger-truncation", emptyTruncatedThumbnailEXIF(little: little, missingTailBytes: 8))
            ]
            for (label, block) in cases {
                let source = root.appendingPathComponent("\(label)-\(little).jpg")
                try syntheticJPEG(at: source, replacingEXIFWith: [block])
                let original = try Data(contentsOf: source)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.validateTIFF(
                    block, allowingVerbatimEmptyThumbnail: true), label)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.managedFields(at: source), label)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
                    source: original, donor: donor, gpsChanges: .matchedLocation), label)
                XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
                    source: original, donor: donor, clearingScope: .all), label)
                XCTAssertEqual(try Data(contentsOf: source), original, label)
            }
        }
        let multipleBlocksURL = root.appendingPathComponent("ambiguous-empty-thumbnails.jpg")
        let emptyThumbnail = emptyTruncatedThumbnailEXIF(little: false)
        try syntheticJPEG(at: multipleBlocksURL, replacingEXIFWith: [emptyThumbnail, emptyThumbnail])
        let multipleBlocks = try Data(contentsOf: multipleBlocksURL)
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.managedFields(at: multipleBlocksURL))
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
            source: multipleBlocks, donor: donor, gpsChanges: .matchedLocation))
        XCTAssertThrowsError(try EXIFOriginalDirectoryPreservation.merge(
            source: multipleBlocks, donor: donor, clearingScope: .all))
        XCTAssertEqual(try Data(contentsOf: donorURL), donor)
    }
}

extension MediaAuditRegressionTests {
    func testVideoLocationClearInstallsPartialXMPGPSRemovalIntoOriginal() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for fileType: AVFileType in [.mov, .mp4] {
            for (field, value) in [("GPSLongitude", "121,24E"), ("GPSAltitude", "10/1")] {
                for scope: PhotoMetadataClearScope in [.location, .all] {
                    let source = try await generatedMovieDateFixture(
                        in: root, type: fileType, headerDate: nil)
                    let context = "\(fileType.rawValue) \(field) \(scope.rawValue)"
                    let packet = Data("""
                    <x:xmpmeta xmlns:x="adobe:ns:meta/">
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
                      xmlns:audit="https://example.invalid/shuttermap/audit/"
                      exif:\(field)="\(value)">
                      <audit:Marker>retain non-location metadata</audit:Marker>
                    </rdf:Description></rdf:RDF></x:xmpmeta>
                    """.utf8)
                    try VideoXMPBox.install(packet, at: source)
                    func xmpMetadata(at url: URL) throws -> CGImageMetadata {
                        let packet = try XCTUnwrap(VideoXMPBox.read(at: url), context)
                        return try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData), context)
                    }
                    let originalMetadata = try xmpMetadata(at: source)
                    let fieldPath = "exif:\(field)" as CFString
                    XCTAssertNotNil(CGImageMetadataCopyTagWithPath(originalMetadata, nil, fieldPath), context)
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(
                        originalMetadata, nil, "exif:GPSLatitude" as CFString), context)
                    let nativeMetadata = try await downloadedAllVideoMetadata(source)
                    XCTAssertFalse(nativeMetadata.contains {
                        VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier)
                    }, context)
                    let originalBytes = try Data(contentsOf: source)
                    let results = await PhotoMetadataService.shared.clearLocations(
                        urls: [source], scope: scope, knownMediaKinds: [source: .video],
                        fileReplacementURLs: [source], outputDirectory: root)
                    let result = try XCTUnwrap(results.first, context)
                    guard case .success(let output, _) = result.outcome else {
                        XCTFail("Video clear must generate a verified output: \(context) \(result.outcome)")
                        continue
                    }
                    let summary = try XCTUnwrap(result.clearSummary, context)
                    XCTAssertTrue(summary.hadLocation, context)
                    XCTAssertNotNil(summary.effectiveScope, context)
                    let outputMetadata = try xmpMetadata(at: output)
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(outputMetadata, nil, fieldPath), context)
                    // Follow the file UI's actual commit condition. A wrong
                    // summary must not leave the original's GPS untouched.
                    if summary.effectiveScope != nil {
                        try await PhotoMetadataService.shared.replaceOriginalFile(
                            at: source, with: output, expectedFingerprint: result.sourceFingerprint)
                    }
                    let committedMetadata = try xmpMetadata(at: source)
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(committedMetadata, nil, fieldPath), context)
                    XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(
                        committedMetadata, nil, "audit:Marker" as CFString) as String?,
                        "retain non-location metadata", context)
                    XCTAssertNotEqual(try Data(contentsOf: source), originalBytes, context)
                }
            }
        }
    }
}

extension MediaAuditRegressionTests {
    func testGPXMissingMeasurementsAndSeaLevelInTaggedImagesAndSidecars() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        func point(altitude: Int? = nil, accuracy: Int? = nil) throws -> LocationPoint {
            let elevation = altitude.map { "<ele>\($0)</ele>" } ?? ""
            let extensions = accuracy.map { "<extensions><sm:accuracy>\($0)</sm:accuracy></extensions>" } ?? ""
            let xml = """
            <gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" xmlns:sm="https://lancet.studio/shuttermap/1">
              <trk><trkseg><trkpt lat="45" lon="126">\(elevation)<time>2026-01-01T12:00:00Z</time>\(extensions)</trkpt></trkseg></trk>
            </gpx>
            """
            return try XCTUnwrap(GPXImporter.points(from: Data(xml.utf8)).first)
        }
        let previous = try point(altitude: 728, accuracy: 12)
        let missing = try point()
        let seaLevel = try point(altitude: 0)
        let knownAccuracy = try point(accuracy: 12)
        XCTAssertNil(missing.measuredAltitude)
        XCTAssertNil(missing.measuredHorizontalAccuracy)
        XCTAssertEqual(seaLevel.measuredAltitude, 0)
        XCTAssertEqual(knownAccuracy.measuredHorizontalAccuracy, 12)
        for type: UTType in [.jpeg, .png, .tiff, .heic] {
            let ext = try XCTUnwrap(type.preferredFilenameExtension)
            let sourceURL = root.appendingPathComponent("source." + ext)
            try syntheticJPEG(at: sourceURL, type: type, includesXMP: false)
            var input = sourceURL
            for (index, sample) in [previous, missing, seaLevel, knownAccuracy].enumerated() {
                let url = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: input,
                    originalFilename: "tagged-\(index)." + ext, point: sample,
                    captureDate: sample.timestamp, profile: disabledWrittenProfile, outputDirectory: root)
                let image = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
                let gps = try XCTUnwrap(properties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
                XCTAssertEqual((gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue, 45)
                XCTAssertEqual((gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue, 126)
                XCTAssertEqual((gps[kCGImagePropertyGPSAltitude] as? NSNumber)?.doubleValue, sample.measuredAltitude, ext)
                XCTAssertEqual(gps[kCGImagePropertyGPSAltitudeRef] != nil, sample.measuredAltitude != nil, ext)
                XCTAssertEqual((gps[kCGImagePropertyGPSHPositioningError] as? NSNumber)?.doubleValue,
                    sample.measuredHorizontalAccuracy, ext)
                input = url
            }
        }
        for (index, sample) in [missing, seaLevel, knownAccuracy].enumerated() {
            let sidecar = root.appendingPathComponent("raw-\(index).xmp")
            try RAWXMPWriter.write(to: sidecar, point: sample, captureDate: sample.timestamp, profile: disabledWrittenProfile)
            let xml = try String(contentsOf: sidecar, encoding: .utf8)
            XCTAssertTrue(xml.contains("exif:GPSLatitude="))
            XCTAssertEqual(xml.contains("exif:GPSAltitude="), sample.measuredAltitude != nil)
            XCTAssertEqual(xml.contains("exif:GPSAltitudeRef="), sample.measuredAltitude != nil)
            XCTAssertEqual(xml.contains("exifEX:GPSHPositioningError="), sample.measuredHorizontalAccuracy != nil)
        }
        let libraryFix = PhotoLibraryLocationFactory.location(for: missing)
        XCTAssertEqual(libraryFix.coordinate.latitude, missing.latitude)
        let coordinateOnly = CLLocation(latitude: missing.latitude, longitude: missing.longitude)
        XCTAssertEqual(libraryFix.horizontalAccuracy, coordinateOnly.horizontalAccuracy)
        XCTAssertLessThan(libraryFix.verticalAccuracy, 0)
        XCTAssertEqual(libraryFix.timestamp, missing.timestamp)
        let altitudeOnly = LocationPoint(timestamp: missing.timestamp, latitude: 45, longitude: 126,
            altitude: 125, horizontalAccuracy: nil, source: .importedGPX)
        XCTAssertEqual(PhotoLibraryLocationFactory.location(for: altitudeOnly).altitude, 125)
    }

    func testVideoWithoutAltitudeStoresTwoDimensionalCoordinatesAcrossContainers() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReviewSampleTestResources.videoURL()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let unknown = LocationPoint(timestamp: date, latitude: 45, longitude: 126,
            altitude: nil, horizontalAccuracy: nil, source: .importedGPX)
        for (type, ext): (AVFileType, String) in [(.mov, "mov"), (.mp4, "mp4"), (.m4v, "m4v")] {
            let input = root.appendingPathComponent("original." + ext)
            let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: fixture),
                presetName: AVAssetExportPresetPassthrough))
            try await exporter.export(to: input, as: type)
            var source = input
            for index in 0..<2 {
                let output = try await PhotoMetadataService.shared.writeLibraryResource(sourceURL: source,
                    originalFilename: "tagged-\(index)." + ext, point: unknown,
                    captureDate: date, profile: disabledWrittenProfile, outputDirectory: root)
                let locations = try await downloadedAllVideoMetadata(output).filter {
                    VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier)
                }
                XCTAssertFalse(locations.isEmpty, ext)
                for item in locations {
                    let value = try await item.load(.stringValue)
                    XCTAssertEqual(value, "+45.00000+126.00000/", ext)
                }
                if let packet = try VideoXMPBox.read(at: output) {
                    let metadata = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
                    XCTAssertNil(CGImageMetadataCopyTagWithPath(metadata, nil, "exif:GPSAltitude" as CFString))
                }
                source = output
            }
        }
    }

    func testRAWXMPControlWhitespaceRoundTripsLosslessly() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_789_043_696)
        let point = LocationPoint(timestamp: date, latitude: 35.1234, longitude: 110.5678,
            altitude: 12, horizontalAccuracy: 4, source: .importedGPX)
        let profile = MetadataProfile(
            author: "Line1\tTabbed\nLine2\rLine3",
            email: "a\tb\nc\rd@example.invalid",
            website: "https://example.invalid/a\tb\nc\rd",
            copyrightOverride: "Copy\tRight\n2026\rStudio",
            cameraTimeZoneIdentifier: "UTC",
            cameraClockOffsetSeconds: 0,
            maxMatchInterval: 1
        )
        let output = root.appendingPathComponent("whitespace-roundtrip.xmp")
        try RAWXMPWriter.write(to: output, point: point, captureDate: date, profile: profile)
        let data = try Data(contentsOf: output)
        let readback = try XCTUnwrap(CGImageMetadataCreateFromXMPData(data as CFData))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, "dc:creator[0]" as CFString) as String?, profile.author)
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, "dc:rights[x-default]" as CFString) as String?, profile.copyrightOverride)
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork" as CFString) as String?, profile.email)
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork" as CFString) as String?, profile.website)
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(readback, nil, "xmpRights:WebStatement" as CFString) as String?, profile.website)
    }

    func testVideoNormalGeotagPreservesNonManagedGPSAndRejectsUnsafeXMPEntities() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let point = LocationPoint(timestamp: date, latitude: 31.23, longitude: 121.47,
            altitude: 15, horizontalAccuracy: 5, source: .importedGPX)

        // 1. Normal geotagging preserves non-managed exif:GPS* tags (heading/speed)
        //    while replacing managed lat/lon/alt fields.
        let source = try await generatedMovieDateFixture(in: root, type: .mp4, headerDate: date)
        let packetWithHeading = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"
          exif:GPSLatitude="10,0N"
          exif:GPSImgDirection="180/1"
          exif:GPSSpeed="12/1"/>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
        try VideoXMPBox.install(packetWithHeading, at: source)
        let tagged = try await PhotoMetadataService.shared.writeLibraryResource(
            sourceURL: source, originalFilename: "heading.mp4",
            point: point, captureDate: date, profile: disabledWrittenProfile,
            outputDirectory: root
        )
        let taggedXMP = try XCTUnwrap(VideoXMPBox.read(at: tagged))
        let taggedMeta = try XCTUnwrap(CGImageMetadataCreateFromXMPData(taggedXMP as CFData))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(taggedMeta, nil, "exif:GPSImgDirection" as CFString) as String?, "180/1")
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(taggedMeta, nil, "exif:GPSSpeed" as CFString) as String?, "12/1")

        // 2. Explicit clear location still removes ALL exif:GPS* tags.
        let clearedResults = await PhotoMetadataService.shared.clearLocations(
            urls: [tagged], scope: .location, knownMediaKinds: [tagged: .video],
            fileReplacementURLs: [], outputDirectory: root
        )
        let clearedResult = try XCTUnwrap(clearedResults.first)
        guard case .success(let clearedURL, _) = clearedResult.outcome else {
            XCTFail("Expected video clear to succeed: \(clearedResult.outcome)")
            return
        }
        if let clearedPacket = try VideoXMPBox.read(at: clearedURL),
           let clearedMeta = CGImageMetadataCreateFromXMPData(clearedPacket as CFData) {
            XCTAssertNil(CGImageMetadataCopyTagWithPath(clearedMeta, nil, "exif:GPSLatitude" as CFString))
            XCTAssertNil(CGImageMetadataCopyTagWithPath(clearedMeta, nil, "exif:GPSImgDirection" as CFString))
            XCTAssertNil(CGImageMetadataCopyTagWithPath(clearedMeta, nil, "exif:GPSSpeed" as CFString))
        }

        // 3. Unsafe numeric character reference (&#x27;) fails closed instead
        //    of being silently corrupted into a space by ImageIO.
        let unsafeSource = try await generatedMovieDateFixture(in: root, type: .mp4, headerDate: date)
        let unsafePacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Bob&#x27;s camera</rdf:li></rdf:Alt></dc:description>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        try VideoXMPBox.install(unsafePacket, at: unsafeSource)
        do {
            _ = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: unsafeSource, originalFilename: "unsafe.mp4",
                point: point, captureDate: date, profile: disabledWrittenProfile,
                outputDirectory: root
            )
            XCTFail("Video XMP with unsafe numeric reference must fail closed")
        } catch {
            // Expected fail-closed error.
        }
    }

    func testVideoLocationClearRemovesQuickTimeLocationNameAndNoteWhilePreservingTitle() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try await generatedMovieDateFixture(in: root, type: .mov, headerDate: nil)
        let annotated = root.appendingPathComponent("named-location.mov")
        let exporter = try XCTUnwrap(AVAssetExportSession(
            asset: AVURLAsset(url: base),
            presetName: AVAssetExportPresetPassthrough
        ))
        func textItem(_ id: AVMetadataIdentifier, _ text: String) -> AVMutableMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = id
            item.value = text as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        exporter.metadata = [
            textItem(.quickTimeMetadataLocationISO6709, "+31.23000+121.47000/"),
            textItem(.quickTimeMetadataLocationName, "Home Residence"),
            textItem(.quickTimeMetadataLocationNote, "Private backyard"),
            textItem(.commonIdentifierTitle, "Keep This Title")
        ]
        try await exporter.export(to: annotated, as: .mov)

        let results = await PhotoMetadataService.shared.clearLocations(
            urls: [annotated], scope: .location, knownMediaKinds: [annotated: .video],
            fileReplacementURLs: [], outputDirectory: root
        )
        let result = try XCTUnwrap(results.first)
        XCTAssertEqual(result.clearSummary?.hadLocation, true)
        guard case .success(let clearedURL, _) = result.outcome else {
            XCTFail("Expected MOV clear to succeed: \(result.outcome)")
            return
        }
        let remaining = try await downloadedAllVideoMetadata(clearedURL)
        XCTAssertFalse(remaining.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) },
                       "Location coordinates, name, and note must all be removed")
        let titles = remaining.filter { $0.commonKey == .commonKeyTitle }
        let keptTitle = try XCTUnwrap(titles.first)
        let titleValue = try await keptTitle.load(.stringValue)
        XCTAssertEqual(titleValue, "Keep This Title")
    }

    func testLivePhotoExportPairRollbackPreservesConcurrentlyReplacedFile() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        // Case 1: File #1 is untouched when file #2 fails -> rollback deletes file #1.
        let stagedPhoto1 = staging.appendingPathComponent("IMG_0001.heic")
        let stagedVideo1 = staging.appendingPathComponent("IMG_0001.mov")
        try Data("staged-photo-1".utf8).write(to: stagedPhoto1)
        try Data("staged-video-1".utf8).write(to: stagedVideo1)
        enum SimulatedDeliveryError: Error { case secondFailed }
        XCTAssertThrowsError(
            try PhotoLibraryAssetReplacement.deliverStagedExportPair(
                stagedPhoto: stagedPhoto1,
                stagedVideo: stagedVideo1,
                into: output,
                deliverFile: { source, destination in
                    if source == stagedVideo1 { throw SimulatedDeliveryError.secondFailed }
                    try FileManager.default.moveItem(at: source, to: destination)
                }
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: output.appendingPathComponent("IMG_0001.heic").path
        ))

        // Case 2: Third party replaces file #1 before file #2 fails -> rollback must NOT delete it.
        let stagedPhoto2 = staging.appendingPathComponent("IMG_0002.heic")
        let stagedVideo2 = staging.appendingPathComponent("IMG_0002.mov")
        try Data("staged-photo-2".utf8).write(to: stagedPhoto2)
        try Data("staged-video-2".utf8).write(to: stagedVideo2)
        let externalReplacement = Data("external-sync-client-replacement".utf8)
        XCTAssertThrowsError(
            try PhotoLibraryAssetReplacement.deliverStagedExportPair(
                stagedPhoto: stagedPhoto2,
                stagedVideo: stagedVideo2,
                into: output,
                deliverFile: { source, destination in
                    if source == stagedVideo2 {
                        try externalReplacement.write(
                            to: output.appendingPathComponent("IMG_0002.heic"),
                            options: .atomic
                        )
                        throw SimulatedDeliveryError.secondFailed
                    }
                    try FileManager.default.moveItem(at: source, to: destination)
                }
            )
        )
        let preservedURL = output.appendingPathComponent("IMG_0002.heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedURL.path))
        XCTAssertEqual(try Data(contentsOf: preservedURL), externalReplacement)
    }

    private func injectNestedUserDataXMP(_ packet: Data, into videoURL: URL) throws {
        func be32(_ value: UInt32) -> Data {
            Data([UInt8(value >> 24), UInt8((value >> 16) & 255),
                  UInt8((value >> 8) & 255), UInt8(value & 255)])
        }
        func makeBox(_ kind: String, _ payload: Data) -> Data {
            be32(UInt32(payload.count + 8)) + Data(kind.utf8) + payload
        }
        var data = try Data(contentsOf: videoURL)
        var offset = 0
        var moovRange: Range<Int>?
        var moovHeaderLength = 8
        while offset + 8 <= data.count {
            let short = data[offset..<(offset + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let headerLength: Int
            let boxSize: UInt64
            if short == 1 {
                guard offset + 16 <= data.count else { break }
                headerLength = 16
                boxSize = data[(offset + 8)..<(offset + 16)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            } else if short == 0 {
                headerLength = 8
                boxSize = UInt64(data.count - offset)
            } else {
                headerLength = 8
                boxSize = short
            }
            guard boxSize >= UInt64(headerLength), offset + Int(boxSize) <= data.count else { break }
            if data[(offset + 4)..<(offset + 8)] == Data("moov".utf8) {
                moovRange = offset..<(offset + Int(boxSize))
                moovHeaderLength = headerLength
                break
            }
            offset += Int(boxSize)
        }
        let range = try XCTUnwrap(moovRange)
        let originalMoov = data.subdata(in: range)
        let xmpAtom = makeBox("XMP_", packet)
        let udtaAtom = makeBox("udta", xmpAtom)
        let newMoovPayload = originalMoov.dropFirst(moovHeaderLength) + udtaAtom
        let newMoov = makeBox("moov", Data(newMoovPayload))
        // Mark old moov as free space and append updated moov at EOF so mdat chunk offsets stay valid.
        data.replaceSubrange((range.lowerBound + 4)..<(range.lowerBound + 8), with: Data("free".utf8))
        data.append(newMoov)
        try data.write(to: videoURL, options: .atomic)
    }

    func testVideoClearScrubsNestedUserDataXMPGPSWhilePreservingNonLocationTags() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nestedPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:dc="http://purl.org/dc/elements/1.1/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="31,13.8N"
          exif:GPSLongitude="121,28.2E">
          <dc:creator><rdf:Seq><rdf:li>Nested Author</rdf:li></rdf:Seq></dc:creator>
          <audit:Marker>keep-nested-marker</audit:Marker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        let lociCoordinatesBytes: Data = {
            func fixed(_ value: Double) -> Data {
                let raw = UInt32(bitPattern: Int32((value * 65_536).rounded(.towardZero)))
                return Data([UInt8(raw >> 24), UInt8((raw >> 16) & 255), UInt8((raw >> 8) & 255), UInt8(raw & 255)])
            }
            return fixed(121.47) + fixed(31.23) + fixed(15)
        }()
        for fileType: AVFileType in [.mp4, .mov] {
            let source = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            // Case A: Standard location metadata (loci / QuickTime ISO6709) + nested moov/udta/XMP_
            // PLUS an unzeroed pre-existing top-level `free` box holding the previous moov with GPS.
            let point = LocationPoint(
                timestamp: Date(timeIntervalSince1970: 1_750_000_000),
                latitude: 31.23, longitude: 121.47, altitude: 15,
                horizontalAccuracy: 5, source: .timedGPS
            )
            let tagged = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: source,
                originalFilename: "nested-xmp.\(fileType == .mov ? "mov" : "mp4")",
                point: point,
                captureDate: point.timestamp,
                profile: disabledWrittenProfile,
                outputDirectory: root
            )
            try injectNestedUserDataXMP(nestedPacket, into: tagged)
            let beforeNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: tagged)
            XCTAssertTrue(beforeNested.hasNestedXMP)
            XCTAssertTrue(beforeNested.hasLocation)
            XCTAssertTrue(beforeNested.hasWrittenInformation)

            let results = await PhotoMetadataService.shared.clearLocations(
                urls: [tagged],
                scope: .location,
                knownMediaKinds: [tagged: .video],
                fileReplacementURLs: [tagged],
                outputDirectory: root
            )
            let result = try XCTUnwrap(results.first)
            guard case .success(let output, _) = result.outcome else {
                XCTFail("Expected nested XMP video clear to succeed for \(fileType.rawValue): \(result.outcome)")
                continue
            }
            XCTAssertEqual(result.clearSummary?.hadLocation, true)
            let afterNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: output)
            XCTAssertFalse(afterNested.hasLocation, "Nested moov/udta/XMP_ GPS must be removed")
            XCTAssertTrue(afterNested.hasWrittenInformation, "Location-only clear must keep author inside nested XMP_")
            XCTAssertTrue(afterNested.hasNestedXMP, "Non-location tags inside nested XMP_ should remain intact")
            let rawOutput = try Data(contentsOf: output)
            XCTAssertNil(rawOutput.range(of: Data("31,13.8N".utf8)),
                         "No stale nested XMP GPS coordinates may remain even in inactive free header space")
            XCTAssertNil(rawOutput.range(of: Data("+31.23000+121.47000".utf8)),
                         "No stale ISO6709 GPS bytes may remain in active or free header space")
            XCTAssertNil(rawOutput.range(of: lociCoordinatesBytes),
                         "No stale 3GPP loci binary GPS bytes may remain in active or free header space")
            XCTAssertNotNil(rawOutput.range(of: Data("keep-nested-marker".utf8)))

            // Case A2: Clearing .writtenInformation removes Nested Author while keeping non-target marker,
            // and clearing .all removes both GPS and written info while keeping non-target marker.
            let writtenClearedResults = await PhotoMetadataService.shared.clearLocations(
                urls: [output],
                scope: .writtenInformation,
                knownMediaKinds: [output: .video],
                fileReplacementURLs: [output],
                outputDirectory: root
            )
            guard case .success(let writtenCleared, _) = try XCTUnwrap(writtenClearedResults.first).outcome else {
                XCTFail("Expected .writtenInformation nested XMP clear to succeed for \(fileType.rawValue)")
                continue
            }
            let afterWritten = try ISOVideoMetadataEditor.inspectNestedXMP(at: writtenCleared)
            XCTAssertFalse(afterWritten.hasWrittenInformation)
            XCTAssertTrue(afterWritten.hasNestedXMP)
            XCTAssertNil(try Data(contentsOf: writtenCleared).range(of: Data("Nested Author".utf8)))
            XCTAssertNotNil(try Data(contentsOf: writtenCleared).range(of: Data("keep-nested-marker".utf8)))

            // Case B: Nested moov/udta/XMP_ ONLY (no loci/QuickTime location atom) still detects and scrubs GPS.
            let nestedOnly = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            try injectNestedUserDataXMP(nestedPacket, into: nestedOnly)
            let nestedOnlyResults = await PhotoMetadataService.shared.clearLocations(
                urls: [nestedOnly],
                scope: .all,
                knownMediaKinds: [nestedOnly: .video],
                fileReplacementURLs: [nestedOnly],
                outputDirectory: root
            )
            let nestedOnlyResult = try XCTUnwrap(nestedOnlyResults.first)
            guard case .success(let nestedOnlyOutput, _) = nestedOnlyResult.outcome else {
                XCTFail("Expected nested-only XMP .all clear to succeed for \(fileType.rawValue): \(nestedOnlyResult.outcome)")
                continue
            }
            XCTAssertEqual(nestedOnlyResult.clearSummary?.hadLocation, true)
            XCTAssertEqual(nestedOnlyResult.clearSummary?.hadWrittenInformation, true)
            let afterAll = try ISOVideoMetadataEditor.inspectNestedXMP(at: nestedOnlyOutput)
            XCTAssertFalse(afterAll.hasLocation)
            XCTAssertFalse(afterAll.hasWrittenInformation)
            XCTAssertTrue(afterAll.hasNestedXMP)
            let nestedOnlyRaw = try Data(contentsOf: nestedOnlyOutput)
            XCTAssertNil(nestedOnlyRaw.range(of: Data("31,13.8N".utf8)))
            XCTAssertNil(nestedOnlyRaw.range(of: Data("Nested Author".utf8)))
            XCTAssertNotNil(nestedOnlyRaw.range(of: Data("keep-nested-marker".utf8)))

            // Case C: Malformed nested moov/udta/XMP_ fails closed on CLEAR without claiming success,
            // while normal non-clear tagging still succeeds without regression.
            let malformed = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            try injectNestedUserDataXMP(Data("<not-valid-xmp".utf8), into: malformed)
            let malformedBytes = try Data(contentsOf: malformed)
            let malformedResults = await PhotoMetadataService.shared.clearLocations(
                urls: [malformed],
                scope: .location,
                knownMediaKinds: [malformed: .video],
                fileReplacementURLs: [malformed],
                outputDirectory: root
            )
            if case .failure = try XCTUnwrap(malformedResults.first).outcome {
                XCTAssertEqual(try Data(contentsOf: malformed), malformedBytes)
            } else {
                XCTFail("Malformed nested XMP_ must fail closed on clear for \(fileType.rawValue)")
            }

            let taggedDespiteMalformedNestedXMP = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: malformed,
                originalFilename: "normal-tag-malformed-nested.\(fileType == .mov ? "mov" : "mp4")",
                point: point,
                captureDate: point.timestamp,
                profile: disabledWrittenProfile,
                outputDirectory: root
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: taggedDespiteMalformedNestedXMP.path))
        }

        // Case D: Fragmented MOV + Live Photo content identifier + multiple nested XMP boxes
        // (both udta/XMP_ and udta/uuid(Adobe XMP)) must defragment safely, preserve pairing & non-target XMP,
        // and leave zero GPS anywhere in the file.
        final class FragmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
            var data = Data()
            func assetWriter(
                _ writer: AVAssetWriter,
                didOutputSegmentData segmentData: Data,
                segmentType: AVAssetSegmentType,
                segmentReport: AVAssetSegmentReport?
            ) {
                data.append(segmentData)
            }
        }
        let fragmentedURL = root.appendingPathComponent("fragmented-live-nested.mov")
        let fragWriter = AVAssetWriter(contentType: .mpeg4Movie)
        fragWriter.outputFileTypeProfile = .mpeg4AppleHLS
        fragWriter.preferredOutputSegmentInterval = CMTime(seconds: 0.5, preferredTimescale: 600)
        fragWriter.initialSegmentStartTime = .zero
        let collector = FragmentCollector()
        fragWriter.delegate = collector
        let pairingID = "LIVE-PAIR-\(UUID().uuidString)"
        let pairingItem = AVMutableMetadataItem()
        pairingItem.identifier = .quickTimeMetadataContentIdentifier
        pairingItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        pairingItem.value = pairingID as NSString
        let locItem = AVMutableMetadataItem()
        locItem.identifier = .quickTimeMetadataLocationISO6709
        locItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        locItem.value = "+31.23000+121.47000/" as NSString
        fragWriter.metadata = [pairingItem, locItem]
        let fragVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let fragAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: fragVideoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        fragWriter.add(fragVideoInput)
        XCTAssertTrue(fragWriter.startWriting())
        fragWriter.startSession(atSourceTime: .zero)
        var fragBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &fragBuffer)
        let fragFrame = try XCTUnwrap(fragBuffer)
        for frameIndex in 0..<8 {
            while !fragVideoInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(fragAdaptor.append(
                fragFrame,
                withPresentationTime: CMTime(seconds: Double(frameIndex) * 0.2, preferredTimescale: 600)
            ))
        }
        fragVideoInput.markAsFinished()
        await fragWriter.finishWriting()
        XCTAssertEqual(fragWriter.status, .completed)

        // Inject QuickTime ftyp brand ("qt  ") plus nested udta containing BOTH an XMP_ box
        // and an Adobe XMP uuid box inside moov (ahead of moof boxes).
        let secondNestedPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="35,40.8N"
          exif:GPSLongitude="139,45.6E">
          <audit:SecondMarker>keep-second-uuid</audit:SecondMarker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        let adobeUUID = Data([0xbe,0x7a,0xcf,0xcb,0x97,0xa9,0x42,0xe8,
                              0x9c,0x71,0x99,0x94,0x91,0xe3,0xaf,0xac])
        func makeAtom(_ kind: String, _ payload: Data) -> Data {
            let size = UInt32(payload.count + 8)
            var out = Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
            out.append(contentsOf: kind.utf8)
            out.append(payload)
            return out
        }
        let fragOriginalData = collector.data
        var fragOffset = 0
        var rebuiltFrag = Data()
        var injectedFrag = false
        while fragOffset + 8 <= fragOriginalData.count {
            let short = fragOriginalData[fragOffset..<(fragOffset + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let hdr = short == 1 ? 16 : 8
            let sz = short == 1
                ? fragOriginalData[(fragOffset + 8)..<(fragOffset + 16)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                : (short == 0 ? UInt64(fragOriginalData.count - fragOffset) : short)
            var boxData = Data(fragOriginalData[fragOffset..<(fragOffset + Int(sz))])
            let boxKind = fragOriginalData[(fragOffset + 4)..<(fragOffset + 8)]
            if boxKind == Data("ftyp".utf8), boxData.count >= 12 {
                boxData.replaceSubrange(8..<12, with: Data("qt  ".utf8))
                rebuiltFrag.append(boxData)
            } else if boxKind == Data("moov".utf8) {
                let extraUdta = makeAtom("udta", makeAtom("XMP_", nestedPacket) + makeAtom("uuid", adobeUUID + secondNestedPacket))
                // Include a QuickTime mdta meta box with Live Photo content identifier + ISO6709 location
                // (in addition to the writer's loci atom and both nested XMP boxes).
                func word32(_ value: UInt32) -> Data {
                    Data([UInt8(value >> 24), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)])
                }
                let hdlr = makeAtom("hdlr", Data(count: 8) + Data("mdta".utf8) + Data(count: 13))
                let key1 = makeAtom("mdta", Data("com.apple.quicktime.content.identifier".utf8))
                let key2 = makeAtom("mdta", Data("com.apple.quicktime.location.ISO6709".utf8))
                let keys = makeAtom("keys", word32(0) + word32(2) + key1 + key2)
                var ilstPayload = Data()
                let dataBox1 = makeAtom("data", word32(1) + word32(0) + Data(pairingID.utf8))
                let dataBox2 = makeAtom("data", word32(1) + word32(0) + Data("+31.23000+121.47000/".utf8))
                ilstPayload.append(word32(UInt32(dataBox1.count + 8)) + word32(1) + dataBox1)
                ilstPayload.append(word32(UInt32(dataBox2.count + 8)) + word32(2) + dataBox2)
                let ilst = makeAtom("ilst", ilstPayload)
                let extraMeta = makeAtom("meta", hdlr + keys + ilst)
                rebuiltFrag.append(makeAtom("moov", Data(boxData.dropFirst(hdr)) + extraUdta + extraMeta))
                injectedFrag = true
            } else {
                rebuiltFrag.append(boxData)
            }
            fragOffset += Int(sz)
        }
        XCTAssertTrue(injectedFrag)
        try rebuiltFrag.write(to: fragmentedURL, options: .atomic)
        XCTAssertTrue(try ISOVideoMetadataEditor.needsPassthrough(at: fragmentedURL),
                      "Fixture must be a fragmented MOV with moof boxes")

        let fragResults = await PhotoMetadataService.shared.clearLocations(
            urls: [fragmentedURL],
            scope: .location,
            knownMediaKinds: [fragmentedURL: .video],
            fileReplacementURLs: [fragmentedURL],
            outputDirectory: root
        )
        guard case .success(let fragCleared, _) = try XCTUnwrap(fragResults.first).outcome else {
            return XCTFail("Fragmented MOV with Live Photo pairing and multiple nested XMP boxes must clear cleanly: \(String(describing: fragResults.first?.outcome))")
        }
        XCTAssertFalse(try ISOVideoMetadataEditor.needsPassthrough(at: fragCleared),
                       "Fragmented MOV clear must defragment cleanly instead of moving moov after moof")
        let fragAfter = try ISOVideoMetadataEditor.inspectNestedXMP(at: fragCleared)
        XCTAssertFalse(fragAfter.hasLocation)
        XCTAssertTrue(fragAfter.hasNestedXMP)
        let fragClearedRaw = try Data(contentsOf: fragCleared)
        XCTAssertNil(fragClearedRaw.range(of: Data("31,13.8N".utf8)))
        XCTAssertNil(fragClearedRaw.range(of: Data("35,40.8N".utf8)))
        XCTAssertNil(fragClearedRaw.range(of: Data("+31.23000+121.47000".utf8)))
        XCTAssertNotNil(fragClearedRaw.range(of: Data("keep-nested-marker".utf8)))
        XCTAssertNotNil(fragClearedRaw.range(of: Data("keep-second-uuid".utf8)))
        let fragAsset = AVURLAsset(url: fragCleared)
        let fragMetadata = try await fragAsset.load(.metadata)
        var preservedPairing: String?
        for item in fragMetadata where item.identifier == .quickTimeMetadataContentIdentifier {
            preservedPairing = try await item.load(.stringValue)
        }
        XCTAssertEqual(preservedPairing, pairingID, "Live Photo content identifier must survive fragmented nested-XMP MOV clear")

        // Case E: Video with NO active GPS metadata, ONLY stale GPS inside an inactive top-level `free` box,
        // must still report `hadLocation == true` (`effectiveScope != nil`) and scrub the stale free space.
        let freeOnlySource = try await generatedMovieDateFixture(in: root, type: .mp4, headerDate: nil)
        let freeOnlyURL = root.appendingPathComponent("free-only-stale-gps.mp4")
        var freeOnlyData = try Data(contentsOf: freeOnlySource)
        let staleLociPayload = Data([0, 0, 0, 0, 0x55, 0xc4, 0, 0]) + lociCoordinatesBytes + Data("earth".utf8) + Data([0, 0])
        freeOnlyData.append(makeAtom("free", makeAtom("udta", makeAtom("loci", staleLociPayload))))
        try freeOnlyData.write(to: freeOnlyURL, options: .atomic)
        let freeOnlySummary = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: freeOnlyURL, scope: .location
        )
        XCTAssertTrue(freeOnlySummary.hadLocation, "Residual GPS inside non-zero top-level free box must be detected")
        XCTAssertEqual(freeOnlySummary.effectiveScope, .location)
        let freeOnlyResults = await PhotoMetadataService.shared.clearLocations(
            urls: [freeOnlyURL],
            scope: .location,
            knownMediaKinds: [freeOnlyURL: .video],
            fileReplacementURLs: [freeOnlyURL],
            outputDirectory: root
        )
        guard case .success(let freeOnlyCleared, _) = try XCTUnwrap(freeOnlyResults.first).outcome else {
            return XCTFail("Expected free-space-only GPS video clear to succeed")
        }
        XCTAssertNil(try Data(contentsOf: freeOnlyCleared).range(of: lociCoordinatesBytes),
                     "Cleared output must zero out stale GPS left in inactive top-level free space")

        // Case E2: Bare ISO6709 coordinate payload in `free` (header changed from ©xyz to `free`)
        // AND XMP containing only `Iptc4xmpCore:CiEmailWork` in `free` must both be detected and scrubbed.
        let bareISOURL = root.appendingPathComponent("free-bare-iso6709.mp4")
        var bareISOData = try Data(contentsOf: freeOnlySource)
        bareISOData.append(makeAtom("free", Data("+31.23000+121.47000/".utf8)))
        try bareISOData.write(to: bareISOURL, options: .atomic)
        let bareISOSummary = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: bareISOURL, scope: .location
        )
        XCTAssertTrue(bareISOSummary.hadLocation, "Bare ISO6709 string inside non-zero free box must be detected")
        XCTAssertEqual(bareISOSummary.effectiveScope, .location)
        let bareISOResults = await PhotoMetadataService.shared.clearLocations(
            urls: [bareISOURL], scope: .location,
            knownMediaKinds: [bareISOURL: .video], fileReplacementURLs: [bareISOURL], outputDirectory: root
        )
        guard case .success(let bareISOCleared, _) = try XCTUnwrap(bareISOResults.first).outcome else {
            return XCTFail("Expected bare ISO6709 free-space video clear to succeed")
        }
        XCTAssertNil(try Data(contentsOf: bareISOCleared).range(of: Data("+31.23000+121.47000/".utf8)))

        let bareEmailURL = root.appendingPathComponent("free-email-xmp.mp4")
        var bareEmailData = try Data(contentsOf: freeOnlySource)
        bareEmailData.append(makeAtom("free", Data("<Iptc4xmpCore:CiEmailWork>user@example.invalid</Iptc4xmpCore:CiEmailWork>".utf8)))
        try bareEmailData.write(to: bareEmailURL, options: .atomic)
        let bareEmailSummary = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: bareEmailURL, scope: .writtenInformation
        )
        XCTAssertTrue(bareEmailSummary.hadWrittenInformation, "Residual Iptc4xmpCore:CiEmailWork inside free box must be detected")
        XCTAssertEqual(bareEmailSummary.effectiveScope, .writtenInformation)
        let bareEmailResults = await PhotoMetadataService.shared.clearLocations(
            urls: [bareEmailURL], scope: .writtenInformation,
            knownMediaKinds: [bareEmailURL: .video], fileReplacementURLs: [bareEmailURL], outputDirectory: root
        )
        guard case .success(let bareEmailCleared, _) = try XCTUnwrap(bareEmailResults.first).outcome else {
            return XCTFail("Expected free-space email XMP clear to succeed")
        }
        XCTAssertNil(try Data(contentsOf: bareEmailCleared).range(of: Data("user@example.invalid".utf8)))

        // Case E3: Residual GPS inside nested `moov/trak/mdia/free` must be detected and stripped cleanly.
        let mdiaFreeURL = root.appendingPathComponent("mdia-free-gps.mp4")
        let mdiaSourceData = try Data(contentsOf: freeOnlySource)
        func injectFreeIntoFirstMdia(_ data: Data, freePayload: Data) throws -> Data {
            func parseTop(_ bytes: Data) -> [(start: Int, end: Int, hdr: Int, kind: String)] {
                var off = 0
                var out: [(Int, Int, Int, String)] = []
                while off + 8 <= bytes.count {
                    let s = bytes[off..<(off + 4)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    let h = s == 1 ? 16 : 8
                    let sz = s == 1
                        ? bytes[(off + 8)..<(off + 16)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        : (s == 0 ? UInt64(bytes.count - off) : s)
                    let k = String(data: bytes[(off + 4)..<(off + 8)], encoding: .isoLatin1) ?? ""
                    out.append((off, off + Int(sz), h, k))
                    off += Int(sz)
                }
                return out
            }
            var injected = false
            func rewriteMdia(_ boxBytes: Data, hdr: Int) -> Data {
                let payload = Data(boxBytes.dropFirst(hdr))
                return makeAtom("mdia", payload + makeAtom("free", freePayload))
            }
            func rewriteTrak(_ boxBytes: Data, hdr: Int) -> Data {
                let payload = Data(boxBytes.dropFirst(hdr))
                var body = Data()
                for child in parseTop(payload) {
                    let slice = Data(payload[child.start..<child.end])
                    if child.kind == "mdia", !injected {
                        injected = true
                        body.append(rewriteMdia(slice, hdr: child.hdr))
                    } else {
                        body.append(slice)
                    }
                }
                return makeAtom("trak", body)
            }
            var newFile = data
            var moovBox: (start: Int, end: Int, hdr: Int, kind: String)?
            for box in parseTop(data) where box.kind == "moov" { moovBox = box; break }
            let moov = try XCTUnwrap(moovBox)
            let moovPayload = Data(data[(moov.start + moov.hdr)..<moov.end])
            var newMoovBody = Data()
            for child in parseTop(moovPayload) {
                let slice = Data(moovPayload[child.start..<child.end])
                if child.kind == "trak", !injected {
                    newMoovBody.append(rewriteTrak(slice, hdr: child.hdr))
                } else {
                    newMoovBody.append(slice)
                }
            }
            XCTAssertTrue(injected)
            // Turn old moov into zeroed free box and append updated moov at EOF so mdat offsets stay valid.
            newFile.replaceSubrange((moov.start + 4)..<(moov.start + 8), with: Data("free".utf8))
            newFile.replaceSubrange((moov.start + moov.hdr)..<moov.end, with: Data(count: moov.end - moov.start - moov.hdr))
            newFile.append(makeAtom("moov", newMoovBody))
            return newFile
        }
        try injectFreeIntoFirstMdia(mdiaSourceData, freePayload: Data("+31.23000+121.47000/".utf8))
            .write(to: mdiaFreeURL, options: .atomic)
        let mdiaSummary = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: mdiaFreeURL, scope: .location
        )
        XCTAssertTrue(mdiaSummary.hadLocation, "Residual GPS inside moov/trak/mdia/free must be detected")
        let mdiaResults = await PhotoMetadataService.shared.clearLocations(
            urls: [mdiaFreeURL], scope: .location,
            knownMediaKinds: [mdiaFreeURL: .video], fileReplacementURLs: [mdiaFreeURL], outputDirectory: root
        )
        guard case .success(let mdiaCleared, _) = try XCTUnwrap(mdiaResults.first).outcome else {
            return XCTFail("Expected moov/trak/mdia/free GPS video clear to succeed")
        }
        XCTAssertNil(try Data(contentsOf: mdiaCleared).range(of: Data("+31.23000+121.47000/".utf8)))
    }

    private func writeVideoWithTimedMetadataTrack(
        at url: URL,
        identifier: String,
        dataType: String,
        value: String
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        let metadataSpec: NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: identifier,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: dataType
        ]
        var formatDesc: CMFormatDescription?
        let descStatus = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [metadataSpec] as CFArray,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(descStatus, noErr)
        let metadataInput = AVAssetWriterInput(
            mediaType: .metadata,
            outputSettings: nil,
            sourceFormatHint: try XCTUnwrap(formatDesc)
        )
        let metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadataInput)
        writer.add(videoInput)
        writer.add(metadataInput)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let frame = try XCTUnwrap(pixelBuffer)
        while !videoInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(pixelAdaptor.append(frame, withPresentationTime: .zero))
        videoInput.markAsFinished()

        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier(rawValue: identifier)
        item.dataType = dataType
        item.value = value as NSString
        while !metadataInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(metadataAdaptor.append(AVTimedMetadataGroup(
            items: [item],
            timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 30))
        )))
        metadataInput.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testVideoClearRejectsTimedLocationMetadataTrackWithoutModifyingOriginal() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. All timed location representations must fail closed without modifying the original:
        //    - Standard QuickTime ISO6709 identifier
        //    - CamelCase GPS identifier (mdta/GPSLatitude)
        //    - Arbitrary custom key typed as kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709
        let blockedFixtures: [(name: String, identifier: String, dataType: String, value: String)] = [
            (
                "timed-iso6709.mov",
                AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue,
                kCMMetadataBaseDataType_UTF8 as String,
                "+31.23000+121.47000/"
            ),
            (
                "timed-gps-lat.mov",
                "mdta/GPSLatitude",
                kCMMetadataBaseDataType_UTF8 as String,
                "31.23"
            ),
            (
                "timed-lowercase-gps-lat.mov",
                "mdta/gpslatitude",
                kCMMetadataBaseDataType_UTF8 as String,
                "31.23"
            ),
            (
                "timed-custom-iso6709-datatype.mov",
                "mdta/com.vendor.telemetry_point",
                kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String,
                "+31.23000+121.47000/"
            )
        ]

        for fixture in blockedFixtures {
            let timedURL = root.appendingPathComponent(fixture.name)
            try await writeVideoWithTimedMetadataTrack(
                at: timedURL,
                identifier: fixture.identifier,
                dataType: fixture.dataType,
                value: fixture.value
            )
            let originalBytes = try Data(contentsOf: timedURL)
            let summary = try await PhotoMetadataService.shared.inspectVideoInformation(
                sourceURL: timedURL, scope: .location
            )
            XCTAssertTrue(summary.hadLocation, fixture.name)

            let results = await PhotoMetadataService.shared.clearLocations(
                urls: [timedURL],
                scope: .location,
                knownMediaKinds: [timedURL: .video],
                fileReplacementURLs: [timedURL],
                outputDirectory: root
            )
            let result = try XCTUnwrap(results.first)
            if case .failure(let message) = result.outcome {
                XCTAssertTrue(message.contains("动态位置元数据轨道") || message.lowercased().contains("timed location"),
                              "\(fixture.name): unexpected error message: \(message)")
            } else {
                XCTFail("\(fixture.name): timed location metadata track must fail closed")
            }
            XCTAssertEqual(try Data(contentsOf: timedURL), originalBytes, fixture.name)
        }

        // 2. Non-location identifiers containing substring "location" or 4CC telemetry codes
        // (e.g. "allocation", "cammode") must NOT false-positive.
        XCTAssertFalse(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/com.vendor.allocation"))
        XCTAssertFalse(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/com.vendor.cammode"))
        XCTAssertFalse(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/com.apple.quicktime.still-image-time"))
        XCTAssertTrue(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/com.google.camm"))
        XCTAssertTrue(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/GPSLatitude"))
        XCTAssertTrue(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/GPSLongitude"))
        XCTAssertTrue(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/gpslatitude"))
        XCTAssertTrue(PhotoMetadataService.isTimedLocationMetadataIdentifier("mdta/gpslongitude"))

        let benignURL = root.appendingPathComponent("timed-allocation-benign.mov")
        try await writeVideoWithTimedMetadataTrack(
            at: benignURL,
            identifier: "mdta/com.vendor.allocation",
            dataType: kCMMetadataBaseDataType_UTF8 as String,
            value: "pool-1"
        )
        let benignSummary = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: benignURL, scope: .location
        )
        XCTAssertFalse(benignSummary.hadLocation, "mdta/com.vendor.allocation must not false-positive as a location track")
    }

    func testStagedPairDeliveryUsesPreMoveFingerprintSoImmediateDestinationRaceCannotCauseRollbackDelete() throws {
        // SM-03 & SM-04: Fingerprint is captured from the private staged file BEFORE delivery.
        // Even if an external client swaps the destination immediately as deliverFile completes,
        // rollback must NEVER treat the swapped file as ShutterMap's own output or delete it.
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let stagedPhoto = staging.appendingPathComponent("RACE_0001.heic")
        let stagedVideo = staging.appendingPathComponent("RACE_0001.mov")
        let originalBytes = Data("our-staged-photo".utf8)
        let replacementBytes = Data("external-replacement-immediately-after-move".utf8)
        try originalBytes.write(to: stagedPhoto)
        try Data("our-staged-video".utf8).write(to: stagedVideo)

        enum DeliveryError: Error { case videoFailed }
        XCTAssertThrowsError(
            try PhotoLibraryAssetReplacement.deliverStagedExportPairWithFingerprints(
                stagedPhoto: stagedPhoto,
                stagedVideo: stagedVideo,
                into: output,
                deliverFile: { source, destination in
                    if source == stagedPhoto {
                        try FileManager.default.moveItem(at: source, to: destination)
                        // Simulate external sync client replacing destination right after move,
                        // BEFORE deliverStagedExportPair would have hashed the public path!
                        try replacementBytes.write(to: destination, options: .atomic)
                        return
                    }
                    throw DeliveryError.videoFailed
                }
            )
        )
        let destPhoto = output.appendingPathComponent("RACE_0001.heic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destPhoto.path), "Rollback deleted a concurrently replaced file!")
        XCTAssertEqual(try Data(contentsOf: destPhoto), replacementBytes)
    }

    func testCrossChannelVideoMetadataFieldRecognitionAndClearing() async throws {
        // Both open-source and vendor/App Store ShutterMap mdta prefixes are recognized;
        // unrelated third-party mdta identifiers are never touched.
        XCTAssertEqual(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/org.shuttermap.email")), .email)
        XCTAssertEqual(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/org.shuttermap.website")), .website)
        XCTAssertEqual(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/com.vendor.shuttermap.email")), .email)
        XCTAssertEqual(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/com.vendor.shuttermap.website")), .website)
        XCTAssertNil(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/com.otherapp.email")))
        XCTAssertNil(VideoWrittenMetadata.field(for: AVMetadataIdentifier(rawValue: "mdta/com.otherapp.website")))

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let baseMOV = try await generatedMovieDateFixture(in: root, type: .mov, headerDate: nil)
        let crossChannelMOV = root.appendingPathComponent("cross-channel-written.mov")
        guard let exporter = AVAssetExportSession(asset: AVURLAsset(url: baseMOV), presetName: AVAssetExportPresetPassthrough) else {
            XCTFail("Passthrough exporter unavailable")
            return
        }
        let foreignEmail = AVMutableMetadataItem()
        foreignEmail.identifier = AVMetadataIdentifier(rawValue: "mdta/com.example.shuttermap.email")
        foreignEmail.value = "photographer@example.invalid" as NSString
        foreignEmail.dataType = kCMMetadataBaseDataType_UTF8 as String
        let foreignWebsite = AVMutableMetadataItem()
        foreignWebsite.identifier = AVMetadataIdentifier(rawValue: "mdta/com.example.shuttermap.website")
        foreignWebsite.value = "https://example.invalid" as NSString
        foreignWebsite.dataType = kCMMetadataBaseDataType_UTF8 as String
        exporter.metadata = [foreignEmail, foreignWebsite]
        try await exporter.export(to: crossChannelMOV, as: .mov)

        let inspectBefore = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: crossChannelMOV, scope: .writtenInformation
        )
        XCTAssertTrue(inspectBefore.hadWrittenInformation)

        let results = await PhotoMetadataService.shared.clearLocations(
            urls: [crossChannelMOV],
            scope: .writtenInformation,
            knownMediaKinds: [crossChannelMOV: .video],
            fileReplacementURLs: [crossChannelMOV],
            outputDirectory: root
        )
        let result = try XCTUnwrap(results.first)
        guard case .success(let cleanedURL, _) = result.outcome else {
            XCTFail("Expected cross-channel MOV clear to succeed: \(result.outcome)")
            return
        }
        let inspectAfter = try await PhotoMetadataService.shared.inspectVideoInformation(
            sourceURL: cleanedURL, scope: .writtenInformation
        )
        XCTAssertFalse(inspectAfter.hadWrittenInformation, "Cross-channel ShutterMap email/website leaked after clear")
    }

    func testNormalVideoRetagScrubsStaleNestedUserDataXMPGPSWhileKeepingNonLocationTags() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nestedPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="31,13.8N"
          exif:GPSLongitude="121,28.2E">
          <audit:Marker>keep-on-retag</audit:Marker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        let source = try await generatedMovieDateFixture(in: root, type: .mp4, headerDate: nil)
        try injectNestedUserDataXMP(nestedPacket, into: source)
        let newPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 35.6812, longitude: 139.7671, altitude: 42,
            horizontalAccuracy: 5, source: .timedGPS
        )
        let retagged = try await PhotoMetadataService.shared.writeLibraryResource(
            sourceURL: source,
            originalFilename: "retagged-nested.mp4",
            point: newPoint,
            captureDate: newPoint.timestamp,
            profile: disabledWrittenProfile,
            outputDirectory: root
        )
        let afterNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: retagged)
        XCTAssertFalse(afterNested.hasLocation, "Normal video re-tag left stale GPS inside moov/udta/XMP_")
        XCTAssertTrue(afterNested.hasNestedXMP, "Non-location nested XMP tags should be preserved on normal re-tag")
    }

    func testNormalMOVRetagPreservesNonLocationNestedXMPWhileScrubbingStaleGPS() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nestedPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="31,13.8N"
          exif:GPSLongitude="121,28.2E">
          <audit:Marker>keep-on-mov-retag</audit:Marker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        let source = try await generatedMovieDateFixture(in: root, type: .mov, headerDate: nil)
        try injectNestedUserDataXMP(nestedPacket, into: source)
        let beforeNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: source, clearScope: .location)
        XCTAssertTrue(beforeNested.hasLocation)
        XCTAssertFalse(beforeNested.survivingScrubbedDigests.isEmpty)

        let newPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 35.6812, longitude: 139.7671, altitude: 42,
            horizontalAccuracy: 5, source: .timedGPS
        )
        let retagged = try await PhotoMetadataService.shared.writeLibraryResource(
            sourceURL: source,
            originalFilename: "retagged-nested.mov",
            point: newPoint,
            captureDate: newPoint.timestamp,
            profile: disabledWrittenProfile,
            outputDirectory: root
        )
        let afterNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: retagged)
        XCTAssertFalse(afterNested.hasLocation, "MOV re-tag left stale GPS inside moov/udta/XMP_")
        XCTAssertTrue(afterNested.hasNestedXMP, "MOV re-tag dropped non-location nested XMP tags")
        XCTAssertEqual(afterNested.packetCanonicalDigests, beforeNested.survivingScrubbedDigests)
        let rawOutput = try Data(contentsOf: retagged)
        XCTAssertNotNil(rawOutput.range(of: Data("keep-on-mov-retag".utf8)))
        XCTAssertNil(rawOutput.range(of: Data("31,13.8N".utf8)))
    }

    func testNormalVideoRetagScrubsNULPaddedNestedXMPWhilePreservingNonLocationTags() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paddedPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="31,13.8N"
          exif:GPSLongitude="121,28.2E">
          <audit:Marker>keep-nul-padded</audit:Marker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8) + Data([0, 0, 0, 0])
        let newPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 35.6812, longitude: 139.7671, altitude: 42,
            horizontalAccuracy: 5, source: .timedGPS
        )

        for fileType: AVFileType in [.mp4, .mov] {
            let ext = fileType == .mov ? "mov" : "mp4"
            let source = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            try injectNestedUserDataXMP(paddedPacket, into: source)
            let beforeNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: source, clearScope: .location)
            XCTAssertTrue(beforeNested.hasLocation)

            let retagged = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: source,
                originalFilename: "retagged-nul-padded.\(ext)",
                point: newPoint,
                captureDate: newPoint.timestamp,
                profile: disabledWrittenProfile,
                outputDirectory: root
            )
            let afterNested = try ISOVideoMetadataEditor.inspectNestedXMP(at: retagged)
            XCTAssertFalse(afterNested.hasLocation, "NUL-padded nested XMP GPS escaped scrubbing for \(ext)")
            XCTAssertTrue(afterNested.hasNestedXMP, "Non-location tags inside NUL-padded nested XMP must survive for \(ext)")
            XCTAssertEqual(afterNested.packetCanonicalDigests, beforeNested.survivingScrubbedDigests)
            let rawOutput = try Data(contentsOf: retagged)
            XCTAssertNotNil(rawOutput.range(of: Data("keep-nul-padded".utf8)))
            XCTAssertNil(rawOutput.range(of: Data("31,13.8N".utf8)))
        }
    }

    func testNormalVideoRetagFailsClosedInsteadOfDeletingUnscrubbableGPSNestedXMP() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Numeric character reference `&#10;` parses as GPS-bearing XMP in ImageIO
        // but is intentionally rejected by XMPPacketReadWriteSafety.validate so
        // scrubNestedXMP fails closed rather than silently deleting non-GPS tags.
        let unsafeGPSPacket = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:exif="http://ns.adobe.com/exif/1.0/"
          xmlns:audit="https://example.invalid/shuttermap/audit/"
          exif:GPSLatitude="31,13.8N"
          exif:GPSLongitude="121,28.2E">
          <audit:Marker>keep&#10;line</audit:Marker>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        let newPoint = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 35.6812, longitude: 139.7671, altitude: 42,
            horizontalAccuracy: 5, source: .timedGPS
        )

        for fileType: AVFileType in [.mp4, .mov] {
            let ext = fileType == .mov ? "mov" : "mp4"
            let source = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            try injectNestedUserDataXMP(unsafeGPSPacket, into: source)
            let originalBytes = try Data(contentsOf: source)

            do {
                _ = try await PhotoMetadataService.shared.writeLibraryResource(
                    sourceURL: source,
                    originalFilename: "fail-closed-retag.\(ext)",
                    point: newPoint,
                    captureDate: newPoint.timestamp,
                    profile: disabledWrittenProfile,
                    outputDirectory: root
                )
                XCTFail("Expected normal re-tag to fail closed when GPS-bearing nested XMP cannot be safely scrubbed for \(ext)")
            } catch {
                XCTAssertEqual(try Data(contentsOf: source), originalBytes)
            }
        }
    }

    func testClearLocationsForVideoUsesOutputNameAndClearedSuffix() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let point = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 31.23, longitude: 121.47, altitude: 15,
            horizontalAccuracy: 5, source: .timedGPS
        )

        for fileType: AVFileType in [.mov, .mp4] {
            let ext = fileType == .mov ? "mov" : "mp4"
            let source = try await generatedMovieDateFixture(in: root, type: fileType, headerDate: nil)
            let tagged = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: source,
                originalFilename: "staged-input-source.\(ext)",
                point: point,
                captureDate: point.timestamp,
                profile: disabledWrittenProfile,
                outputDirectory: root
            )
            let outputDir = root.appendingPathComponent("cleared-\(ext)", isDirectory: true)
            let results = await PhotoMetadataService.shared.clearLocations(
                urls: [tagged],
                scope: .location,
                outputNames: [tagged: "CustomTripClip.\(ext)"],
                knownMediaKinds: [tagged: .video],
                outputDirectory: outputDir
            )
            let result = try XCTUnwrap(results.first)
            guard case .success(let outputURL, .video) = result.outcome else {
                XCTFail("Expected video clear to succeed for \(ext): \(result.outcome)")
                continue
            }
            let filename = outputURL.lastPathComponent
            XCTAssertTrue(
                filename.hasPrefix("CustomTripClip-\(L10n.text("已清除位置"))-"),
                "Cleared video must respect outputNames and use cleared suffix: \(filename)"
            )
            XCTAssertFalse(
                filename.contains("-\(L10n.text("已定位"))-"),
                "Cleared video must not use the tagged location suffix: \(filename)"
            )
            XCTAssertEqual(outputURL.pathExtension.lowercased(), ext)
        }
    }

    func testXMPControlWhitespaceReferencesRoundTripWithoutSelfLock() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let cases: [(token: String, expected: String)] = [
            ("&#x9;", "Field\ttab"),
            ("&#xD;", "Field\rcr"),
            ("&#xA;", "Field\nlf"),
            ("&#xD;&#xA;", "Field\r\ncrlf")
        ]
        for entry in cases {
            for isAttribute in [false, true] {
                let rawValue = entry.expected
                    .replacingOccurrences(of: "\r", with: "&#xD;")
                    .replacingOccurrences(of: "\n", with: "&#xA;")
                    .replacingOccurrences(of: "\t", with: "&#x9;")
                let body = isAttribute
                    ? " qa:Memo=\"\(rawValue)\"/>"
                    : "><qa:Memo>\(rawValue)</qa:Memo></rdf:Description>"
                let packet = Data(("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
                    + "<rdf:Description rdf:about=\"\" xmlns:qa=\"urn:shuttermap:whitespace-test\"" + body
                    + "</rdf:RDF></x:xmpmeta>").utf8)
                XCTAssertNoThrow(try XMPPacketReadWriteSafety.validate(packet),
                                 "Valid \(entry.token) in \(isAttribute ? "attribute" : "text") must pass validation")
                let parsed = try XCTUnwrap(CGImageMetadataCreateFromXMPData(packet as CFData))
                XCTAssertEqual(
                    CGImageMetadataCopyStringValueWithPath(parsed, nil, "qa:Memo" as CFString) as String?,
                    entry.expected
                )
                let serialized = try XCTUnwrap(CGImageMetadataCreateXMPData(parsed, nil) as Data?)
                XCTAssertNoThrow(try XMPPacketReadWriteSafety.validate(serialized),
                                 "ImageIO-serialized \(entry.token) must never self-lock")
                let reparsed = try XCTUnwrap(CGImageMetadataCreateFromXMPData(serialized as CFData))
                XCTAssertEqual(
                    CGImageMetadataCopyStringValueWithPath(reparsed, nil, "qa:Memo" as CFString) as String?,
                    entry.expected
                )
            }
        }

        for unsafe in [
            "<r>Bob&#x27;s</r>",
            "<r>decimal&#10;lf</r>",
            "<r>decimal&#9;tab</r>",
            "<r>decimal&#13;cr</r>",
            "<r><![CDATA[literal &#x9;]]></r>",
            "<r><![CDATA[literal &#xD;]]></r>",
            "<r a=&#x9;/>",
            "<r a=&#xD;/>",
            "&#x9;<r/>",
            "<r/>&#xD;",
            "<r>missing &#x9</r>",
            "<r 'not-an-attribute&#xD;'/>"
        ] {
            XCTAssertThrowsError(
                try XMPPacketReadWriteSafety.validate(Data(unsafe.utf8)),
                "Unsafe numeric entity placement must remain rejected: \(unsafe)"
            )
        }

        // End-to-end JPEG write followed by clear must not self-lock when XMP contains &#x9; and &#xD;.
        let source = root.appendingPathComponent("xmp-control-whitespace.jpg")
        let xmpWithControlChars = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:audit="https://example.invalid/shuttermap/audit/"
          audit:AttrNote="Tab&#x9;CR&#xD;end">
          <audit:TextNote>Line1&#x9;Tabbed&#xD;&#xA;Line2</audit:TextNote>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(
            source as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        let xmpMeta = try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(xmpWithControlChars.utf8) as CFData))
        CGImageDestinationAddImageAndMetadata(dest, try XCTUnwrap(context.makeImage()), xmpMeta, [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.23,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 121.47,
                kCGImagePropertyGPSLongitudeRef: "E"
            ] as [CFString: Any]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        XCTAssertNoThrow(try XMPPacketReadWriteSafety.validateOriginalImage(at: source, type: .jpeg))

        let cleared = await PhotoMetadataService.shared.clearLocations(
            urls: [source],
            scope: .location,
            outputDirectory: root.appendingPathComponent("cleared", isDirectory: true)
        )
        guard case .success(let outputURL, .photo) = try XCTUnwrap(cleared.first).outcome else {
            return XCTFail("Clearing JPEG with &#x9;/&#xD; XMP must succeed without self-locking")
        }
        let outputSource = try XCTUnwrap(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
        let outputMeta = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(outputSource, 0, nil))
        XCTAssertEqual(
            CGImageMetadataCopyStringValueWithPath(outputMeta, nil, "audit:AttrNote" as CFString) as String?,
            "Tab\tCR\rend"
        )
        XCTAssertEqual(
            CGImageMetadataCopyStringValueWithPath(outputMeta, nil, "audit:TextNote" as CFString) as String?,
            "Line1\tTabbed\r\nLine2"
        )
    }

    func testSingleLineMetadataNormalizationCollapsesControlWhitespace() throws {
        let suiteName = "ShutterMapSingleLineMetadata.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            defaults: defaults,
            cloud: nil,
            notificationCenter: NotificationCenter()
        )
        settings.isAuthorMetadataEnabled = true
        settings.isEmailMetadataEnabled = true
        settings.isWebsiteMetadataEnabled = true
        settings.isCopyrightMetadataEnabled = true
        settings.author = "  Alex\tRivera\r\nStudio  "
        settings.email = "mail\t@example.invalid\r\n"
        settings.website = "https://example.invalid/\tpath\npage"
        settings.copyright = "  ©\t2026\r\nAlex\tRivera  "

        XCTAssertEqual(settings.effectiveAuthor, "Alex Rivera Studio")
        XCTAssertEqual(settings.effectiveEmail, "mail @example.invalid")
        XCTAssertEqual(settings.effectiveWebsite, "https://example.invalid/ path page")
        XCTAssertEqual(CopyrightNotice.editableText(from: settings.copyright), "2026 Alex Rivera")
        XCTAssertEqual(CopyrightNotice.prefixed(settings.copyright), "© 2026 Alex Rivera")
        XCTAssertEqual(
            CopyrightNotice.standard(year: 2026, author: "Alex\t\r\nRivera"),
            "© 2026 Alex Rivera"
        )

        let profile = MetadataProfile(settings: settings)
        XCTAssertEqual(profile.author, "Alex Rivera Studio")
        XCTAssertEqual(profile.email, "mail @example.invalid")
        XCTAssertEqual(profile.website, "https://example.invalid/ path page")
        XCTAssertEqual(profile.copyrightOverride, "© 2026 Alex Rivera")
    }

    func testClearLocationsCopySuffixReflectsClearScopeForPhotoAndVideo() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(PhotoMetadataClearScope.location.outputFilenameSuffix, L10n.text("已清除位置"))
        XCTAssertEqual(PhotoMetadataClearScope.writtenInformation.outputFilenameSuffix, L10n.text("已清除写入信息"))
        XCTAssertEqual(PhotoMetadataClearScope.all.outputFilenameSuffix, L10n.text("已清除信息"))

        let photo = root.appendingPathComponent("ScopePhoto.jpg")
        try syntheticJPEG(at: photo)
        let point = LocationPoint(
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            latitude: 31.23, longitude: 121.47, altitude: 15,
            horizontalAccuracy: 5, source: .timedGPS
        )
        let rawVideo = try await generatedMovieDateFixture(in: root, type: .mp4, headerDate: point.timestamp)
        let taggedVideo = try await PhotoMetadataService.shared.writeLibraryResource(
            sourceURL: rawVideo,
            originalFilename: "ScopeClip.mp4",
            point: point,
            captureDate: point.timestamp,
            profile: MetadataProfile(
                author: "Author", email: "", website: "", copyrightOverride: "© 2026 Author",
                cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 60
            ),
            outputDirectory: root
        )

        for scope in PhotoMetadataClearScope.allCases {
            let photoDir = root.appendingPathComponent("photo-\(scope.rawValue)", isDirectory: true)
            let photoResults = await PhotoMetadataService.shared.clearLocations(
                urls: [photo],
                scope: scope,
                outputNames: [photo: "ScopePhoto.jpg"],
                outputDirectory: photoDir
            )
            guard case .success(let photoOut, .photo) = try XCTUnwrap(photoResults.first).outcome else {
                XCTFail("Expected photo clear to succeed for \(scope)")
                continue
            }
            XCTAssertTrue(
                photoOut.lastPathComponent.hasPrefix("ScopePhoto-\(scope.outputFilenameSuffix)-"),
                "Unexpected photo clear filename for \(scope): \(photoOut.lastPathComponent)"
            )

            let videoDir = root.appendingPathComponent("video-\(scope.rawValue)", isDirectory: true)
            let videoResults = await PhotoMetadataService.shared.clearLocations(
                urls: [taggedVideo],
                scope: scope,
                outputNames: [taggedVideo: "ScopeClip.mp4"],
                knownMediaKinds: [taggedVideo: .video],
                outputDirectory: videoDir
            )
            guard case .success(let videoOut, .video) = try XCTUnwrap(videoResults.first).outcome else {
                XCTFail("Expected video clear to succeed for \(scope)")
                continue
            }
            XCTAssertTrue(
                videoOut.lastPathComponent.hasPrefix("ScopeClip-\(scope.outputFilenameSuffix)-"),
                "Unexpected video clear filename for \(scope): \(videoOut.lastPathComponent)"
            )
        }
    }

    func testPhotoImportedFileAccessManagesSecurityScopeLifetimeAndViewWiring() throws {
        let grantedA = URL(fileURLWithPath: "/tmp/imported-a.jpg")
        let deniedB = URL(fileURLWithPath: "/tmp/imported-b.jpg")
        let grantedC = URL(fileURLWithPath: "/tmp/imported-c.mov")

        var started: [URL] = []
        var stopped: [URL] = []
        do {
            let access = PhotoImportedFileAccess(
                [grantedA, deniedB, grantedC],
                startAccess: { url in
                    started.append(url)
                    return url != deniedB
                },
                stopAccess: { url in
                    stopped.append(url)
                }
            )
            XCTAssertEqual(access.urls, [grantedA, deniedB, grantedC])
            XCTAssertEqual(started, [grantedA, deniedB, grantedC])
            XCTAssertTrue(stopped.isEmpty, "Access must remain active while holder is retained")
        }
        XCTAssertEqual(stopped, [grantedA, grantedC], "Deinit must stop only URLs whose grant succeeded")

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let photoTagger = try String(
            contentsOf: repository.appendingPathComponent("ShutterMap/Views/PhotoTaggerView.swift"),
            encoding: .utf8
        )
        let importStart = try XCTUnwrap(photoTagger.range(of: "private func handleMediaFileImport("))
        let importEnd = try XCTUnwrap(photoTagger.range(
            of: "private func sourceActionLabel(",
            range: importStart.upperBound..<photoTagger.endIndex
        ))
        let importBody = String(photoTagger[importStart.lowerBound..<importEnd.lowerBound])
        XCTAssertTrue(importBody.contains("PhotoImportedFileAccess(urls)"))
        XCTAssertTrue(importBody.contains("importedFileAccess = fileAccess"))

        let clearStart = try XCTUnwrap(photoTagger.range(of: "private func clearSelectedMediaState("))
        let clearEnd = try XCTUnwrap(photoTagger.range(
            of: "private func releaseUnusedRetryOutputSessions(",
            range: clearStart.upperBound..<photoTagger.endIndex
        ))
        let clearBody = String(photoTagger[clearStart.lowerBound..<clearEnd.lowerBound])
        XCTAssertTrue(clearBody.contains("importedFileAccess = nil"))

        let clearGateStart = try XCTUnwrap(photoTagger.range(of: "private var canClearPhotoLocations: Bool"))
        let clearGateEnd = try XCTUnwrap(photoTagger.range(
            of: "private var clearPhotoLocationsButton:",
            range: clearGateStart.upperBound..<photoTagger.endIndex
        ))
        XCTAssertTrue(photoTagger[clearGateStart.lowerBound..<clearGateEnd.lowerBound].contains("isImportingExternalGPX"))

        let undoGateStart = try XCTUnwrap(photoTagger.range(of: "private var canUndoPhotoEdits: Bool"))
        let undoGateEnd = try XCTUnwrap(photoTagger.range(
            of: "private var undoPhotoEditsButton:",
            range: undoGateStart.upperBound..<photoTagger.endIndex
        ))
        XCTAssertTrue(photoTagger[undoGateStart.lowerBound..<undoGateEnd.lowerBound].contains("isImportingExternalGPX"))
        XCTAssertFalse(photoTagger.contains("photos.share-cleared-copies"))
    }
}
