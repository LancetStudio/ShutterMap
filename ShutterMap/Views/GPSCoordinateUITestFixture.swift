#if DEBUG
import CoreLocation
import SwiftUI
#if targetEnvironment(simulator)
import Photos
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
#endif

/// A system-location test surface. Coordinates enter only through the real
/// CLLocationManager in LocationRecorder; this fixture never creates or appends
/// a LocationPoint. Run on a dedicated, signed-out simulator in local-only mode.
@MainActor
struct GPSCoordinateUITestFixture: View {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTestCoordinateCapture")
    }

    @StateObject private var store = TrackStore.shared
    @StateObject private var recorder = LocationRecorder.shared
    @StateObject private var settings = AppSettings.shared
    @State private var receipt = GPSCoordinateCaptureReceipt(phase: "loading")
    @State private var preparedMap: GPSPreparedMapObservation?
    @State private var captureTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("System GPS coordinate verification")
                .font(.headline)
            Text("Simulated system location; no satellite or live cloud verification.")
                .font(.footnote)
            Button("Capture system location", action: capture)
                .accessibilityIdentifier("gps-test.capture")
                .disabled(store.isLoadingHistory || isRequestActive)
            Button("Inspect persisted location", action: inspect)
                .accessibilityIdentifier("gps-test.inspect")
                .disabled(store.isLoadingHistory || isRequestActive)
            Text(receipt.phase)
                .accessibilityIdentifier("gps-test.phase")
            Text("Coordinate receipt")
                .accessibilityIdentifier("gps-test.receipt")
                .accessibilityValue(receipt.json)
            if let sample = receipt.sample {
                Text("\(sample.latitude), \(sample.longitude)")
                    .monospacedDigit()
            }
            if let error = receipt.error {
                Text(error).foregroundStyle(.red)
            }
            if let track = store.todayTrack {
                DayTrackMapView(track: track, onRenderPlanPrepared: observePreparedMap)
                    .environmentObject(settings)
                    .frame(height: 280)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            while store.isLoadingHistory {
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            receipt = baseReceipt(phase: "ready")
            if !isIsolatedLocalMode {
                receipt.phase = "failed"
                receipt.error = "The GPS test requires localOnly storage and automatic GPX disabled."
            } else if let error = store.persistenceError {
                receipt.phase = "failed"
                receipt.error = error
            }
        }
        .onChange(of: store.points) { _, _ in
            receipt.pointCount = store.points.count
        }
        .onDisappear { captureTask?.cancel() }
    }

    private var isRequestActive: Bool {
        receipt.phase == "requesting" || receipt.phase == "inspecting"
    }

    private func observePreparedMap(
        trackRenderID: UUID, correctionEnabled: Bool, plan: DayTrackRenderPlan
    ) {
        let observation = GPSPreparedMapObservation(
            trackRenderID: trackRenderID, correctionEnabled: correctionEnabled, plan: plan
        )
        preparedMap = observation
        if receipt.phase == "requesting", let latest = store.lastPoint,
           let matching = preparedMapObservation(for: latest) {
            receipt.pendingSample = try? measuredSample(from: latest, using: matching)
        }
    }

    private func preparedMapObservation(for point: LocationPoint) -> GPSPreparedMapObservation? {
        guard let preparedMap,
              preparedMap.trackRenderID == store.todayTrack?.renderID,
              preparedMap.correctionEnabled == settings.mapDisplayCorrectionEnabled,
              preparedMap.plan.renderedPointByID[point.id]?.point == point else { return nil }
        return preparedMap
    }

    private func waitForPreparedMap(for point: LocationPoint) async throws -> GPSPreparedMapObservation {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try Task.checkCancellation()
            if let prepared = preparedMapObservation(for: point) { return prepared }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw GPSCoordinateCaptureError.missingMapPoint
    }

    private var isIsolatedLocalMode: Bool {
        store.storageMode == .localOnly
            && !UserDefaults.standard.bool(forKey: "automaticGPXExportEnabled")
    }

    private func baseReceipt(phase: String) -> GPSCoordinateCaptureReceipt {
        var value = GPSCoordinateCaptureReceipt(phase: phase)
        value.pointCount = store.points.count
        value.storageMode = store.storageMode.rawValue
        return value
    }

    private func capture() {
        guard isIsolatedLocalMode, !store.isLoadingHistory,
              !isRequestActive else { return }
        let startedAt = Date()
        let previousPointIDs = Set(store.points.map(\.id))
        receipt = baseReceipt(phase: "requesting")
        receipt.requestStartedAt = startedAt.timeIntervalSince1970
        captureTask = Task { @MainActor in
            let succeeded = await recorder.requestManualGPXLocationAndWait()
            guard !Task.isCancelled else { return }
            var value = baseReceipt(phase: "failed")
            value.requestStartedAt = startedAt.timeIntervalSince1970
            value.captureSucceeded = succeeded
            guard succeeded else {
                value.error = recorder.lastError ?? "No fresh system location reached durable storage."
                receipt = value
                return
            }
            guard let point = store.points
                .filter({
                    !previousPointIDs.contains($0.id)
                        && $0.source != .importedGPX
                        && LocationUpdateBatch.isFreshObservation(
                            $0, requestedAt: startedAt, responseAt: Date()
                        )
                })
                .max(by: { $0.timestamp < $1.timestamp }) else {
                value.error = "Capture completed without a new persisted GPS point within the freshness window."
                receipt = value
                return
            }
            do {
                let prepared = try await waitForPreparedMap(for: point)
                value.sample = try measuredSample(from: point, using: prepared)
                value.phase = "captured"
            } catch {
                value.error = error.localizedDescription
            }
            receipt = value
        }
    }

    private func inspect() {
        guard isIsolatedLocalMode, !store.isLoadingHistory, !isRequestActive else { return }
        receipt = baseReceipt(phase: "inspecting")
        captureTask = Task { @MainActor in
            var value = baseReceipt(phase: "failed")
            guard let point = store.points.max(by: { $0.timestamp < $1.timestamp }) else {
                value.error = "No persisted point is available."
                receipt = value
                return
            }
            do {
                let prepared = try await waitForPreparedMap(for: point)
                value.sample = try measuredSample(from: point, using: prepared)
                value.phase = "inspected"
            } catch {
                value.error = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            receipt = value
        }
    }

    private func measuredSample(
        from point: LocationPoint, using observation: GPSPreparedMapObservation
    ) throws -> GPSCoordinateCaptureSample {
        guard let rendered = observation.plan.renderedPointByID[point.id],
              rendered.point == point, let bounds = observation.plan.mapBounds else {
            throw GPSCoordinateCaptureError.missingMapPoint
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemGPSCoordinateUITest", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(UUID().uuidString).gpx")
        defer { try? FileManager.default.removeItem(at: url) }
        let xml = GPXExporter.string(points: [point], name: "System GPS UI test")
        try Data(xml.utf8).write(to: url, options: .atomic)
        let parsed = try GPXImporter.points(from: url)
        guard parsed.count == 1, let exported = parsed.first else {
            throw GPSCoordinateCaptureError.invalidGPXReadback
        }
        let photo = PhotoLibraryLocationFactory.location(for: point)
        return GPSCoordinateCaptureSample(
            id: point.id.uuidString,
            latitude: point.latitude, longitude: point.longitude,
            timestamp: point.timestamp.timeIntervalSince1970,
            horizontalAccuracy: point.horizontalAccuracy, source: point.source.rawValue,
            gpxLatitude: exported.latitude, gpxLongitude: exported.longitude,
            gpxTimestamp: exported.timestamp.timeIntervalSince1970,
            gpxHorizontalAccuracy: exported.horizontalAccuracy,
            photoLatitude: photo.coordinate.latitude, photoLongitude: photo.coordinate.longitude,
            photoTimestamp: photo.timestamp.timeIntervalSince1970,
            photoHorizontalAccuracy: photo.horizontalAccuracy,
            mapLatitude: rendered.displayCoordinate.latitude,
            mapLongitude: rendered.displayCoordinate.longitude,
            mapCorrectionEnabled: observation.correctionEnabled,
            mapIsDisplayCorrected: rendered.isDisplayCorrected,
            mapTrackRenderID: observation.trackRenderID.uuidString,
            mapContainsPoint: bounds.contains(rendered.displayCoordinate),
            mapPreservesOriginalPoint: rendered.point == point,
            gpxReadbackCount: parsed.count
        )
    }
}

