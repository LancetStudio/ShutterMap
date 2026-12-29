import XCTest
import Photos
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import CoreLocation
import CryptoKit
@testable import ShutterMap

private final class RAWLibraryTestOwnership: @unchecked Sendable {
    var assetIdentifiers: [String] = []
    var albumIdentifiers: [String] = []
}

private final class BatchLibraryCommitObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var confirmations = 0
    private var commits = 0
    private var committedChangeCount = 0
    private var committedIdentifiers: [String: String] = [:]

    func confirm() { lock.withLock { confirmations += 1 } }
    func record(_ batch: PhotoEditUndoBatch) {
        let count = batch.changeCount, identifiers = batch.replacementIdentifiers
        lock.withLock {
            commits += 1; committedChangeCount = count; committedIdentifiers = identifiers
        }
    }
    var snapshot: (confirmations: Int, commits: Int, changes: Int, identifiers: [String: String]) {
        lock.withLock { (confirmations, commits, committedChangeCount, committedIdentifiers) }
    }
}

@MainActor
final class RAWPhotoLibraryRegressionTests: XCTestCase {
    func testSimulatorBatchReplacementAndUndoPreserveSharedAlbumOrder() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["SHUTTERMAP_BATCH_PHOTOS_INTEGRATION"] == "1" else {
            throw XCTSkip("Requires explicit isolated-simulator batch PhotoKit opt-in")
        }
        let authorization = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertEqual(authorization, .authorized, "Recreating originals requires full Photos access")
        guard authorization == .authorized else { return }