private struct GPSPreparedMapObservation {
    let trackRenderID: UUID
    let correctionEnabled: Bool
    let plan: DayTrackRenderPlan
}

private struct GPSCoordinateCaptureReceipt: Encodable {
    var phase: String
    var pointCount = 0
    var storageMode = ""
    var requestStartedAt: TimeInterval?
    var captureSucceeded = false
    var sample: GPSCoordinateCaptureSample?
    var pendingSample: GPSCoordinateCaptureSample?
    var error: String?

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"phase\":\"failed\",\"error\":\"Receipt encoding failed\"}"
        }
        return text
    }
}

private struct GPSCoordinateCaptureSample: Encodable {
    let id: String
    let latitude: Double
    let longitude: Double
    let timestamp: TimeInterval
    let horizontalAccuracy: Double
    let source: String
    let gpxLatitude: Double
    let gpxLongitude: Double
    let gpxTimestamp: TimeInterval
    let gpxHorizontalAccuracy: Double
    let photoLatitude: Double
    let photoLongitude: Double
    let photoTimestamp: TimeInterval
    let photoHorizontalAccuracy: Double
    let mapLatitude: Double
    let mapLongitude: Double
    let mapCorrectionEnabled: Bool
    let mapIsDisplayCorrected: Bool
    let mapTrackRenderID: String
    let mapContainsPoint: Bool
    let mapPreservesOriginalPoint: Bool
    let gpxReadbackCount: Int
}

private enum GPSCoordinateCaptureError: LocalizedError {
    case invalidGPXReadback
    case missingMapPoint

    var errorDescription: String? {
        switch self {
        case .invalidGPXReadback: "The written GPX did not contain exactly one readable point."
        case .missingMapPoint: "The actual map view did not prepare the current point and display mode before the deadline."
        }
    }
}

#if targetEnvironment(simulator)
/// An explicit, simulator-only exercise of real PhotoKit transactions. Every
/// cleanup target is either created by this run or matches the exact UUID
/// filenames explicitly seeded by the simulator test runner.
@MainActor
struct PhotoLibraryBatchUITestFixture: View {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTestPhotoLibraryBatch")
    }

    @State private var receipt = PhotoLibraryBatchTestReceipt()
    @State private var runningTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Isolated simulator Photos batch verification").font(.headline)
            Text("Synthetic PNG/JPEG resources only. Photos system confirmations remain enabled.")
                .font(.footnote)
            Button("Run Photos batch verification", action: start)
                .accessibilityIdentifier("photo-library-batch.run")
                .disabled(receipt.status == "running")
            Text(receipt.status)
                .accessibilityIdentifier("photo-library-batch.status")
                .accessibilityValue(receipt.status)
            Text(receipt.phase)
                .accessibilityIdentifier("photo-library-batch.phase")
                .accessibilityValue(receipt.phase)
            Text(receipt.result)
                .accessibilityIdentifier("photo-library-batch.result")
            Text("PhotoKit batch receipt")
                .accessibilityIdentifier("photo-library-batch.receipt")
                .accessibilityValue(receipt.json)
            if let error = receipt.error { Text(error).foregroundStyle(.red) }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func start() {
        guard receipt.status != "running" else { return }
        guard Self.isEnabled,
              ProcessInfo.processInfo.environment["SHUTTERMAP_BATCH_PHOTOS_INTEGRATION"] == "1" else {
            receipt.status = "FAIL"
            receipt.error = "Requires explicit simulator launch flag and PhotoKit integration opt-in."
            receipt.result = receipt.error ?? "Fixture not enabled"
            return
        }
        receipt = PhotoLibraryBatchTestReceipt(status: "running", phase: "authorization")
        runningTask = Task { @MainActor in
            let fixture = PhotoLibraryBatchTestRun()
            receipt.assetSource = fixture.assetSource
            do {
                try await fixture.verify { phase in receipt.phase = phase }
                receipt.replacementMembers = 2
                receipt.undoMembers = 2
                receipt.mixedServiceMembers = 3
                receipt.mixedUndoMembers = 3
                receipt.sharedAlbumOrder = true
            } catch {
                receipt.error = error.localizedDescription
            }
            // Cleanup runs after either success or failure and remains visible
            // while its own system confirmation is awaiting the UI driver.
            receipt.phase = "cleanup"
            do {
                try await fixture.cleanup()
                receipt.cleanupPassed = true
                receipt.cleanupExtraAssets = fixture.cleanupExtraAssets
                receipt.cleanupExtraAlbums = fixture.cleanupExtraAlbums
            } catch {
                let previous = receipt.error.map { $0 + " | " } ?? ""
                receipt.error = previous + "Cleanup: " + error.localizedDescription
            }
            receipt.phase = "finished"
            receipt.status = receipt.error == nil ? "PASS" : "FAIL"
            receipt.result = receipt.error ?? "replacementMembers=2 undoMembers=2 mixedServiceMembers=3 mixedUndoMembers=3 sharedAlbumOrder=preserved cleanup=passed"
            runningTask = nil
        }
    }
}