        let prefix = "ShutterMap-BatchQA-\(UUID().uuidString)"
        let types: [UTType] = [.png, .jpeg, .png]
        let filenames = ["batch-first.png", "batch-middle.jpg", "batch-last.png"]
        let sources = filenames.map {
            FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\($0)")
        }
        defer { sources.forEach { try? FileManager.default.removeItem(at: $0) } }
        let owned = RAWLibraryTestOwnership()
        addTeardownBlock {
            // Only identifiers created by this test or its own replacement and
            // restoration transactions are ever cleanup targets.
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(Set(owned.assetIdentifiers)), options: nil)
            let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil)
            if assets.count > 0 || albums.count > 0 {
                try await PHPhotoLibrary.shared().performChanges {
                    if assets.count > 0 { PHAssetChangeRequest.deleteAssets(assets) }
                    if albums.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albums) }
                }
            }
            XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: owned.assetIdentifiers, options: nil).count, 0)
            XCTAssertEqual(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil).count, 0)
        }
        for (index, url) in sources.enumerated() {
            let pixels = Data((0..<8).map { UInt8(20 + index * 50 + $0 * 7) })
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            let image = try XCTUnwrap(CGImage(width: 4, height: 2, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
                url as CFURL, types[index].identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let originals = try sources.map { try PhotoSourceFingerprint.capture(at: $0) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let initialLocation = CLLocation(latitude: 10, longitude: 20)
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for (index, url) in sources.enumerated() {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                if #available(iOS 26, *) { options.contentType = types[index] }
                else { options.uniformTypeIdentifier = types[index].identifier }
                options.originalFilename = filenames[index]
                options.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: url, options: options)
                request.creationDate = date.addingTimeInterval(Double(index))
                request.location = index == 1 ? nil : initialLocation
                request.isFavorite = index == 0
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                placeholders.append(placeholder)
                owned.assetIdentifiers.append(placeholder.localIdentifier)
            }
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: prefix)
            album.addAssets(placeholders as NSArray)
            owned.albumIdentifiers.append(album.placeholderForCreatedAssetCollection.localIdentifier)
        }
        XCTAssertEqual(owned.assetIdentifiers.count, 3)
        let originalIDs = owned.assetIdentifiers
        guard originalIDs.count == 3 else { return }
        let albumID = try XCTUnwrap(owned.albumIdentifiers.first)
        func asset(_ identifier: String) throws -> PHAsset {
            try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject)
        }
        func albumOrder() throws -> [String] {
            let album = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumID], options: nil).firstObject)
            let contents = PHAsset.fetchAssets(in: album, options: nil)
            return (0..<contents.count).map { contents.object(at: $0).localIdentifier }
        }
        func resourceFingerprint(_ identifier: String) async throws -> PhotoSourceFingerprint {
            let resource = try XCTUnwrap(PHAssetResource.assetResources(for: try asset(identifier))
                .first { $0.type == .photo })
            return try await PhotoSourceFingerprint.capture(resource: resource)
        }
        XCTAssertEqual(try albumOrder(), originalIDs)
        for index in originalIDs.indices {
            let fingerprint = try await resourceFingerprint(originalIDs[index])
            XCTAssertEqual(fingerprint, originals[index], "Fixture import must preserve original encoded bytes")
        }
        let middleVersion = try XCTUnwrap(try asset(originalIDs[1]).modificationDate)
        let profile = MetadataProfile(author: "Batch QA Author", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: true, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let batch = PhotoEditUndoBatch()
        var prepared: [PhotoLibraryAssetReplacement.PreparedReplacement] = []
        for index in [0, 2] {
            prepared.append(try await PhotoLibraryAssetReplacement.prepareMetadata(
                asset: try asset(originalIDs[index]), point: point, profile: profile))
        }
        let observation = BatchLibraryCommitObservation()
        let results = await PhotoLibraryAssetReplacement.commitPreparedBatch(prepared, undoBatch: batch,
            beforeReplacement: { observation.confirm() }, onCommitted: { observation.record(batch) })
        owned.assetIdentifiers.append(contentsOf: batch.replacementIdentifiers.values)
        let committed = observation.snapshot
        XCTAssertEqual(committed.confirmations, 1)
        XCTAssertEqual(committed.commits, 1)
        XCTAssertEqual(committed.changes, 2, "Every member must be undoable before the first readback")
        XCTAssertEqual(committed.identifiers.count, 2)
        XCTAssertEqual(results.count, 2)
        let newIDs = try results.map { try $0.get() }
        XCTAssertEqual(batch.changeCount, 2)
        XCTAssertEqual(batch.replacementIdentifiers[originalIDs[0]], newIDs[0])
        XCTAssertEqual(batch.replacementIdentifiers[originalIDs[2]], newIDs[1])
        XCTAssertEqual(try albumOrder(), [newIDs[0], originalIDs[1], newIDs[1]])
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [originalIDs[0], originalIDs[2]], options: nil).count, 0)
        for (offset, index) in [0, 2].enumerated() {
            let current = try asset(newIDs[offset])
            XCTAssertEqual(current.creationDate, date.addingTimeInterval(Double(index)))
            XCTAssertEqual(current.isFavorite, index == 0)
            let location = try XCTUnwrap(current.location)
            XCTAssertEqual(location.coordinate.latitude, point.latitude, accuracy: 0.000001)
            XCTAssertEqual(location.coordinate.longitude, point.longitude, accuracy: 0.000001)
            let expected = try XCTUnwrap(prepared[offset].resources.first { $0.type == .photo })
            let fingerprint = try await resourceFingerprint(newIDs[offset])
            XCTAssertEqual(fingerprint, expected.fingerprint)
        }
        XCTAssertEqual(try asset(originalIDs[1]).modificationDate, middleVersion)
        let middleFingerprint = try await resourceFingerprint(originalIDs[1])
        XCTAssertEqual(middleFingerprint, originals[1])

        let report = await batch.undo()
        owned.assetIdentifiers.append(contentsOf: report.libraryIdentifierChanges.values)
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
        XCTAssertEqual(report.restoredCount, 2)
        XCTAssertEqual(report.remainingCount, 0)
        XCTAssertFalse(batch.hasChanges)
        let firstRestored = try XCTUnwrap(report.libraryIdentifierChanges[newIDs[0]])
        let lastRestored = try XCTUnwrap(report.libraryIdentifierChanges[newIDs[1]])
        XCTAssertEqual(report.libraryIdentifierChanges[originalIDs[0]], firstRestored)
        XCTAssertEqual(report.libraryIdentifierChanges[originalIDs[2]], lastRestored)
        XCTAssertEqual(try albumOrder(), [firstRestored, originalIDs[1], lastRestored])
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: newIDs, options: nil).count, 0)
        for (restored, index) in [(firstRestored, 0), (lastRestored, 2)] {
            let current = try asset(restored)
            XCTAssertEqual(current.creationDate, date.addingTimeInterval(Double(index)))
            XCTAssertEqual(current.isFavorite, index == 0)
            let location = try XCTUnwrap(current.location)
            XCTAssertEqual(location.coordinate.latitude, initialLocation.coordinate.latitude, accuracy: 0.000001)
            XCTAssertEqual(location.coordinate.longitude, initialLocation.coordinate.longitude, accuracy: 0.000001)
            let fingerprint = try await resourceFingerprint(restored)
            XCTAssertEqual(fingerprint, originals[index], "Undo must restore each original PNG resource byte-for-byte")
        }
        XCTAssertEqual(try asset(originalIDs[1]).modificationDate, middleVersion)

        // Exercise the public service's mixed transaction as well: the PNGs
        // require same-format replacement while this JPEG changes location
        // with every written-information switch off.
        let mixedInputIDs = [firstRestored, originalIDs[1], lastRestored]
        let disabled = MetadataProfile(author: "Saved but disabled", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        var replacements: [PhotoLibraryReplacement] = []
        for (index, identifier) in mixedInputIDs.enumerated() {
            let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
            replacements.append(PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: identifier,
                taggedURL: nil, point: point, mediaKind: .photo,
                expectedModificationDate: version.modificationDate,
                metadataProfile: index == 1 ? disabled : profile))
        }
        let mixedBatch = PhotoEditUndoBatch()
        let mixedObservation = BatchLibraryCommitObservation()
        let outcomes = await PhotoLibrarySaver.replaceCurrentVersions(replacements, undoBatch: mixedBatch,
            beforeReplacement: { mixedObservation.confirm() })
        // Readback errors still leave every committed replacement in the undo
        // journal; collect those IDs before any assertion can end this test.
        owned.assetIdentifiers.append(contentsOf: mixedBatch.replacementIdentifiers.values)
        XCTAssertEqual(mixedObservation.snapshot.confirmations, 1)
        XCTAssertEqual(outcomes.count, 3)
        for (index, replacement) in replacements.enumerated() {
            if index == 1 {
                guard case .locationOnly = outcomes[replacement.resultID] else {
                    return XCTFail("Mixed JPEG location update failed: \(outcomes)")
                }
            } else {
                guard case .success = outcomes[replacement.resultID] else {
                    return XCTFail("Mixed PNG replacement failed: \(outcomes)")
                }
            }
        }
        XCTAssertEqual(mixedBatch.changeCount, 3)
        XCTAssertEqual(mixedBatch.replacementIdentifiers.count, 2)
        let mixedFirst = try XCTUnwrap(mixedBatch.replacementIdentifiers[firstRestored])
        let mixedLast = try XCTUnwrap(mixedBatch.replacementIdentifiers[lastRestored])
        XCTAssertEqual(try albumOrder(), [mixedFirst, originalIDs[1], mixedLast])
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [firstRestored, lastRestored], options: nil).count, 0)
        for identifier in [mixedFirst, originalIDs[1], mixedLast] {
            let current = try asset(identifier)
            let location = try XCTUnwrap(current.location)
            XCTAssertEqual(location.coordinate.latitude, point.latitude, accuracy: 0.000001)
            XCTAssertEqual(location.coordinate.longitude, point.longitude, accuracy: 0.000001)
        }
        let mixedMiddleFingerprint = try await resourceFingerprint(originalIDs[1])
        XCTAssertEqual(mixedMiddleFingerprint, originals[1], "Location-only JPEG content must remain byte-for-byte unchanged")
        for identifier in [mixedFirst, mixedLast] {
            let resource = try XCTUnwrap(PHAssetResource.assetResources(for: try asset(identifier)).first { $0.type == .photo })
            XCTAssertTrue(UTType(resource.uniformTypeIdentifier)?.conforms(to: .png) == true)
        }

        let mixedReport = await mixedBatch.undo()
        owned.assetIdentifiers.append(contentsOf: mixedReport.libraryIdentifierChanges.values)
        XCTAssertTrue(mixedReport.errors.isEmpty, "\(mixedReport.errors)")
        XCTAssertEqual(mixedReport.restoredCount, 3)
        XCTAssertEqual(mixedReport.remainingCount, 0)
        XCTAssertFalse(mixedBatch.hasChanges)
        let mixedFirstRestored = try XCTUnwrap(mixedReport.libraryIdentifierChanges[mixedFirst])
        let mixedLastRestored = try XCTUnwrap(mixedReport.libraryIdentifierChanges[mixedLast])
        XCTAssertEqual(try albumOrder(), [mixedFirstRestored, originalIDs[1], mixedLastRestored])
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: [mixedFirst, mixedLast], options: nil).count, 0)
        for (identifier, index) in [(mixedFirstRestored, 0), (originalIDs[1], 1), (mixedLastRestored, 2)] {
            let current = try asset(identifier)
            XCTAssertEqual(current.creationDate, date.addingTimeInterval(Double(index)))
            XCTAssertEqual(current.isFavorite, index == 0)
            if index == 1 { XCTAssertNil(current.location) }
            else {
                let location = try XCTUnwrap(current.location)
                XCTAssertEqual(location.coordinate.latitude, initialLocation.coordinate.latitude, accuracy: 0.000001)
                XCTAssertEqual(location.coordinate.longitude, initialLocation.coordinate.longitude, accuracy: 0.000001)
            }
            let fingerprint = try await resourceFingerprint(identifier)
            XCTAssertEqual(fingerprint, originals[index], "Mixed undo must restore both replacement and direct members")
        }
        for index in sources.indices {
            XCTAssertEqual(try PhotoSourceFingerprint.capture(at: sources[index]), originals[index])
        }
        print("BATCH_LIBRARY_RESULT passed replacementMembers=2 undoMembers=2 mixedServiceMembers=3 mixedUndoMembers=3 sharedAlbumOrder=preserved")
        #else
        throw XCTSkip("Batch PhotoKit integration is restricted to an isolated iOS simulator")
        #endif
    }

    func testRealDNGLibraryLocationUpdatesClearUndoAndXMPCopyPreserveOriginal() async throws {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard environment["SHUTTERMAP_PHOTOKIT_INTEGRATION"] == "1" else {
            throw XCTSkip("Requires explicit isolated-simulator PhotoKit opt-in")
        }
        let path = try XCTUnwrap(environment["SHUTTERMAP_PHOTOKIT_RAW_DNG"])
        let source = URL(fileURLWithPath: path)
        let originalData = try Data(contentsOf: source, options: .mappedIfSafe)
        let originalHash = SHA256.hash(data: originalData).map { String(format: "%02x", $0) }.joined()
        if let expected = environment["SHUTTERMAP_PHOTOKIT_RAW_DNG_SHA256"] {
            XCTAssertEqual(originalHash, expected.lowercased())
            guard originalHash == expected.lowercased() else { return }
        }
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let identifier = try XCTUnwrap(CGImageSourceGetType(image) as String?)
        XCTAssertTrue(UTType(identifier)?.conforms(to: .rawImage) == true,
            "The fixture must be actual RAW content, not a renamed rendered image")
        let originalFingerprint = try PhotoSourceFingerprint.capture(at: source)
        let authorization = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        XCTAssertTrue(authorization == .authorized || authorization == .limited)
        guard authorization == .authorized || authorization == .limited else { return }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-RAWLibraryQA-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let owned = RAWLibraryTestOwnership()
        addTeardownBlock {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: owned.assetIdentifiers, options: nil)
            let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil)
            try await PHPhotoLibrary.shared().performChanges {
                if assets.count > 0 { PHAssetChangeRequest.deleteAssets(assets) }
                if albums.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albums) }
            }
            XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: owned.assetIdentifiers, options: nil).count, 0)
            XCTAssertEqual(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albumIdentifiers, options: nil).count, 0)
            XCTAssertEqual(try Data(contentsOf: source), originalData)
            try? FileManager.default.removeItem(at: root)
        }
        // The date/location are fixture properties. Original RAW resource bytes
        // are imported as-is, and no image writer or format conversion is used.
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let initialLocation = CLLocation(latitude: 10, longitude: 20)
        let originalName = environment["SHUTTERMAP_PHOTOKIT_RAW_ORIGINAL_NAME"] ?? source.lastPathComponent
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier = identifier
            options.originalFilename = originalName
            request.addResource(with: .photo, fileURL: source, options: options)
            request.creationDate = date
            request.location = initialLocation
            request.isFavorite = true
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            owned.assetIdentifiers.append(placeholder.localIdentifier)
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                withTitle: "ShutterMap RAW QA \(UUID().uuidString)")
            album.addAssets([placeholder] as NSArray)
            owned.albumIdentifiers.append(album.placeholderForCreatedAssetCollection.localIdentifier)
        }
        let assetID = try XCTUnwrap(owned.assetIdentifiers.first)
        func asset() throws -> PHAsset {
            try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject)
        }
        func assertState(_ location: CLLocation?) async throws {
            let current = try asset()
            XCTAssertEqual(current.localIdentifier, assetID, "RAW property operations must not recreate the asset")
            XCTAssertEqual(current.creationDate, date)
            XCTAssertTrue(current.isFavorite)
            if let location {
                let actual = try XCTUnwrap(current.location)
                XCTAssertEqual(actual.coordinate.latitude, location.coordinate.latitude, accuracy: 0.000_001)
                XCTAssertEqual(actual.coordinate.longitude, location.coordinate.longitude, accuracy: 0.000_001)
            } else { XCTAssertNil(current.location) }
            let resources = PHAssetResource.assetResources(for: current).filter {
                UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true
            }
            XCTAssertEqual(resources.count, 1, "PhotoKit must retain a real RAW resource after import")
            let resource = try XCTUnwrap(resources.first)
            XCTAssertEqual(resource.originalFilename, originalName)
            let fingerprint = try await PhotoSourceFingerprint.capture(resource: resource)
            XCTAssertEqual(fingerprint, originalFingerprint, "The library RAW resource bytes changed")
            for albumID in owned.albumIdentifiers {
                let album = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [albumID], options: nil).firstObject)
                XCTAssertEqual(PHAsset.fetchAssets(in: album, options: nil).firstObject?.localIdentifier, assetID)
            }
            XCTAssertEqual(try Data(contentsOf: source), originalData)
        }
        try await assertState(initialLocation)
        print("RAW_LIBRARY_STAGE imported-real-dng \(originalName) \(originalHash)")
        let disabled = MetadataProfile(author: "Saved author", email: "saved@example.invalid",
            website: "https://example.invalid/saved", copyrightOverride: "Saved copyright",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let enabled = MetadataProfile(author: "RAW Library Author", email: "raw-library@example.invalid",
            website: "https://example.invalid/raw-library", copyrightOverride: "© RAW Library QA",
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let firstPoint = LocationPoint(timestamp: date, latitude: 35, longitude: 110,
            altitude: 4, horizontalAccuracy: 3, source: .importedGPX)
        let secondPoint = LocationPoint(timestamp: date, latitude: 45, longitude: 126,
            altitude: 8, horizontalAccuracy: 3, source: .importedGPX)
        let opened = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: assetID)
        let invalidVersions: [Date?] = [nil, opened.modificationDate.addingTimeInterval(-60)]
        for invalidVersion in invalidVersions {
            // Test both real-RAW and writing-disabled image routing. Neither
            // may turn an unknown/old version into a fresh mutation snapshot.
            for kind in [TaggedMediaKind.rawPhoto, .photo] {
                let batch = PhotoEditUndoBatch()
                let replacement = PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: assetID,
                    taggedURL: nil, point: firstPoint, mediaKind: kind,
                    expectedModificationDate: invalidVersion, metadataProfile: disabled)
                let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([replacement], undoBatch: batch)
                owned.assetIdentifiers.append(contentsOf: batch.replacementIdentifiers.values)
                guard case .failure = outcomes[replacement.resultID] else {
                    return XCTFail("A nil/stale location-only update was accepted")
                }
                XCTAssertFalse(batch.hasChanges)
                try await assertState(initialLocation)
            }
        }
        let placeholder = root.appendingPathComponent("not-downloaded", isDirectory: true)
            .appendingPathComponent(originalName)
        let history = PhotoEditUndoHistory()
        for (point, profile) in [(firstPoint, disabled), (secondPoint, enabled)] {
            let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: assetID)
            let output = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let results = await PhotoMetadataService.shared.process(urls: [placeholder], points: [point], profile: profile,
                sourceNames: [placeholder: originalName], outputNames: [placeholder: originalName],
                fallbackCaptureDates: [placeholder: date], knownMediaKinds: [placeholder: .rawPhoto],
                preferFallbackCaptureDates: [placeholder],
                locationOnlyMediaURLs: profile.hasEnabledWrittenInformation ? [] : [placeholder], outputDirectory: output)
            let result = try XCTUnwrap(results.first)
            guard case .success(let xmp, _, _, _, false, .rawPhoto) = result.outcome else {
                return XCTFail("The actual RAW matching entry did not produce its expected result: \(result.outcome)")
            }
            XCTAssertEqual(xmp != nil, profile.hasEnabledWrittenInformation)
            let batch = PhotoEditUndoBatch()
            let replacement = PhotoLibraryReplacement(resultID: result.id, assetIdentifier: assetID, taggedURL: xmp,
                point: point, mediaKind: .rawPhoto, expectedModificationDate: version.modificationDate, metadataProfile: profile)
            let outcomes = await PhotoLibrarySaver.replaceCurrentVersions([replacement], undoBatch: batch)
            owned.assetIdentifiers.append(contentsOf: batch.replacementIdentifiers.values)
            guard case .locationOnly = outcomes[result.id] else { return XCTFail("RAW location update failed: \(outcomes)") }
            XCTAssertTrue(batch.replacementIdentifiers.isEmpty)
            history.register(batch)
            try await assertState(CLLocation(latitude: point.latitude, longitude: point.longitude))
            XCTAssertFalse(FileManager.default.fileExists(atPath: placeholder.path))
        }
        print("RAW_LIBRARY_STAGE two-native-location-updates")
        let copyBatch = PhotoEditUndoBatch()
        let copyDirectory = root.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDirectory, withIntermediateDirectories: true)
        let copies = await PhotoMetadataService.shared.process(urls: [placeholder], points: [secondPoint], profile: enabled,
            sourceNames: [placeholder: originalName], outputNames: [placeholder: originalName],
            fallbackCaptureDates: [placeholder: date], knownMediaKinds: [placeholder: .rawPhoto],
            preferFallbackCaptureDates: [placeholder], outputDirectory: copyDirectory,
            exportedCopySourceURLs: [placeholder], undoBatch: copyBatch)
        guard case .success(let sidecar?, _, _, _, false, .rawPhoto) = try XCTUnwrap(copies.first).outcome else {
            return XCTFail("RAW library copy must produce an XMP sidecar")
        }
        XCTAssertEqual(sidecar.lastPathComponent, URL(fileURLWithPath: originalName).deletingPathExtension().lastPathComponent + ".xmp")
        let xmp = try XCTUnwrap(CGImageMetadataCreateFromXMPData(try Data(contentsOf: sidecar) as CFData))
        for (path, value) in [("dc:creator[0]", enabled.author), ("dc:rights[x-default]", enabled.copyrightOverride),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", enabled.email),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", enabled.website)] {
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?, value)
        }
        XCTAssertNotNil(CGImageMetadataCopyTagWithPath(xmp, nil, "exif:GPSLatitude" as CFString))
        XCTAssertNotNil(CGImageMetadataCopyTagWithPath(xmp, nil, "exif:GPSLongitude" as CFString))
        history.register(copyBatch)
        let copyUndo = await history.undo()
        owned.assetIdentifiers.append(contentsOf: copyUndo.libraryIdentifierChanges.values)
        XCTAssertEqual(copyUndo.restoredCount, 1, "\(copyUndo.errors)")
        XCTAssertTrue(copyUndo.errors.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        try await assertState(CLLocation(latitude: secondPoint.latitude, longitude: secondPoint.longitude))
        let clearBatch = PhotoEditUndoBatch()
        let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: assetID)
        let clear = await PhotoLibrarySaver.clearInformation(assetIdentifier: assetID, scope: .all,
            expectedModificationDate: version.modificationDate, undoBatch: clearBatch)
        owned.assetIdentifiers.append(contentsOf: clearBatch.replacementIdentifiers.values)
        guard case .success(let summary) = clear else { return XCTFail("RAW location clear failed: \(clear)") }
        XCTAssertTrue(summary.hadLocation)
        XCTAssertFalse(summary.hadWrittenInformation)
        history.register(clearBatch)
        try await assertState(nil)
        print("RAW_LIBRARY_STAGE clear-location-and-copy-undo")
        for expected in [CLLocation(latitude: secondPoint.latitude, longitude: secondPoint.longitude),
                         CLLocation(latitude: firstPoint.latitude, longitude: firstPoint.longitude), initialLocation] {
            let undo = await history.undo()
            owned.assetIdentifiers.append(contentsOf: undo.libraryIdentifierChanges.values)
            XCTAssertEqual(undo.restoredCount, 1, "\(undo.errors)")
            XCTAssertTrue(undo.errors.isEmpty)
            XCTAssertTrue(undo.libraryIdentifierChanges.isEmpty)
            try await assertState(expected)
            _ = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: assetID)
        }
        XCTAssertFalse(history.hasChanges)
        print("RAW_LIBRARY_RESULT passed \(originalName) originalSHA256=\(originalHash)")
        #else
        throw XCTSkip("Real RAW PhotoKit integration is restricted to an isolated iOS simulator")
        #endif
    }
}