private struct PhotoLibraryBatchTestReceipt: Encodable {
    var status = "ready"
    var phase = "ready"
    var result = ""
    var error: String?
    var assetSource = "app-created"
    var replacementMembers = 0
    var undoMembers = 0
    var mixedServiceMembers = 0
    var mixedUndoMembers = 0
    var sharedAlbumOrder = false
    var cleanupPassed = false
    var cleanupExtraAssets = 0
    var cleanupExtraAlbums = 0

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let value = String(data: data, encoding: .utf8) else {
            return "{\"status\":\"FAIL\",\"error\":\"Receipt encoding failed\"}"
        }
        return value
    }
}

private final class PhotoLibraryBatchTestOwnership: @unchecked Sendable {
    var assets: [String] = []
    var albums: [String] = []
}

private final class PhotoLibraryBatchTestCommitObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var confirmations = 0
    private var commits = 0
    private var changes = 0
    private var identifiers: [String: String] = [:]
    func confirm() { lock.withLock { confirmations += 1 } }
    func record(_ batch: PhotoEditUndoBatch) {
        let count = batch.changeCount, mapping = batch.replacementIdentifiers
        lock.withLock { commits += 1; changes = count; identifiers = mapping }
    }
    var snapshot: (confirmations: Int, commits: Int, changes: Int, identifiers: [String: String]) {
        lock.withLock { (confirmations, commits, changes, identifiers) }
    }
}

private enum PhotoLibraryBatchTestError: LocalizedError {
    case check(String)
    var errorDescription: String? { if case .check(let message) = self { message } else { nil } }
}

@MainActor
private final class PhotoLibraryBatchTestRun {
    private let owned = PhotoLibraryBatchTestOwnership()
    private let prefix = "ShutterMap-BatchUIQA-\(UUID().uuidString)"
    private let types: [UTType] = [.png, .jpeg, .png]
    private let filenames = ["batch-first.png", "batch-middle.jpg", "batch-last.png"]
    private var sources: [URL] = []
    private var albumID: String?
    private let importPrefix = ProcessInfo.processInfo.environment["SHUTTERMAP_BATCH_PHOTOS_IMPORT_PREFIX"]
    var assetSource: String { importPrefix == nil ? "app-created" : "user-imported" }
    private(set) var cleanupExtraAssets = 0
    private(set) var cleanupExtraAlbums = 0

    private func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw PhotoLibraryBatchTestError.check(message) }
    }
    private func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw PhotoLibraryBatchTestError.check(message) }
        return value
    }
    private func asset(_ identifier: String) throws -> PHAsset {
        try unwrap(PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
            "Missing owned asset: \(identifier)")
    }
    private func albumOrder() throws -> [String] {
        let identifier = try unwrap(albumID, "No owned album was created")
        let album = try unwrap(PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [identifier], options: nil).firstObject, "Missing owned album")
        let contents = PHAsset.fetchAssets(in: album, options: nil)
        return (0..<contents.count).map { contents.object(at: $0).localIdentifier }
    }
    private func resource(_ identifier: String) throws -> PHAssetResource {
        try unwrap(PHAssetResource.assetResources(for: try asset(identifier)).first { $0.type == .photo },
            "Missing owned photo resource")
    }
    private func fingerprint(_ identifier: String) async throws -> PhotoSourceFingerprint {
        try await PhotoSourceFingerprint.capture(resource: try resource(identifier))
    }
    private func checkLocation(_ actual: CLLocation?, _ expected: CLLocation?, _ message: String) throws {
        try require(PhotoEditUndoBatch.sameLocation(actual, expected), message)
    }
    private func checkAttributes(_ identifier: String, index: Int, date: Date, location: CLLocation?) throws {
        let current = try asset(identifier)
        try require(current.creationDate == date.addingTimeInterval(Double(index)), "Creation date changed")
        try require(current.isFavorite == (index == 0), "Favorite attribute changed")
        try checkLocation(current.location, location, "Library location did not match the expected value")
    }

    private func prepareAssets(date: Date, initialLocation: CLLocation,
                               phase: @MainActor (String) -> Void) async throws -> [PhotoSourceFingerprint] {
        if let importPrefix {
            try require(importPrefix.count == 36 && UUID(uuidString: importPrefix) != nil,
                "External fixture prefix must be a UUID without paths or extra text")
            let names = ["\(importPrefix)-A.png", "\(importPrefix)-middle.jpg", "\(importPrefix)-C.png"]
            var matches: [String: [PHAsset]] = [:]
            let images = PHAsset.fetchAssets(with: .image, options: nil)
            for index in 0..<images.count {
                let candidate = images.object(at: index)
                let resources = PHAssetResource.assetResources(for: candidate)
                let matchingNames = Set(resources.map(\.originalFilename)).intersection(names)
                for name in matchingNames { matches[name, default: []].append(candidate) }
            }
            var assets: [PHAsset] = []
            for (index, name) in names.enumerated() {
                let candidates = matches[name] ?? []
                try require(candidates.count == 1, "Expected exactly one external synthetic resource named \(name)")
                let candidate = candidates[0]
                let resources = PHAssetResource.assetResources(for: candidate)
                try require(resources.count == 1 && resources[0].type == .photo
                    && resources[0].originalFilename == name
                    && UTType(resources[0].uniformTypeIdentifier)?.conforms(to: types[index]) == true,
                    "External fixture resource type/name differs")
                try require(candidate.pixelWidth > 0 && candidate.pixelWidth <= 64
                    && candidate.pixelHeight > 0 && candidate.pixelHeight <= 64
                    && !candidate.mediaSubtypes.contains(.photoLive),
                    "External fixture must be a small synthetic still image")
                assets.append(candidate)
            }
            try require(Set(assets.map(\.localIdentifier)).count == 3, "External fixture IDs overlap")
            // The runner explicitly owns these exact synthetic UUID resources.
            // Register them only after every candidate passes the safe boundary.
            owned.assets = assets.map(\.localIdentifier)
            var originals: [PhotoSourceFingerprint] = []
            for candidate in assets { originals.append(try await fingerprint(candidate.localIdentifier)) }
            let ownedBox = owned, albumPrefix = prefix, preparedAssets = assets
            phase("initial-edit")
            try await PHPhotoLibrary.shared().performChanges {
                for (index, candidate) in preparedAssets.enumerated() {
                    let request = PHAssetChangeRequest(for: candidate)
                    request.creationDate = date.addingTimeInterval(Double(index))
                    request.location = index == 1 ? nil : initialLocation
                    request.isFavorite = index == 0
                }
                let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumPrefix)
                album.addAssets(preparedAssets as NSArray)
                ownedBox.albums.append(album.placeholderForCreatedAssetCollection.localIdentifier)
            }
            return originals
        }

        sources = filenames.map {
            FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\($0)")
        }
        for (index, url) in sources.enumerated() {
            let pixels = Data((0..<8).map { UInt8(20 + index * 50 + $0 * 7) })
            let provider = try unwrap(CGDataProvider(data: pixels as CFData), "Cannot create synthetic image data")
            let image = try unwrap(CGImage(width: 4, height: 2, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                "Cannot create synthetic image")
            let destination = try unwrap(CGImageDestinationCreateWithURL(
                url as CFURL, types[index].identifier as CFString, 1, nil), "Cannot encode synthetic image")
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
            try require(CGImageDestinationFinalize(destination), "Synthetic image encoding failed")
        }
        let originals = try sources.map { try PhotoSourceFingerprint.capture(at: $0) }
        let importSources = sources, importTypes = types, importFilenames = filenames, ownedBox = owned, albumPrefix = prefix
        phase("import")
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for (index, url) in importSources.enumerated() {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                if #available(iOS 26, *) { options.contentType = importTypes[index] }
                else { options.uniformTypeIdentifier = importTypes[index].identifier }
                options.originalFilename = importFilenames[index]
                options.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: url, options: options)
                request.creationDate = date.addingTimeInterval(Double(index))
                request.location = index == 1 ? nil : initialLocation
                request.isFavorite = index == 0
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                placeholders.append(placeholder)
                ownedBox.assets.append(placeholder.localIdentifier)
            }
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumPrefix)
            album.addAssets(placeholders as NSArray)
            ownedBox.albums.append(album.placeholderForCreatedAssetCollection.localIdentifier)
        }
        return originals
    }

    func verify(phase: @MainActor (String) -> Void) async throws {
        let authorization = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        try require(authorization == .authorized, "Batch replacement requires full Photos access")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let initialLocation = CLLocation(latitude: 10, longitude: 20)
        let originals = try await prepareAssets(date: date, initialLocation: initialLocation, phase: phase)
        let owned = owned, sources = sources
        let originalIDs = owned.assets
        try require(originalIDs.count == 3, "Fixture import did not create exactly three owned assets")
        albumID = try unwrap(owned.albums.first, "Fixture import did not create an owned album")
        try require(try albumOrder() == originalIDs, "Initial shared album order differs")
        for index in originalIDs.indices {
            let actual = try await fingerprint(originalIDs[index])
            try require(actual == originals[index], "Fixture import changed original encoded bytes")
        }
        let middleVersion = try unwrap(try asset(originalIDs[1]).modificationDate, "Middle asset has no version")
        let profile = MetadataProfile(author: "Batch QA Author", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: true, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let location = PhotoLibraryLocationFactory.location(for: point)
        let batch = PhotoEditUndoBatch()
        var prepared: [PhotoLibraryAssetReplacement.PreparedReplacement] = []
        for index in [0, 2] {
            prepared.append(try await PhotoLibraryAssetReplacement.prepareMetadata(
                asset: try asset(originalIDs[index]), point: point, profile: profile))
        }
        let observation = PhotoLibraryBatchTestCommitObservation()
        phase("replacement")
        let results = await PhotoLibraryAssetReplacement.commitPreparedBatch(prepared, undoBatch: batch,
            beforeReplacement: { observation.confirm() }, onCommitted: { observation.record(batch) })
        owned.assets.append(contentsOf: batch.replacementIdentifiers.values)
        let committed = observation.snapshot
        try require(committed.confirmations == 1 && committed.commits == 1,
            "Core batch did not commit and confirm exactly once")
        try require(committed.changes == 2 && committed.identifiers.count == 2,
            "Not every core member was journaled before readback")
        try require(results.count == 2, "Core batch result count differs")
        let newIDs = try results.map { try $0.get() }
        try require(batch.changeCount == 2, "Core undo journal member count differs")
        try require(batch.replacementIdentifiers[originalIDs[0]] == newIDs[0]
            && batch.replacementIdentifiers[originalIDs[2]] == newIDs[1], "Core identifier mapping differs")
        try require(try albumOrder() == [newIDs[0], originalIDs[1], newIDs[1]], "Replacement shared album order differs")
        try require(PHAsset.fetchAssets(withLocalIdentifiers: [originalIDs[0], originalIDs[2]], options: nil).count == 0,
            "Replaced originals remain in the library")
        for (offset, index) in [0, 2].enumerated() {
            try checkAttributes(newIDs[offset], index: index, date: date, location: location)
            let expected = try unwrap(prepared[offset].resources.first { $0.type == .photo }, "No prepared photo resource")
            let actual = try await fingerprint(newIDs[offset])
            try require(actual == expected.fingerprint, "Replacement resource bytes differ from the prepared resource")
        }
        try require(try asset(originalIDs[1]).modificationDate == middleVersion, "Unselected middle asset changed")
        let middleFingerprint = try await fingerprint(originalIDs[1])
        try require(middleFingerprint == originals[1], "Unselected middle resource changed")

        phase("undo")
        let report = await batch.undo()
        owned.assets.append(contentsOf: report.libraryIdentifierChanges.values)
        try require(report.errors.isEmpty && report.restoredCount == 2 && report.remainingCount == 0 && !batch.hasChanges,
            "Core undo failed: \(report.errors)")
        let firstRestored = try unwrap(report.libraryIdentifierChanges[newIDs[0]], "Core first restored ID missing")
        let lastRestored = try unwrap(report.libraryIdentifierChanges[newIDs[1]], "Core last restored ID missing")
        try require(report.libraryIdentifierChanges[originalIDs[0]] == firstRestored
            && report.libraryIdentifierChanges[originalIDs[2]] == lastRestored, "Core undo original ID mappings differ")
        try require(try albumOrder() == [firstRestored, originalIDs[1], lastRestored], "Core undo shared album order differs")
        try require(PHAsset.fetchAssets(withLocalIdentifiers: newIDs, options: nil).count == 0, "Core replaced IDs remain after undo")
        for (identifier, index) in [(firstRestored, 0), (lastRestored, 2)] {
            try checkAttributes(identifier, index: index, date: date, location: initialLocation)
            let actual = try await fingerprint(identifier)
            try require(actual == originals[index], "Core undo did not restore original PNG bytes")
        }
        try require(try asset(originalIDs[1]).modificationDate == middleVersion, "Core undo changed the unselected middle asset")

        let disabled = MetadataProfile(author: "Saved but disabled", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        var replacements: [PhotoLibraryReplacement] = []
        for (index, identifier) in [firstRestored, originalIDs[1], lastRestored].enumerated() {
            let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: identifier)
            replacements.append(PhotoLibraryReplacement(resultID: UUID(), assetIdentifier: identifier,
                taggedURL: nil, point: point, mediaKind: .photo, expectedModificationDate: version.modificationDate,
                metadataProfile: index == 1 ? disabled : profile))
        }
        let mixedBatch = PhotoEditUndoBatch()
        let mixedObservation = PhotoLibraryBatchTestCommitObservation()
        phase("mixed-replacement")
        let outcomes = await PhotoLibrarySaver.replaceCurrentVersions(replacements, undoBatch: mixedBatch,
            beforeReplacement: { mixedObservation.confirm() })
        owned.assets.append(contentsOf: mixedBatch.replacementIdentifiers.values)
        try require(mixedObservation.snapshot.confirmations == 1 && outcomes.count == 3, "Mixed confirmation/result count differs")
        for (index, replacement) in replacements.enumerated() {
            if index == 1 {
                guard case .locationOnly = outcomes[replacement.resultID] else {
                    throw PhotoLibraryBatchTestError.check("Mixed JPEG location update failed: \(outcomes)")
                }
            } else {
                guard case .success = outcomes[replacement.resultID] else {
                    throw PhotoLibraryBatchTestError.check("Mixed PNG replacement failed: \(outcomes)")
                }
            }
        }
        try require(mixedBatch.changeCount == 3 && mixedBatch.replacementIdentifiers.count == 2, "Mixed undo journal counts differ")
        let mixedFirst = try unwrap(mixedBatch.replacementIdentifiers[firstRestored], "Mixed first replacement ID missing")
        let mixedLast = try unwrap(mixedBatch.replacementIdentifiers[lastRestored], "Mixed last replacement ID missing")
        try require(try albumOrder() == [mixedFirst, originalIDs[1], mixedLast], "Mixed shared album order differs")
        try require(PHAsset.fetchAssets(withLocalIdentifiers: [firstRestored, lastRestored], options: nil).count == 0,
            "Mixed replaced originals remain")
        for (index, identifier) in [mixedFirst, originalIDs[1], mixedLast].enumerated() {
            try checkAttributes(identifier, index: index, date: date, location: location)
        }
        let mixedMiddle = try await fingerprint(originalIDs[1])
        try require(mixedMiddle == originals[1], "Location-only JPEG bytes changed")
        for identifier in [mixedFirst, mixedLast] {
            try require(UTType(try resource(identifier).uniformTypeIdentifier)?.conforms(to: .png) == true, "Mixed PNG format changed")
        }

        phase("mixed-undo")
        let mixedReport = await mixedBatch.undo()
        owned.assets.append(contentsOf: mixedReport.libraryIdentifierChanges.values)
        try require(mixedReport.errors.isEmpty && mixedReport.restoredCount == 3
            && mixedReport.remainingCount == 0 && !mixedBatch.hasChanges, "Mixed undo failed: \(mixedReport.errors)")
        let mixedFirstRestored = try unwrap(mixedReport.libraryIdentifierChanges[mixedFirst], "Mixed first restored ID missing")
        let mixedLastRestored = try unwrap(mixedReport.libraryIdentifierChanges[mixedLast], "Mixed last restored ID missing")
        try require(try albumOrder() == [mixedFirstRestored, originalIDs[1], mixedLastRestored], "Mixed undo shared album order differs")
        try require(PHAsset.fetchAssets(withLocalIdentifiers: [mixedFirst, mixedLast], options: nil).count == 0,
            "Mixed replaced IDs remain after undo")
        for (index, identifier) in [mixedFirstRestored, originalIDs[1], mixedLastRestored].enumerated() {
            try checkAttributes(identifier, index: index, date: date, location: index == 1 ? nil : initialLocation)
            let actual = try await fingerprint(identifier)
            try require(actual == originals[index], "Mixed undo did not restore the original resource bytes")
        }
        for index in sources.indices {
            try require(try PhotoSourceFingerprint.capture(at: sources[index]) == originals[index], "Synthetic source file was modified")
        }
    }

    private func explicitCleanupTargets() throws -> (assets: [PHAsset], albums: [PHAssetCollection]) {
        let environment = ProcessInfo.processInfo.environment
        let assetValues = environment["SHUTTERMAP_BATCH_PHOTOS_CLEANUP_ASSET_UUIDS"]
        let albumValues = environment["SHUTTERMAP_BATCH_PHOTOS_CLEANUP_ALBUM_UUIDS"]
        guard assetValues != nil || albumValues != nil else { return ([], []) }
        let assetText = try unwrap(assetValues, "Explicit cleanup requires both asset and album UUID lists")
        let albumText = try unwrap(albumValues, "Explicit cleanup requires both asset and album UUID lists")
        func identifiers(_ value: String) throws -> Set<UUID> {
            let entries = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            var result: Set<UUID> = []
            for entry in entries {
                let components = entry.split(separator: "/", omittingEmptySubsequences: false)
                let raw = String(components.first ?? "")
                try require(raw.count == 36 && (entry == raw || entry == raw + "/L0/001"),
                    "Explicit cleanup identifier must be a UUID or a complete Photos local identifier")
                let identifier = try unwrap(UUID(uuidString: raw), "Explicit cleanup contains an invalid UUID")
                try require(result.insert(identifier).inserted, "Explicit cleanup contains a duplicate UUID")
            }
            return result
        }
        let assetUUIDs = try identifiers(assetText), albumUUIDs = try identifiers(albumText)
        func uuid(_ localIdentifier: String) -> UUID? {
            UUID(uuidString: String(localIdentifier.split(separator: "/").first ?? ""))
        }
        var assets: [PHAsset] = [], albums: [PHAssetCollection] = []
        let allAssets = PHAsset.fetchAssets(with: .image, options: nil)
        for index in 0..<allAssets.count {
            let candidate = allAssets.object(at: index)
            guard let identifier = uuid(candidate.localIdentifier), assetUUIDs.contains(identifier) else { continue }
            let resources = PHAssetResource.assetResources(for: candidate)
            try require(resources.count == 1 && resources[0].type == .photo
                && resources[0].originalFilename == "replacement-original.png",
                "Explicit cleanup asset is not the confirmed interrupted replacement fixture")
            assets.append(candidate)
        }
        let allAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for index in 0..<allAlbums.count {
            let candidate = allAlbums.object(at: index)
            guard let identifier = uuid(candidate.localIdentifier), albumUUIDs.contains(identifier) else { continue }
            try require(candidate.localizedTitle?.hasPrefix("ShutterMap Replacement Test") == true,
                "Explicit cleanup album title differs from the confirmed test fixture")
            let contents = PHAsset.fetchAssets(in: candidate, options: nil)
            for memberIndex in 0..<contents.count {
                let member = contents.object(at: memberIndex)
                try require(uuid(member.localIdentifier).map { assetUUIDs.contains($0) } == true,
                    "Explicit cleanup album contains an asset outside its explicit UUID list")
            }
            albums.append(candidate)
        }
        // Missing identifiers have already been removed; this cleanup is safe
        // to retry. Any present candidate must pass every check before mutation.
        return (assets, albums)
    }

    func cleanup() async throws {
        defer { sources.forEach { try? FileManager.default.removeItem(at: $0) } }
        let extra = try explicitCleanupTargets()
        let ownAssets = PHAsset.fetchAssets(withLocalIdentifiers: Array(Set(owned.assets)), options: nil)
        let ownAlbums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: owned.albums, options: nil)
        var assets = (0..<ownAssets.count).map { ownAssets.object(at: $0) }
        var albums = (0..<ownAlbums.count).map { ownAlbums.object(at: $0) }
        assets.append(contentsOf: extra.assets)
        albums.append(contentsOf: extra.albums)
        let assetIDs = Array(Set(assets.map(\.localIdentifier)))
        let albumIDs = Array(Set(albums.map(\.localIdentifier)))
        let assetTargets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        let albumTargets = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIDs, options: nil)
        if assetTargets.count > 0 || albumTargets.count > 0 {
            try await PHPhotoLibrary.shared().performChanges {
                if assetTargets.count > 0 { PHAssetChangeRequest.deleteAssets(assetTargets) }
                if albumTargets.count > 0 { PHAssetCollectionChangeRequest.deleteAssetCollections(albumTargets) }
            }
        }
        try require(PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil).count == 0, "Owned assets remain after cleanup")
        try require(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIDs, options: nil).count == 0,
            "Owned test album remains after cleanup")
        cleanupExtraAssets = extra.assets.count
        cleanupExtraAlbums = extra.albums.count
    }
}
#endif
#endif
