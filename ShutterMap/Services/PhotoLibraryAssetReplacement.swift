import Foundation
import CryptoKit
import Photos
import CoreLocation
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

typealias PhotoLibraryReplacementConfirmation = @MainActor @Sendable () async throws -> Void

/// A same-format replacement creates a new asset and removes the selected one
/// in one Photos transaction. Exported copies never use this path.
enum PhotoLibraryAssetReplacement {
    enum ReplacementError: LocalizedError {
        case unavailable, changed, verificationFailed, fullAccessRequired
        case metadataUpdateFailed(String)
        var errorDescription: String? {
            switch self {
            case .metadataUpdateFailed(let message): message
            case .fullAccessRequired: L10n.text("请在设置中允许访问所有照片，以保留相册。")
            case .unavailable: L10n.text("无法保留原照片的信息，未替换。")
            case .changed: L10n.text("照片之后又被修改，未替换。请重新选择。")
            case .verificationFailed: L10n.text("照片已替换，但未能完成校验。可撤回后重试。")
            }
        }
    }

    // Limited access cannot enumerate user albums, so replacement would lose
    // memberships that PhotoKit conceals. Direct edits and exported copies do
    // not need this stricter permission because neither removes the original.
    static func requireFullLibraryAccess(_ status: PHAuthorizationStatus) throws {
        guard status == .authorized else { throw ReplacementError.fullAccessRequired }
    }

    struct State: @unchecked Sendable {
        var identifier: String
        var modificationDate: Date?
        let creationDate: Date?
        let location: CLLocation?
        let favorite: Bool
        let hidden: Bool
        let albumIDs: Set<String>

        init(_ asset: PHAsset) throws {
            guard let modificationDate = asset.modificationDate else { throw ReplacementError.unavailable }
            identifier = asset.localIdentifier
            self.modificationDate = modificationDate
            creationDate = asset.creationDate
            location = asset.location
            favorite = asset.isFavorite
            hidden = asset.isHidden
            albumIDs = Set(Self.albums(asset).map(\.localIdentifier))
        }

        init(identifier: String, attributes: State, location: CLLocation?) {
            self.identifier = identifier
            modificationDate = nil // Committed, but readback is not yet available.
            creationDate = attributes.creationDate; self.location = location
            favorite = attributes.favorite; hidden = attributes.hidden; albumIDs = attributes.albumIDs
        }

        init(identifier: String, modificationDate: Date?, creationDate: Date? = nil,
             location: CLLocation? = nil, favorite: Bool = false, hidden: Bool = false,
             albumIDs: Set<String> = []) {
            self.identifier = identifier; self.modificationDate = modificationDate
            self.creationDate = creationDate; self.location = location
            self.favorite = favorite; self.hidden = hidden; self.albumIDs = albumIDs
        }

        static func albums(_ asset: PHAsset) -> [PHAssetCollection] {
            let result = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
            return (0..<result.count).map { result.object(at: $0) }
        }

        func unchangedAsset(requiresFullAccess: Bool = true) throws -> PHAsset {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if requiresFullAccess { try requireFullLibraryAccess(status) }
            else if status != .authorized && status != .limited { throw ReplacementError.unavailable }
            guard let modificationDate,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
                  asset.modificationDate == modificationDate,
                  asset.creationDate == creationDate,
                  asset.isFavorite == favorite, asset.isHidden == hidden,
                  PhotoEditUndoBatch.sameLocation(asset.location, location),
                  Set(Self.albums(asset).map(\.localIdentifier)) == albumIDs else {
                throw ReplacementError.changed
            }
            return asset
        }
    }

    struct Resource: @unchecked Sendable {
        let type: PHAssetResourceType
        let url: URL
        let filename: String
        let uniformTypeIdentifier: String
        let fingerprint: PhotoSourceFingerprint

        func add(to request: PHAssetCreationRequest) {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            if #available(iOS 26, macOS 26, *) { options.contentType = UTType(uniformTypeIdentifier) }
            else { options.uniformTypeIdentifier = uniformTypeIdentifier }
            options.shouldMoveFile = false
            request.addResource(with: type, fileURL: url, options: options)
        }
    }

    final class Backup: @unchecked Sendable {
        let original: State
        let resources: [Resource]
        private let directory: URL
        init(original: State, resources: [Resource], directory: URL) {
            self.original = original; self.resources = resources; self.directory = directory
        }
        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    /// Own staged files until PhotoKit finishes importing the complete batch.
    /// The separate original backup remains owned by Change after a commit.
    final class PreparedReplacement: @unchecked Sendable {
        let backup: Backup
        let resources: [Resource]
        let location: CLLocation?
        private let stagingDirectory: URL?

        init(backup: Backup, resources: [Resource], location: CLLocation?, stagingDirectory: URL? = nil) {
            self.backup = backup; self.resources = resources; self.location = location
            self.stagingDirectory = stagingDirectory
        }

        deinit {
            if let stagingDirectory { try? FileManager.default.removeItem(at: stagingDirectory) }
        }
    }

    struct PreparedUndo: @unchecked Sendable {
        let change: Change
        let expected: State
        // A prior restoration whose strict readback now succeeds needs no
        // second delete/create transaction merely to finish its undo entry.
        let needsExchange: Bool
    }

    final class Change: @unchecked Sendable {
        let backup: Backup
        var current: State
        let appliedResources: [Resource]
        private var recoveryResources: [ResourceIdentity]?
        private var hasCommittedRestoration = false
        private(set) var committedUndoIdentifierChanges: [String: String] = [:]
        init(backup: Backup, current: State, appliedResources: [Resource]) {
            self.backup = backup; self.current = current; self.appliedResources = appliedResources
        }

        /// Only an immediate, version-checked observation of this committed
        /// asset can become the recovery baseline. A failed undo readback may
        /// capture its own just-committed restoration, never a later user edit.
        func captureRecoveryBaseline() async throws {
            let identities = try await resourceIdentities(of: current)
            recoveryResources = identities
        }

        func prepareUndo() async throws -> PreparedUndo {
            // Only our immediate post-commit observation can authorize a
            // later deletion. Never learn a missing version during a retry:
            // the asset may have acquired a user's edits in the meantime.
            guard current.modificationDate != nil else { throw ReplacementError.unavailable }
            if hasCommittedRestoration {
                do {
                    let verified = try await verifyCreatedAsset(current, resources: backup.resources)
                    return PreparedUndo(change: self, expected: verified, needsExchange: false)
                } catch is CancellationError { throw CancellationError() }
                catch { /* An unchanged recovery baseline may still authorize another restore. */ }
            }
            let verified: State
            if let recoveryResources {
                guard PhotoLibraryAssetReplacement.sameResourceIdentities(try await resourceIdentities(of: current), recoveryResources) else {
                    throw ReplacementError.changed
                }
                verified = current
            } else {
                verified = try await verifyCreatedAsset(current,
                    resources: hasCommittedRestoration ? backup.resources : appliedResources)
            }
            return PreparedUndo(change: self, expected: verified, needsExchange: true)
        }

        func recordCommittedUndo(_ restored: State) {
            // The exchange is committed even if readback fails or cancellation
            // arrives now. Keep its new identity and the original backup before
            // awaiting verification, so a retry never targets the deleted asset.
            let deletedIdentifier = current.identifier
            current = restored
            hasCommittedRestoration = true
            recoveryResources = nil
            committedUndoIdentifierChanges = committedUndoIdentifierChanges.mapValues {
                $0 == deletedIdentifier ? restored.identifier : $0
            }
            committedUndoIdentifierChanges[deletedIdentifier] = restored.identifier
            committedUndoIdentifierChanges[backup.original.identifier] = restored.identifier
        }

        func verifyCommittedUndo() async throws -> State {
            do {
                current = try await verifyCreatedAsset(current, resources: backup.resources)
            } catch {
                // Retain this checked baseline only immediately after our own
                // commit. Failed readback keeps the undo entry and backup alive.
                try? await captureRecoveryBaseline()
                throw ReplacementError.verificationFailed
            }
            return current
        }

        func undo() async throws -> (State, [String: String]) {
            let prepared = try await prepareUndo()
            if prepared.needsExchange {
                try await commitPreparedUndos([prepared])
                _ = try await verifyCommittedUndo()
            } else {
                current = prepared.expected
            }
            return (current, committedUndoIdentifierChanges)
        }
    }

    struct ResourceIdentity: Equatable, Sendable {
        let type: Int
        let filename: String
        let fingerprint: PhotoSourceFingerprint
    }

    /// Includes all Photos resources, not just the output file. Guard before
    /// and after network reads to avoid capturing changes made during readback.
    private static func resourceIdentities(of state: State) async throws -> [ResourceIdentity] {
        let asset = try state.unchangedAsset()
        var identities: [ResourceIdentity] = []
        for resource in PHAssetResource.assetResources(for: asset) {
            try Task.checkCancellation()
            identities.append(ResourceIdentity(type: resource.type.rawValue,
                filename: resource.originalFilename,
                fingerprint: try await PhotoSourceFingerprint.capture(resource: resource)))
        }
        guard !identities.isEmpty else { throw ReplacementError.unavailable }
        _ = try state.unchangedAsset()
        return identities
    }

    static func sameResourceIdentities(_ lhs: [ResourceIdentity], _ rhs: [ResourceIdentity]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var remaining = rhs
        for identity in lhs {
            guard let index = remaining.firstIndex(of: identity) else { return false }
            remaining.remove(at: index)
        }
        return true
    }


    private static func download(_ resource: PHAssetResource, to url: URL,
                                 options: PHAssetResourceRequestOptions) async throws {
        let manager = PHAssetResourceManager.default()
        try await PhotoLibraryResourceFileTransfer.write(to: url) { chunk, completion in
            let request = manager.requestData(for: resource, options: options,
                dataReceivedHandler: chunk, completionHandler: completion)
            return { manager.cancelDataRequest(request) }
        }
    }

    static func prepareBackup(for asset: PHAsset, stagedResources: [PHAssetResourceType: URL] = [:]) async throws -> Backup {
        try requireFullLibraryAccess(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        guard (asset.mediaType == .image || asset.mediaType == .video),
              asset.canPerform(.delete), asset.burstIdentifier == nil
        else { throw ReplacementError.unavailable }
        let state = try State(asset)
        let originals = PHAssetResource.assetResources(for: asset)
        let allowed: Set<PHAssetResourceType> = [.photo, .fullSizePhoto, .adjustmentBasePhoto,
            .adjustmentData, .pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo,
            .video, .fullSizeVideo]
        guard originals.contains(where: { $0.type == .photo || $0.type == .video }),
              originals.allSatisfy({ allowed.contains($0.type) }),
              PHAssetCreationRequest.supportsAssetResourceTypes(originals.map { NSNumber(value: $0.type.rawValue) })
        else { throw ReplacementError.unavailable }
        // Every regular album must be editable before any deletion is requested.
        for album in State.albums(asset) {
            guard album.canPerform(.addContent), album.canPerform(.removeContent) else {
                throw ReplacementError.unavailable
            }
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-AssetUndo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        do {
            var resources: [Resource] = []
            for (index, resource) in originals.enumerated() {
                try Task.checkCancellation()
                let url = directory.appendingPathComponent("\(index)-\(UUID().uuidString)")
                    .appendingPathExtension(URL(fileURLWithPath: resource.originalFilename).pathExtension)
                if let staged = stagedResources[resource.type] {
                    try FileManager.default.copyItem(at: staged, to: url)
                } else {
                    let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = true
                    try await download(resource, to: url, options: options)
                }
                resources.append(Resource(type: resource.type, url: url,
                    filename: resource.originalFilename, uniformTypeIdentifier: resource.uniformTypeIdentifier,
                    fingerprint: try PhotoSourceFingerprint.capture(at: url)))
            }
            _ = try state.unchangedAsset()
            return Backup(original: state, resources: resources, directory: directory)
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    static func replace(asset: PHAsset, file: URL, location: CLLocation?,
                        undoBatch: PhotoEditUndoBatch?,
                        beforeReplacement: PhotoLibraryReplacementConfirmation? = nil) async throws -> String {
        let prepared = try await prepareReplacement(asset: asset, file: file, location: location)
        return try await commitPreparedBatch([prepared], undoBatch: undoBatch,
            beforeReplacement: beforeReplacement)[0].get()
    }

    static func prepareReplacement(asset: PHAsset, file: URL,
                                   location: CLLocation?) async throws -> PreparedReplacement {
        try Task.checkCancellation()
        let accessed = file.startAccessingSecurityScopedResource()
        defer { if accessed { file.stopAccessingSecurityScopedResource() } }
        let backup = try await prepareBackup(for: asset)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), !type.conforms(to: .rawImage),
              let original = backup.resources.first(where: { $0.type == .photo }) else {
            throw ReplacementError.unavailable
        }
        let originalName = URL(fileURLWithPath: original.filename)
        let nameType = UTType(filenameExtension: originalName.pathExtension)
        let filename = nameType.map { type.conforms(to: $0) || $0.conforms(to: type) } == true
            ? original.filename
            : originalName.deletingPathExtension().lastPathComponent + "." + (type.preferredFilenameExtension ?? file.pathExtension)
        // This legacy entry accepts still images only. A single picker file
        // must never flatten a Live Photo or replace a video resource.
        guard !asset.mediaSubtypes.contains(.photoLive), asset.mediaType == .image else {
            throw ReplacementError.unavailable
        }
        let directory = try stagingDirectory(prefix: "ShutterMap-Replacement")
        do {
            // A caller's file or security-scoped representation can disappear
            // while other assets are prepared. Import our own checked copy.
            let fingerprint = try PhotoSourceFingerprint.capture(at: file)
            let staged = directory.appendingPathComponent("resource").appendingPathExtension(file.pathExtension)
            try FileManager.default.copyItem(at: file, to: staged)
            guard try PhotoSourceFingerprint.capture(at: staged) == fingerprint,
                  try PhotoSourceFingerprint.capture(at: file) == fingerprint else {
                throw ReplacementError.changed
            }
            try Task.checkCancellation()
            let resource = Resource(type: .photo, url: staged, filename: filename,
                uniformTypeIdentifier: identifier, fingerprint: fingerprint)
            return PreparedReplacement(backup: backup, resources: [resource], location: location,
                stagingDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// Writes the actual current resources; a picker preview is never the source.
    /// Unedited Live Photo motion/audio remains encoded in its paired movie.
    static func writeMetadata(asset: PHAsset, point: LocationPoint,
                              profile: MetadataProfile, undoBatch: PhotoEditUndoBatch?,
                              beforeReplacement: PhotoLibraryReplacementConfirmation? = nil) async throws -> String {
        let prepared = try await prepareMetadata(asset: asset, point: point, profile: profile)
        return try await commitPreparedBatch([prepared], undoBatch: undoBatch,
            beforeReplacement: beforeReplacement)[0].get()
    }

    static func prepareMetadata(asset: PHAsset, point: LocationPoint,
                                profile: MetadataProfile) async throws -> PreparedReplacement {
        try Task.checkCancellation()
        let backup = try await prepareBackup(for: asset)
        let current = try currentResources(in: backup.resources, isVideo: asset.mediaType == .video,
            isLivePhoto: asset.mediaSubtypes.contains(.photoLive))
        let directory = try stagingDirectory(prefix: "ShutterMap-ResourceMetadata")
        do {
            var updated: [Resource] = []
            for original in current {
                try Task.checkCancellation()
                let output = try await PhotoMetadataService.shared.writeLibraryResource(
                    sourceURL: original.url, originalFilename: original.filename, point: point,
                    captureDate: backup.original.creationDate
                        ?? point.timestamp.addingTimeInterval(-TimeInterval(profile.cameraClockOffsetSeconds)),
                    profile: profile, outputDirectory: directory)
                updated.append(Resource(type: original.type, url: output, filename: original.filename,
                    uniformTypeIdentifier: original.uniformTypeIdentifier,
                    fingerprint: try PhotoSourceFingerprint.capture(at: output)))
            }
            if let pair = updated.first(where: { $0.type == .pairedVideo }),
               let photo = updated.first(where: { $0.type == .photo }) {
                try await validateLivePhoto(photo: photo.url, video: pair.url)
            }
            try Task.checkCancellation()
            return PreparedReplacement(backup: backup, resources: updated,
                location: PhotoLibraryLocationFactory.location(for: point), stagingDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func stagingDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    static func exportCopy(identifier: String, expectedModificationDate: Date?,
                           point: LocationPoint, profile: MetadataProfile,
                           outputDirectory: URL) async throws -> (photo: URL, pairedVideo: URL?) {
        let delivered = try await exportCopyWithFingerprints(
            identifier: identifier,
            expectedModificationDate: expectedModificationDate,
            point: point,
            profile: profile,
            outputDirectory: outputDirectory
        )
        return (delivered.photo, delivered.pairedVideo)
    }

    struct DeliveredExportPair: Sendable {
        let photo: URL
        let pairedVideo: URL?
        let photoFingerprint: PhotoSourceFingerprint
        let pairedVideoFingerprint: PhotoSourceFingerprint?
    }

    static func exportCopyWithFingerprints(
        identifier: String, expectedModificationDate: Date?,
        point: LocationPoint, profile: MetadataProfile, outputDirectory: URL
    ) async throws -> DeliveredExportPair {
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            throw ReplacementError.unavailable
        }
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(expectedModificationDate: expectedModificationDate,
            currentModificationDate: asset.modificationDate) {}
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-CurrentResources-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let stagingDirectory = directory.appendingPathComponent("StagedOutputs", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let (primary, pair, selected) = try selectedResources(for: asset)
        var outputs: [PHAssetResourceType: URL] = [:]
        for resource in selected {
            let url = directory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(URL(fileURLWithPath: resource.originalFilename).pathExtension)
            let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = true
            try await download(resource, to: url, options: options)
            outputs[resource.type] = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: url, originalFilename: resource.originalFilename, point: point,
                captureDate: asset.creationDate
                    ?? point.timestamp.addingTimeInterval(-TimeInterval(profile.cameraClockOffsetSeconds)),
                profile: profile,
                outputDirectory: stagingDirectory)
        }
        let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(expectedModificationDate: expectedModificationDate,
            currentModificationDate: current?.modificationDate) {}
        guard let stagedPhoto = outputs[primary] else { throw ReplacementError.unavailable }
        if let stagedVideo = outputs[pair] {
            try await validateLivePhoto(photo: stagedPhoto, video: stagedVideo)
        }
        return try deliverStagedExportPairWithFingerprints(
            stagedPhoto: stagedPhoto,
            stagedVideo: outputs[pair],
            into: outputDirectory
        )
    }

    static func deliverStagedExportPair(
        stagedPhoto: URL,
        stagedVideo: URL?,
        into outputDirectory: URL,
        deliverFile: (URL, URL) throws -> Void = { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    ) throws -> (photo: URL, pairedVideo: URL?) {
        let delivered = try deliverStagedExportPairWithFingerprints(
            stagedPhoto: stagedPhoto,
            stagedVideo: stagedVideo,
            into: outputDirectory,
            deliverFile: deliverFile
        )
        return (delivered.photo, delivered.pairedVideo)
    }

    static func deliverStagedExportPairWithFingerprints(
        stagedPhoto: URL,
        stagedVideo: URL?,
        into outputDirectory: URL,
        deliverFile: (URL, URL) throws -> Void = { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    ) throws -> DeliveredExportPair {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        // Capture trusted fingerprints in the private staging directory BEFORE moving
        // into the public output directory, and check cancellation strictly before the first move.
        let stagedPhotoFingerprint = try PhotoSourceFingerprint.capture(at: stagedPhoto)
        let stagedVideoFingerprint = try stagedVideo.map { try PhotoSourceFingerprint.capture(at: $0) }
        try Task.checkCancellation()

        func destinationURL(for stagedURL: URL) -> URL {
            let preferred = outputDirectory.appendingPathComponent(stagedURL.lastPathComponent)
            if !fileManager.fileExists(atPath: preferred.path) {
                return preferred
            }
            return MediaOutputFileNaming.unusedURL(
                in: outputDirectory,
                stem: stagedURL.deletingPathExtension().lastPathComponent,
                suffix: "",
                pathExtension: stagedURL.pathExtension
            )
        }

        let finalPhotoURL = destinationURL(for: stagedPhoto)
        try deliverFile(stagedPhoto, finalPhotoURL)

        guard let stagedVideo else {
            return DeliveredExportPair(
                photo: finalPhotoURL,
                pairedVideo: nil,
                photoFingerprint: stagedPhotoFingerprint,
                pairedVideoFingerprint: nil
            )
        }

        do {
            let finalVideoURL = destinationURL(for: stagedVideo)
            try deliverFile(stagedVideo, finalVideoURL)
            return DeliveredExportPair(
                photo: finalPhotoURL,
                pairedVideo: finalVideoURL,
                photoFingerprint: stagedPhotoFingerprint,
                pairedVideoFingerprint: stagedVideoFingerprint
            )
        } catch {
            // Roll back the delivered photo only if the destination path still
            // points to the exact file this export staged. Never delete a file
            // replaced concurrently by the user or a cloud sync client, and never
            // abort cleanup due to task cancellation.
            removeDeliveredFileIfUnchanged(
                at: finalPhotoURL,
                expectedFingerprint: stagedPhotoFingerprint
            )
            throw error
        }
    }

    private static func removeDeliveredFileIfUnchanged(
        at url: URL,
        expectedFingerprint: PhotoSourceFingerprint
    ) {
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            writingItemAt: url,
            options: .forDeleting,
            error: &coordinationError
        ) { coordinatedURL in
            guard let current = try? PhotoSourceFingerprint.capture(at: coordinatedURL, checksCancellation: false),
                  current == expectedFingerprint else {
                return
            }
            try? FileManager.default.removeItem(at: coordinatedURL)
        }
    }

    static func validateLivePhoto(photo: URL, video: URL) async throws {
        let _: Void = try await PhotoLibraryBoundedRequest.value(
            timeoutNanoseconds: 120_000_000_000, timeoutError: ReplacementError.unavailable
        ) { complete in
            let request = PHLivePhoto.request(withResourceFileURLs: [photo, video], placeholderImage: nil,
                targetSize: .zero, contentMode: .aspectFit) { livePhoto, info in
                if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                complete(livePhoto != nil ? .success(()) : .failure(ReplacementError.unavailable))
            }
            return { PHLivePhoto.cancelRequest(withRequestID: request) }
        }
    }

    private static func selectedResources(for asset: PHAsset) throws
        -> (primary: PHAssetResourceType, pair: PHAssetResourceType, selected: [PHAssetResource]) {
        let available = PHAssetResource.assetResources(for: asset)
        let isLive = asset.mediaSubtypes.contains(.photoLive)
        let (primary, pair) = try currentResourceTypes(available.map(\.type),
            isVideo: asset.mediaType == .video, isLivePhoto: isLive)
        return (primary, pair, available.filter { $0.type == primary || (isLive && $0.type == pair) })
    }

    static func clearMetadata(asset: PHAsset, scope: PhotoMetadataClearScope, undoBatch: PhotoEditUndoBatch?,
                              beforeReplacement: PhotoLibraryReplacementConfirmation? = nil) async throws -> PhotoMetadataClearSummary {
        let directory = try stagingDirectory(prefix: "ShutterMap-ResourceClear")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (primary, _, resources) = try selectedResources(for: asset)
        var staged: [PHAssetResourceType: URL] = [:]
        var outputs: [(type: PHAssetResourceType, resource: PHAssetResource, url: URL)] = []
        var embeddedLocation = false
        var embeddedWritten = false
        var needsReplacement = false
        for resource in resources {
            try Task.checkCancellation()
            let isPhoto = resource.type == primary && asset.mediaType == .image
            let url = directory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(URL(fileURLWithPath: resource.originalFilename).pathExtension)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await download(resource, to: url, options: options)
            staged[resource.type] = url
            let embedded = isPhoto
                ? try PhotoMetadataClearSummary.inspect(at: url, scope: scope)
                : try await PhotoMetadataService.shared.inspectVideoInformation(sourceURL: url, scope: scope)
            embeddedLocation = embeddedLocation || embedded.hadLocation
            embeddedWritten = embeddedWritten || embedded.hadWrittenInformation
            let output: URL
            if let effective = embedded.effectiveScope {
                needsReplacement = true
                if isPhoto {
                    let results = await PhotoMetadataService.shared.clearLocations(urls: [url],
                        scope: effective, outputDirectory: directory)
                    guard let result = results.first else { throw CancellationError() }
                    switch result.outcome {
                    case .success(let cleared, _): output = cleared
                    case .failure(let message): throw ReplacementError.metadataUpdateFailed(message)
                    }
                } else {
                    output = try await PhotoMetadataService.shared.writeClearedVideo(
                        sourceURL: url, scope: effective, outputDirectory: directory)
                }
            } else {
                output = url
            }
            let type: PHAssetResourceType = isPhoto ? .photo : (resource.type == primary ? .video : .pairedVideo)
            outputs.append((type, resource, output))
        }
        guard needsReplacement else {
            return try await PhotoLibrarySaver.clearLibraryLocationIfNeeded(for: asset, scope: scope, undoBatch: undoBatch)
        }
        // Reuse the downloaded current resources for undo. A version check after
        // all downloads prevents changes made while inspecting from being committed.
        let updated = try outputs.map { item in
            Resource(type: item.type, url: item.url, filename: item.resource.originalFilename,
                uniformTypeIdentifier: item.resource.uniformTypeIdentifier, fingerprint: try PhotoSourceFingerprint.capture(at: item.url))
        }
        let backup = try await prepareBackup(for: asset, stagedResources: staged)
        _ = try await commit(backup: backup, resources: updated,
            location: scope.removesLocation ? nil : asset.location, undoBatch: undoBatch, beforeReplacement: beforeReplacement)
        return PhotoMetadataClearSummary(scope: scope, hadLocation: embeddedLocation || asset.location != nil,
            hadWrittenInformation: embeddedWritten)
    }

    // Always use the current rendered resource when Photos supplies one. An
    // adjustment without its current resource must never silently revert edits.
    static func currentResourceTypes(_ types: [PHAssetResourceType], isVideo: Bool,
                                     isLivePhoto: Bool) throws -> (PHAssetResourceType, PHAssetResourceType) {
        let original: PHAssetResourceType = isVideo ? .video : .photo
        let rendered: PHAssetResourceType = isVideo ? .fullSizeVideo : .fullSizePhoto
        let edited = types.contains(.adjustmentData)
        let primary = types.contains(rendered) ? rendered : original
        let pair: PHAssetResourceType = types.contains(.fullSizePairedVideo) ? .fullSizePairedVideo : .pairedVideo
        guard types.filter({ $0 == primary }).count == 1,
              !edited || primary == rendered,
              !isLivePhoto || (types.filter({ $0 == pair }).count == 1
                && (!edited || pair == .fullSizePairedVideo)) else { throw ReplacementError.unavailable }
        return (primary, pair)
    }

    static func currentResources(in resources: [Resource], isVideo: Bool, isLivePhoto: Bool) throws -> [Resource] {
        let originalType: PHAssetResourceType = isVideo ? .video : .photo
        let (primary, pair) = try currentResourceTypes(resources.map(\.type),
            isVideo: isVideo, isLivePhoto: isLivePhoto)
        let candidates = resources.filter { $0.type == primary }
        guard candidates.count == 1, let type = UTType(candidates[0].uniformTypeIdentifier), !type.conforms(to: .rawImage) else {
            throw ReplacementError.unavailable
        }
        func asOriginal(_ resource: Resource, type: PHAssetResourceType) -> Resource {
            Resource(type: type, url: resource.url, filename: resource.filename,
                uniformTypeIdentifier: resource.uniformTypeIdentifier, fingerprint: resource.fingerprint)
        }
        var current = [asOriginal(candidates[0], type: originalType)]
        if isLivePhoto {
            let movies = resources.filter { $0.type == pair }
            guard movies.count == 1 else { throw ReplacementError.unavailable }
            current.append(asOriginal(movies[0], type: .pairedVideo))
        }
        return current
    }

    private static func commit(backup: Backup, resources: [Resource], location: CLLocation?,
                               undoBatch: PhotoEditUndoBatch?,
                               beforeReplacement: PhotoLibraryReplacementConfirmation? = nil) async throws -> String {
        if let pair = resources.first(where: { $0.type == .pairedVideo }),
           let photo = resources.first(where: { $0.type == .photo }) {
            try await validateLivePhoto(photo: photo.url, video: pair.url)
        }
        let prepared = PreparedReplacement(backup: backup, resources: resources, location: location)
        return try await commitPreparedBatch([prepared], undoBatch: undoBatch,
            beforeReplacement: beforeReplacement)[0].get()
    }

    /// The commit closure is invoked once. A successful transaction is fully
    /// journaled synchronously, even if cancellation arrives while it commits.
    static func commitAndRecordBatch<Item: Sendable, Committed: Sendable>(
        _ items: [Item], commitWhenEmpty: Bool = false,
        commit: @Sendable ([Item]) async throws -> [Committed],
        record: @Sendable (Item, Committed) -> Void
    ) async throws -> [Committed] {
        guard !items.isEmpty || commitWhenEmpty else { return [] }
        try Task.checkCancellation()
        let committed = try await commit(items)
        guard committed.count == items.count else { throw ReplacementError.unavailable }
        // There is deliberately no await or cancellation check in this loop.
        for (item, value) in zip(items, committed) { record(item, value) }
        return committed
    }

    static func commitPreparedBatch(
        _ prepared: [PreparedReplacement], undoBatch: PhotoEditUndoBatch?,
        beforeReplacement: PhotoLibraryReplacementConfirmation? = nil,
        supplementalChanges: (@Sendable () throws -> (@Sendable () -> Void))? = nil,
        onCommitted: (@Sendable () -> Void)? = nil,
        onFailure: (@Sendable (Error) -> Void)? = nil
    ) async -> [Result<String, Error>] {
        guard !prepared.isEmpty || supplementalChanges != nil else { return [] }
        guard prepared.isEmpty || undoBatch != nil else {
            onFailure?(ReplacementError.unavailable)
            return prepared.map { _ in .failure(ReplacementError.unavailable) }
        }
        let changes = RecordedChanges()
        do {
            _ = try await commitAndRecordBatch(prepared, commitWhenEmpty: supplementalChanges != nil,
                commit: { items in
                    try await exchangeBatch(items.map {
                        ExchangeRequest(expected: $0.backup.original, resources: $0.resources,
                            attributes: $0.backup.original, location: $0.location)
                    }, beforeReplacement: beforeReplacement, supplementalChanges: supplementalChanges)
                }, record: { item, current in
                    let change = Change(backup: item.backup, current: current, appliedResources: item.resources)
                    undoBatch?.recordRecreatedLibraryAsset(change)
                    changes.append(change)
                })
            onCommitted?()
        } catch {
            onFailure?(error)
            return prepared.map { _ in .failure(error) }
        }
        var results: [Result<String, Error>] = []
        for change in changes.values {
            do {
                change.current = try await verifyCreatedAsset(change.current, resources: change.appliedResources)
                results.append(.success(change.current.identifier))
            } catch {
                // Keep every committed identity and backup even when readback
                // fails or the caller cancels before this item's verification.
                try? await change.captureRecoveryBaseline()
                results.append(.failure(ReplacementError.verificationFailed))
            }
        }
        return results
    }

    static func commitPreparedUndos(
        _ prepared: [PreparedUndo], additionalDeletions: [PHAsset] = [],
        supplementalChanges: (@Sendable () throws -> (@Sendable () -> Void))? = nil,
        onCommitted: (@Sendable () -> Void)? = nil
    ) async throws {
        let identifiers = prepared.map { $0.expected.identifier } + additionalDeletions.map(\.localIdentifier)
        guard Set(identifiers).count == identifiers.count else { throw ReplacementError.changed }
        let exchanges = prepared.filter(\.needsExchange)
        _ = try await commitAndRecordBatch(exchanges,
            commitWhenEmpty: !additionalDeletions.isEmpty || supplementalChanges != nil,
            commit: { items in
                try await exchangeBatch(items.map {
                    ExchangeRequest(expected: $0.expected, resources: $0.change.backup.resources,
                        attributes: $0.change.backup.original, location: $0.change.backup.original.location)
                }, additionalDeletions: additionalDeletions, supplementalChanges: supplementalChanges)
            }, record: { item, state in item.change.recordCommittedUndo(state) })
        for item in prepared where !item.needsExchange { item.change.current = item.expected }
        onCommitted?()
    }

    private final class RecordedChanges: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Change] = []
        func append(_ change: Change) { lock.withLock { recorded.append(change) } }
        var values: [Change] { lock.withLock { recorded } }
    }

    private static func verifyCreatedAsset(_ expected: State, resources: [Resource]) async throws -> State {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [expected.identifier], options: nil).firstObject,
              expected.modificationDate == nil || asset.modificationDate == expected.modificationDate,
              asset.creationDate == expected.creationDate,
              asset.isFavorite == expected.favorite, asset.isHidden == expected.hidden,
              PhotoEditUndoBatch.sameLocation(asset.location, expected.location),
              Set(State.albums(asset).map(\.localIdentifier)) == expected.albumIDs else {
            throw ReplacementError.changed
        }
        let actual = PHAssetResource.assetResources(for: asset)
        for resource in resources {
            let matches = actual.filter { $0.type == resource.type && $0.originalFilename == resource.filename }
            guard matches.count == 1,
                  try await PhotoSourceFingerprint.capture(resource: matches[0]) == resource.fingerprint else {
                throw ReplacementError.changed
            }
        }
        return try State(asset)
    }

    private final class Commit: @unchecked Sendable {
        var identifiers: [String] = []
        var error: Error?
    }

    private struct ExchangeRequest: @unchecked Sendable {
        let expected: State
        let resources: [Resource]
        let attributes: State
        let location: CLLocation?
    }

    /// NSMutableArray insertion indexes describe the positions after earlier
    /// insertions. Insert before each old slot, then delete all old assets.
    static func albumInsertionIndexes(_ originalIndices: [Int]) throws -> [Int] {
        var result: [Int] = []
        for (rank, index) in originalIndices.enumerated() {
            guard index >= 0, rank == 0 || index > originalIndices[rank - 1] else {
                throw ReplacementError.unavailable
            }
            let (position, overflow) = index.addingReportingOverflow(rank)
            guard !overflow else { throw ReplacementError.unavailable }
            result.append(position)
        }
        return result
    }

    private static func exchangeBatch(
        _ items: [ExchangeRequest], additionalDeletions: [PHAsset] = [],
        beforeReplacement: PhotoLibraryReplacementConfirmation? = nil,
        supplementalChanges: (@Sendable () throws -> (@Sendable () -> Void))? = nil
    ) async throws -> [State] {
        guard !items.isEmpty || !additionalDeletions.isEmpty || supplementalChanges != nil else { return [] }
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        if !items.isEmpty { try requireFullLibraryAccess(status) }
        else if status != .authorized && status != .limited { throw ReplacementError.unavailable }
        let deletionStates = try additionalDeletions.map { try State($0) }
        let deletionIdentifiers = items.map { $0.expected.identifier } + deletionStates.map(\.identifier)
        guard Set(deletionIdentifiers).count == deletionIdentifiers.count else { throw ReplacementError.changed }
        func validateResources() throws {
            for item in items {
                try Task.checkCancellation()
                guard !item.resources.isEmpty,
                      PHAssetCreationRequest.supportsAssetResourceTypes(item.resources.map { NSNumber(value: $0.type.rawValue) })
                else { throw ReplacementError.unavailable }
                for resource in item.resources {
                    guard try PhotoSourceFingerprint.capture(at: resource.url) == resource.fingerprint else {
                        throw ReplacementError.changed
                    }
                }
            }
        }
        try validateResources()
        for state in items.map(\.expected) + deletionStates {
            guard try state.unchangedAsset(requiresFullAccess: !items.isEmpty).canPerform(.delete)
            else { throw ReplacementError.unavailable }
        }
        try Task.checkCancellation()
        // This callback also publishes the direct-content commit phase. The
        // caller decides whether a deletion explanation is necessary.
        try await beforeReplacement?()
        try Task.checkCancellation()
        try validateResources()
        let commit = Commit()
        try await PHPhotoLibrary.shared().performChanges {
            do {
                // Finish every fallible check and request lookup before any
                // resources, album insertions, content changes or deletions.
                let applySupplemental = try supplementalChanges?()
                let current = try items.map { try $0.expected.unchangedAsset() }
                let extraDeletions = try deletionStates.map {
                    try $0.unchangedAsset(requiresFullAccess: !items.isEmpty)
                }
                guard (current + extraDeletions).allSatisfy({ $0.canPerform(.delete) }) else {
                    throw ReplacementError.unavailable
                }
                let fetchOptions = PHFetchOptions(); fetchOptions.includeHiddenAssets = true
                var albums: [String: PHAssetCollection] = [:]
                for asset in current {
                    for album in State.albums(asset) { albums[album.localIdentifier] = album }
                }
                let albumChanges = try albums.values.map { album -> (PHAssetCollectionChangeRequest, [Int], IndexSet) in
                    let contents = PHAsset.fetchAssets(in: album, options: fetchOptions)
                    let members = current.enumerated().compactMap { index, asset -> (Int, Int)? in
                        let position = contents.index(of: asset)
                        return position == NSNotFound ? nil : (index, position)
                    }.sorted { $0.1 < $1.1 }
                    // State.unchangedAsset verified all expected memberships;
                    // the snapshot must expose every member of this album.
                    for (index, asset) in current.enumerated()
                        where items[index].expected.albumIDs.contains(album.localIdentifier) {
                        guard contents.index(of: asset) != NSNotFound else { throw ReplacementError.changed }
                    }
                    let positions = try albumInsertionIndexes(members.map { $0.1 })
                    guard album.canPerform(.addContent), album.canPerform(.removeContent),
                          let change = PHAssetCollectionChangeRequest(for: album, assets: contents) else {
                        throw ReplacementError.unavailable
                    }
                    return (change, members.map { $0.0 }, IndexSet(positions))
                }
                let requests = items.map { _ in PHAssetCreationRequest.forAsset() }
                let placeholders = requests.compactMap(\.placeholderForCreatedAsset)
                guard placeholders.count == items.count else { throw ReplacementError.unavailable }

                // No throwing operation follows this point. In particular a
                // later item cannot locally fail after earlier requests exist.
                for (item, request) in zip(items, requests) {
                    item.resources.forEach { $0.add(to: request) }
                    request.creationDate = item.attributes.creationDate
                    request.location = item.location
                    request.isFavorite = item.attributes.favorite
                    request.isHidden = item.attributes.hidden
                }
                for (change, indices, positions) in albumChanges {
                    change.insertAssets(indices.map { placeholders[$0] } as NSArray, at: positions)
                }
                applySupplemental?()
                let assetsToDelete = current + extraDeletions
                if !assetsToDelete.isEmpty { PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray) }
                commit.identifiers = placeholders.map(\.localIdentifier)
            } catch { commit.error = error }
        }
        if let error = commit.error { throw error }
        guard commit.identifiers.count == items.count else { throw ReplacementError.unavailable }
        return zip(items, commit.identifiers).map { item, identifier in
            var state = State(identifier: identifier, attributes: item.attributes, location: item.location)
            state.modificationDate = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                .firstObject?.modificationDate
            return state
        }
    }
}

/// Metadata-only output must retain auxiliary images and every frame. This
/// check runs before a file is published or an existing Photos asset is deleted.
enum PhotoLibraryImagePreservation {
    enum ReplacementError: LocalizedError {
        case imageDataChanged
        var errorDescription: String? { L10n.text("无法保留原始画面数据，原文件未修改。") }
    }

    /// Compare JPEG's quantization tables, frames and every encoded scan, while
    /// permitting only application metadata/comment segments to differ.
    static func jpegImageData(at url: URL) throws -> Data {
        let data = [UInt8](try Data(contentsOf: url))
        guard data.count >= 4, data[0] == 0xff, data[1] == 0xd8 else { throw ReplacementError.imageDataChanged }
        var output = Data(data.prefix(2)); var cursor = 2
        while cursor < data.count {
            guard data[cursor] == 0xff else { throw ReplacementError.imageDataChanged }
            let start = cursor
            while cursor < data.count && data[cursor] == 0xff { cursor += 1 }
            guard cursor < data.count else { throw ReplacementError.imageDataChanged }
            let marker = data[cursor]; cursor += 1
            if marker == 0xd9 { output.append(contentsOf: [0xff, marker]); return output }
            guard cursor + 2 <= data.count else { throw ReplacementError.imageDataChanged }
            let length = Int(data[cursor]) * 256 + Int(data[cursor + 1])
            guard length >= 2, cursor + length <= data.count else { throw ReplacementError.imageDataChanged }
            let end = cursor + length
            if !(0xe0...0xef).contains(marker) && marker != 0xfe { output.append(contentsOf: data[start..<end]) }
            cursor = end
            if marker == 0xda {
                let scan = cursor
                while cursor + 1 < data.count {
                    if data[cursor] != 0xff { cursor += 1; continue }
                    var next = cursor + 1
                    while next < data.count && data[next] == 0xff { next += 1 }
                    guard next < data.count else { throw ReplacementError.imageDataChanged }
                    if data[next] == 0x00 || (0xd0...0xd7).contains(data[next]) { cursor = next + 1; continue }
                    break
                }
                output.append(contentsOf: data[scan..<cursor])
            }
        }
        throw ReplacementError.imageDataChanged
    }

    static func restoreJPEGImageData(sourceURL: URL, metadataURL: URL,
                                     replacingXMPWith metadata: CGImageMetadata? = nil) throws {
        if metadata != nil { try XMPPacketReadWriteSafety.validateOriginalImage(at: sourceURL, type: .jpeg) }
        let original = try Data(contentsOf: sourceURL)
        let rewritten = try Data(contentsOf: metadataURL)
        func segments(_ data: Data) throws -> [(marker: UInt8, bytes: Data, payload: Data)] {
            let bytes = [UInt8](data)
            guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { throw ReplacementError.imageDataChanged }
            var result: [(UInt8, Data, Data)] = []; var offset = 2
            while offset + 4 <= bytes.count {
                let start = offset
                guard bytes[offset] == 0xff else { throw ReplacementError.imageDataChanged }
                while offset < bytes.count && bytes[offset] == 0xff { offset += 1 }
                guard offset < bytes.count else { throw ReplacementError.imageDataChanged }
                let marker = bytes[offset]; offset += 1
                if marker == 0xda || marker == 0xd9 {
                    result.append((marker, Data(bytes[start...]), Data())); return result
                }
                guard offset + 2 <= bytes.count else { throw ReplacementError.imageDataChanged }
                let size = Int(bytes[offset]) * 256 + Int(bytes[offset + 1])
                guard size >= 2, offset + size <= bytes.count else { throw ReplacementError.imageDataChanged }
                result.append((marker, Data(bytes[start..<(offset + size)]), Data(bytes[(offset + 2)..<(offset + size)])))
                offset += size
            }
            throw ReplacementError.imageDataChanged
        }
        let photoshopHeader = Data("Photoshop 3.0\0".utf8)
        func photoshopBlocks(_ data: Data) throws -> [(UInt16, Data)] {
            let bytes = [UInt8](data); var cursor = photoshopHeader.count
            var blocks: [(UInt16, Data)] = []
            var omittedOddPadding = false
            func hasCompleteResource(at offset: Int) -> Bool {
                guard offset >= photoshopHeader.count, offset <= bytes.count - 7,
                      bytes[offset..<(offset + 4)].elementsEqual([0x38, 0x42, 0x49, 0x4d]) else { return false }
                let nameBytes = 1 + Int(bytes[offset + 6])
                let sizeOffset = offset + 6 + nameBytes + nameBytes % 2
                guard sizeOffset <= bytes.count - 4 else { return false }
                let size = bytes[sizeOffset..<(sizeOffset + 4)].reduce(0) { ($0 << 8) | Int($1) }
                return size <= bytes.count - sizeOffset - 4
            }
            while cursor < bytes.count {
                // ImageIO may omit an odd resource's pad and align only the
                // complete APP13 segment. Its alignment byte is not metadata.
                if cursor == bytes.count - 1,
                   bytes[cursor] == 0 || (omittedOddPadding && cursor % 2 == 1 && bytes.count % 2 == 0) { break }
                let start = cursor
                guard hasCompleteResource(at: cursor) else { throw ReplacementError.imageDataChanged }
                let id = UInt16(bytes[cursor + 4]) * 256 + UInt16(bytes[cursor + 5]); cursor += 6
                let nameBytes = 1 + Int(bytes[cursor]); cursor += nameBytes + nameBytes % 2
                guard cursor + 4 <= bytes.count else { throw ReplacementError.imageDataChanged }
                let size = bytes[cursor..<(cursor + 4)].reduce(0) { ($0 << 8) | Int($1) }; cursor += 4
                guard size <= bytes.count - cursor else { throw ReplacementError.imageDataChanged }
                cursor += size
                var block = Data(bytes[start..<cursor])
                if size % 2 == 1 {
                    block.append(0)
                    if cursor < bytes.count {
                        if hasCompleteResource(at: cursor) {
                            omittedOddPadding = true
                        } else if cursor + 1 == bytes.count || hasCompleteResource(at: cursor + 1) {
                            // A declared odd-sized resource requires one pad;
                            // the format does not require that byte to be zero.
                            cursor += 1
                        } else { throw ReplacementError.imageDataChanged }
                    }
                }
                blocks.append((id, block))
            }
            return blocks
        }
        func isManaged(_ marker: UInt8, _ payload: Data) -> Bool {
            marker == 0xe1 && (payload.starts(with: Data("Exif\0\0".utf8))
                || payload.starts(with: Data("http://ns.adobe.com/xap/1.0/\0".utf8))
                || (metadata != nil && payload.starts(with: JPEGXMPPacketWriter.extendedPrefix)))
        }
        let before = try segments(original); let after = try segments(rewritten)
        let hasExtendedXMP = before.contains { $0.payload.starts(with: JPEGXMPPacketWriter.extendedPrefix) }
        guard !hasExtendedXMP || metadata != nil else { throw ReplacementError.imageDataChanged }
        var combined = Data([0xff, 0xd8])
        for segment in after where isManaged(segment.marker, segment.payload) {
            // The full edited metadata tree replaces both packet types. Never
            // combine fresh standard XMP with an unchanged, stale extension.
            if metadata != nil && !segment.payload.starts(with: Data("Exif\0\0".utf8)) { continue }
            combined.append(segment.bytes)
        }
        if let metadata { combined.append(try JPEGXMPPacketWriter.segments(metadata: metadata)) }
        var newIPTC: [(UInt16, Data)] = []
        for segment in after where segment.marker == 0xed && segment.payload.starts(with: photoshopHeader) {
            for block in try photoshopBlocks(segment.payload) where block.0 == 0x0404 || block.0 == 0x0425 {
                newIPTC.append(block)
            }
        }
        var insertedIPTC = false
        for segment in before {
            if isManaged(segment.marker, segment.payload) { continue }
            if segment.marker == 0xed && segment.payload.starts(with: photoshopHeader) {
                let retained = try photoshopBlocks(segment.payload).filter { $0.0 != 0x0404 && $0.0 != 0x0425 }
                let blocks = retained + (insertedIPTC ? [] : newIPTC); insertedIPTC = true
                if blocks.isEmpty { continue }
                var payload = photoshopHeader
                blocks.forEach { payload.append($0.1) }
                let length = payload.count + 2
                guard length <= 65535 else { throw ReplacementError.imageDataChanged }
                combined.append(contentsOf: [0xff, 0xed, UInt8(length >> 8), UInt8(length & 255)])
                combined.append(payload)
            } else { combined.append(segment.bytes) }
        }
        // With no original IPTC block there can be no written IPTC aliases to
        // clear; XMP/EXIF contain any remaining retained fields.
        try combined.write(to: metadataURL, options: .atomic)
    }

    static func auxiliaryDataEqual(_ before: NSDictionary?, _ after: NSDictionary?) -> Bool {
        guard let before else { return after == nil }
        guard let after, let left = before.mutableCopy() as? NSMutableDictionary,
              let right = after.mutableCopy() as? NSMutableDictionary else { return false }
        let key = kCGImageAuxiliaryDataInfoMetadata
        func signatures(_ value: Any?) -> [String]? {
            guard let value else { return [] }
            let object = value as CFTypeRef
            guard CFGetTypeID(object) == CGImageMetadataGetTypeID() else { return nil }
            let metadata = unsafeBitCast(object, to: CGImageMetadata.self)
            let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
            let values = tags.compactMap { PNGEmbeddedXMPPolicy.semanticSignature(of: $0) }
            guard values.count == tags.count else { return nil }
            return values.sorted()
        }
        guard let a = signatures(left[key]), let b = signatures(right[key]), a == b else { return false }
        left.removeObject(forKey: key); right.removeObject(forKey: key)
        let dataKey = kCGImageAuxiliaryDataInfoData
        if let a = left[dataKey] as? Data, let b = right[dataKey] as? Data, a != b {
            let descriptionKey = kCGImageAuxiliaryDataInfoDataDescription
            guard let description = left[descriptionKey] as? NSDictionary,
                  description == right[descriptionKey] as? NSDictionary,
                  auxiliaryPixelsEqual(a, b, description: description) else { return false }
            left.removeObject(forKey: dataKey); right.removeObject(forKey: dataKey)
        }
        return left == right
    }

    private static func auxiliaryPixelsEqual(_ left: Data, _ right: Data,
                                             description: NSDictionary) -> Bool {
        func integer(_ key: String) -> Int? {
            guard let number = description[key] as? NSNumber,
                  number.doubleValue.isFinite,
                  number.doubleValue >= 0,
                  number.doubleValue < Double(Int.max),
                  number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
            return number.intValue
        }
        guard let width = integer("Width"), width > 0,
              let height = integer("Height"), height > 0,
              let rowBytes = integer("BytesPerRow"), rowBytes > 0,
              let format = integer("PixelFormat"), format <= Int(UInt32.max),
              left.count == right.count, height <= left.count / rowBytes,
              left.count == height * rowBytes else { return false }
        let bytesPerPixel: Int
        switch OSType(format) {
        case kCVPixelFormatType_OneComponent8: bytesPerPixel = 1
        case kCVPixelFormatType_OneComponent16, kCVPixelFormatType_OneComponent16Half,
             kCVPixelFormatType_DisparityFloat16, kCVPixelFormatType_DepthFloat16: bytesPerPixel = 2
        case kCVPixelFormatType_OneComponent32Float, kCVPixelFormatType_DisparityFloat32,
             kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_32BGRA,
             kCVPixelFormatType_32RGBA: bytesPerPixel = 4
        case kCVPixelFormatType_64RGBAHalf: bytesPerPixel = 8
        default: return false
        }
        guard width <= rowBytes / bytesPerPixel else { return false }
        let pixelBytes = width * bytesPerPixel
        // ImageIO can leave row-alignment padding uninitialized on iOS.
        // Compare every image sample; padding is outside the declared width.
        // Encoded HEIF payloads and all auxiliary metadata are verified separately.
        for row in 0..<height {
            let start = row * rowBytes
            guard left[start..<(start + pixelBytes)].elementsEqual(right[start..<(start + pixelBytes)]) else {
                return false
            }
        }
        return true
    }

    static func isHEIF(_ source: CGImageSource) -> Bool {
        guard let name = CGImageSourceGetType(source), let type = UTType(name as String) else { return false }
        return type.conforms(to: .heic) || type.conforms(to: .heif)
    }

    static func verify(sourceURL: URL, outputURL: URL) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let output = CGImageSourceCreateWithURL(outputURL as CFURL, nil),
              CGImageSourceGetType(source) == CGImageSourceGetType(output),
              CGImageSourceGetCount(source) == CGImageSourceGetCount(output),
              CGImageSourceGetPrimaryImageIndex(source) == CGImageSourceGetPrimaryImageIndex(output) else {
            throw PhotoLibraryAssetReplacement.ReplacementError.unavailable
        }
        // ImageIO can change HDR JPEG's reported UTI to public.heic after
        // reading its frames. Select the container verifier from file bytes.
        let originalData = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        if JPEGMultiPicturePreservation.isJPEG(originalData) {
            guard try JPEGMultiPicturePreservation.imagePayloads(originalData)
                == JPEGMultiPicturePreservation.imagePayloads(Data(contentsOf: outputURL)) else {
                throw ReplacementError.imageDataChanged
            }
        } else if isHEIF(source) {
            guard try ExifNumericPreservation.heifImagePayloads(at: sourceURL)
                == ExifNumericPreservation.heifImagePayloads(at: outputURL) else {
                throw ReplacementError.imageDataChanged
            }
            try ExifNumericPreservation.verifyHEIFImageConfiguration(
                source: originalData, output: Data(contentsOf: outputURL, options: .mappedIfSafe))
        } else if originalData.starts(with: [0x89, 0x50, 0x4e, 0x47]) {
            guard try PNGEmbeddedXMPPolicy.protectedImageData(at: sourceURL)
                == PNGEmbeddedXMPPolicy.protectedImageData(at: outputURL) else {
                throw ReplacementError.imageDataChanged
            }
        }
        for index in 0..<CGImageSourceGetCount(source) {
            guard let before = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as NSDictionary?,
                  let after = CGImageSourceCopyPropertiesAtIndex(output, index, nil) as NSDictionary? else {
                throw PhotoLibraryAssetReplacement.ReplacementError.unavailable
            }
            for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth,
                        kCGImagePropertyColorModel, kCGImagePropertyOrientation, kCGImagePropertyHasAlpha,
                        kCGImagePropertyMakerAppleDictionary] {
                guard (before[key] as? NSObject) == (after[key] as? NSObject) else {
                    throw PhotoLibraryAssetReplacement.ReplacementError.unavailable
                }
            }
            // Camera MakerNotes are outside the four editable fields. Their
            // decoded information must survive a metadata-only operation too.
            for key in before.allKeys.compactMap({ $0 as? String })
                where key.hasPrefix("{Maker") || key == "{PictureStyle}" || key == "{ExifAux}" {
                guard (before[key] as? NSObject) == (after[key] as? NSObject) else {
                    throw PhotoLibraryAssetReplacement.ReplacementError.unavailable
                }
            }
            for kind in PhotoLibraryAuxiliaryDataPolicy.protectedAuxiliaryDataTypes {
                let before = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind) as NSDictionary?
                let after = CGImageSourceCopyAuxiliaryDataInfoAtIndex(output, index, kind) as NSDictionary?
                guard auxiliaryDataEqual(before, after) else { throw PhotoLibraryAssetReplacement.ReplacementError.unavailable }
            }
        }
    }
}

/// Adobe XMP Part 3: ISO MPEG-4 stores its XMP packet in a top-level UUID box.
/// Only a staged output is edited. Media offsets and encoded tracks never move.
enum VideoXMPBox {
    private static let identifier = Data([0xbe,0x7a,0xcf,0xcb,0x97,0xa9,0x42,0xe8,
                                         0x9c,0x71,0x99,0x94,0x91,0xe3,0xaf,0xac])
    enum Error: LocalizedError {
        case invalid
        var errorDescription: String? { L10n.text("无法保留视频信息，原视频未修改。") }
    }
    private struct Box { let offset: UInt64; let size: UInt64; let header: UInt64; let kind: Data; let openEnded: Bool }
    private static func boxes(_ file: FileHandle) throws -> [Box] {
        let length = try file.seekToEnd(); var offset: UInt64 = 0; var boxes: [Box] = []
        while offset < length {
            guard boxes.count < 100_000, length - offset >= 8 else { throw Error.invalid }
            try file.seek(toOffset: offset)
            guard let head = try file.read(upToCount: 8), head.count == 8 else { throw Error.invalid }
            let shortSize = head.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var size = shortSize; var header: UInt64 = 8
            if size == 1 {
                guard let extended = try file.read(upToCount: 8), extended.count == 8 else { throw Error.invalid }
                size = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }; header = 16
            } else if size == 0 { size = length - offset }
            guard size >= header, size <= length - offset else { throw Error.invalid }
            boxes.append(Box(offset: offset, size: size, header: header, kind: head.suffix(4), openEnded: shortSize == 0))
            offset += size
        }
        return boxes
    }
    static func read(at url: URL) throws -> Data? {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var packet: Data?
        for box in try boxes(file) where box.kind == Data("uuid".utf8) && box.size >= box.header + 16 {
            try file.seek(toOffset: box.offset + box.header)
            guard try file.read(upToCount: 16) == identifier else { continue }
            let size = box.size - box.header - 16
            guard packet == nil, size > 0, size <= 32 * 1024 * 1024,
                  let data = try file.read(upToCount: Int(size)), data.count == Int(size),
                  CGImageMetadataCreateFromXMPData(data as CFData) != nil else { throw Error.invalid }
            packet = data
        }
        return packet
    }
    static func install(_ packet: Data?, at url: URL) throws {
        if let packet {
            guard packet.count <= 32 * 1024 * 1024,
                  CGImageMetadataCreateFromXMPData(packet as CFData) != nil else { throw Error.invalid }
        }
        let file = try FileHandle(forUpdating: url); defer { try? file.close() }
        let existing = try boxes(file)
        func sizeBytes(_ size: UInt32) -> Data {
            Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
        }
        for box in existing {
            if box.openEnded {
                guard box.size <= UInt32.max else { throw Error.invalid }
                try file.seek(toOffset: box.offset); try file.write(contentsOf: sizeBytes(UInt32(box.size)))
            }
            if box.kind == Data("uuid".utf8), box.size >= box.header + 16 {
                try file.seek(toOffset: box.offset + box.header)
                if try file.read(upToCount: 16) == identifier {
                    try file.seek(toOffset: box.offset + 4); try file.write(contentsOf: Data("free".utf8))
                    try file.seek(toOffset: box.offset + box.header)
                    var remaining = box.size - box.header
                    while remaining > 0 {
                        let count = Int(min(remaining, 1_048_576))
                        try file.write(contentsOf: Data(count: count)); remaining -= UInt64(count)
                    }
                }
            }
        }
        if let packet {
            try file.seekToEnd()
            try file.write(contentsOf: sizeBytes(UInt32(packet.count + 24)) + Data("uuid".utf8) + identifier + packet)
        }
        try file.synchronize()
        guard try read(at: url) == packet else { throw Error.invalid }
    }
}


/// ImageIO may approximate native EXIF fractions when writing a new metadata
/// tree. Restore only unedited rational fields, in place, inside the output's
/// existing EXIF allocation. No image, container offset, or other tag is changed.
enum ExifNumericPreservation {
    enum Failure: LocalizedError {
        case invalidContainer, incompatibleMetadata
        var errorDescription: String? { L10n.text("无法保留其他信息，原文件未修改。") }
    }
    enum GPSChanges { case matchedLocation, all, none }
    struct Field {
        let type: Int
        let words: [UInt32]
        let range: Range<Int>
        let littleEndian: Bool
    }

    static func restore(sourceURL: URL, outputURL: URL, gpsChanges: GPSChanges,
                        nativeJPEGFieldsWillBePreserved: Bool = false) throws {
        let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        let sourceRanges = try exifRanges(source)
        guard !sourceRanges.isEmpty else { return }
        var output = try Data(contentsOf: outputURL)
        let rebuildsNativeGPS: Bool
        switch gpsChanges { case .matchedLocation: rebuildsNativeGPS = false; case .all, .none: rebuildsNativeGPS = true }
        if nativeJPEGFieldsWillBePreserved, source.starts(with: [0xff, 0xd8]),
           sourceRanges.count > 1 || rebuildsNativeGPS {
            // A byte-preserving no-op needs no patches. For an edit, the native
            // JPEG merger restores retained GPS fractions separately for each
            // original EXIF block before sealing its own checksum. Flattening
            // their fractions into one ImageIO donor would lose information.
            let outputRanges = try exifRanges(output)
            guard source == output || outputRanges.count == 1 else {
                throw Failure.incompatibleMetadata
            }
            return
        }
        try restore(source: source, output: &output, gpsChanges: gpsChanges,
            restoringGPSOnly: nativeJPEGFieldsWillBePreserved && source.starts(with: [0xff, 0xd8]))
        try output.write(to: outputURL, options: .atomic)
    }

    static func restore(source: Data, output: inout Data, gpsChanges: GPSChanges,
                        restoringGPSOnly: Bool = false) throws {
        let beforeRanges = try exifRanges(source)
        if beforeRanges.isEmpty { return }
        let afterRanges = try exifRanges(output)
        guard beforeRanges.count == 1, afterRanges.count == 1 else {
            throw Failure.incompatibleMetadata
        }
        try restoreFields(source: source, sourceRange: beforeRanges[0], output: &output,
            outputRange: afterRanges[0], gpsChanges: gpsChanges, restoringGPSOnly: restoringGPSOnly)
    }

    static func restoreTIFFGPS(source: Data, output: inout Data, gpsChanges: GPSChanges) throws {
        try restoreFields(source: source, sourceRange: 0..<source.count, output: &output,
            outputRange: 0..<output.count, gpsChanges: gpsChanges, restoringGPSOnly: true)
    }

    private static func restoreFields(source: Data, sourceRange: Range<Int>, output: inout Data,
                                      outputRange: Range<Int>, gpsChanges: GPSChanges,
                                      restoringGPSOnly: Bool) throws {
        let before = try rationalFields(source, range: sourceRange, gpsOnly: restoringGPSOnly)
        let after = try rationalFields(output, range: outputRange, gpsOnly: restoringGPSOnly)
        var changes: [(Range<Int>, [UInt8])] = []
        for (key, value) in before {
            // The subsequent JPEG native-EXIF merge retains all non-GPS fields
            // directly from the source, including vendor tags ImageIO omits.
            if restoringGPSOnly, !key.hasPrefix("0/gps/") { continue }
            if key.hasPrefix("0/gps/") {
                switch gpsChanges {
                case .all: continue
                case .matchedLocation:
                    // Latitude, longitude, altitude and horizontal accuracy.
                    if ["0/gps/2", "0/gps/4", "0/gps/6", "0/gps/31"].contains(key) { continue }
                case .none: break
                }
            }
            guard let target = after[key], target.type == value.type,
                  target.words.count == value.words.count else {
                throw Failure.incompatibleMetadata
            }
            guard target.words != value.words else { continue }
            var bytes: [UInt8] = []
            for word in value.words {
                for shift in (target.littleEndian ? [0, 8, 16, 24] : [24, 16, 8, 0]) {
                    bytes.append(UInt8(truncatingIfNeeded: word >> shift))
                }
            }
            changes.append((target.range, bytes))
        }
        // Validate every patch before mutating even the temporary output.
        let sorted = changes.sorted { $0.0.lowerBound < $1.0.lowerBound }
        for index in sorted.indices {
            let (range, bytes) = sorted[index]
            guard range.count == bytes.count,
                  index == 0 || sorted[index - 1].0.upperBound <= range.lowerBound else {
                throw Failure.invalidContainer
            }
        }
        for (range, bytes) in sorted { output.replaceSubrange(range, with: bytes) }
    }

    private static func number(_ data: Data, at offset: Int, size: Int,
                               limit: Int, little: Bool = false) throws -> UInt64 {
        guard size >= 0, size <= 8, offset >= 0, limit <= data.count,
              offset <= limit, size <= limit - offset else { throw Failure.invalidContainer }
        var result: UInt64 = 0
        for index in 0..<size {
            let position = little ? offset + size - index - 1 : offset + index
            result = (result << 8) | UInt64(data[position])
        }
        return result
    }

    private static func rationalFields(_ data: Data, range: Range<Int>,
                                       gpsOnly: Bool = false) throws -> [String: Field] {
        let base = range.lowerBound
        guard range.count >= 8 else { throw Failure.invalidContainer }
        let order = Array(data[base..<(base + 2)])
        guard order == [0x49, 0x49] || order == [0x4d, 0x4d] else { throw Failure.invalidContainer }
        let little = order[0] == 0x49
        func read(_ offset: Int, _ size: Int) throws -> Int {
            Int(try number(data, at: offset, size: size, limit: range.upperBound, little: little))
        }
        guard try read(base + 2, 2) == 42 else { throw Failure.invalidContainer }
        var fields: [String: Field] = [:]
        var visited = Set<Int>()
        var tables: [Range<Int>] = [base..<(base + 8)]
        func directory(_ relative: Int, _ path: String, _ depth: Int) throws {
            guard relative != 0 else { return }
            guard relative >= 8, relative < range.count, depth < 8,
                  visited.count < 32, visited.insert(relative).inserted else { throw Failure.invalidContainer }
            let start = base + relative
            let count = try read(start, 2)
            guard count <= 4096, count * 12 + 6 <= range.upperBound - start else { throw Failure.invalidContainer }
            tables.append(start..<(start + count * 12 + 6))
            for index in 0..<count {
                let entry = start + 2 + index * 12
                let tag = try read(entry, 2), type = try read(entry + 2, 2)
                let count = try read(entry + 4, 4)
                let key = path + "/" + String(tag)
                // Native JPEG preservation retains non-GPS entries and their raw
                // allocations separately. Do not impose this patcher's array
                // bound on camera fields it will never read or rewrite.
                if (type == 5 || type == 10),
                   !gpsOnly || path == "0/gps" || path.hasPrefix("0/gps/") {
                    guard count > 0, count <= 256 else { throw Failure.invalidContainer }
                    let offset = try read(entry + 8, 4)
                    guard offset >= 8, offset <= range.count, count * 8 <= range.count - offset,
                          fields[key] == nil else { throw Failure.invalidContainer }
                    let values = (base + offset)..<(base + offset + count * 8)
                    var words: [UInt32] = []
                    for index in 0..<(count * 2) { words.append(UInt32(try read(values.lowerBound + index * 4, 4))) }
                    fields[key] = Field(type: type, words: words, range: values, littleEndian: little)
                }
                if [0x8769, 0x8825, 0xa005].contains(tag), type == 4, count == 1 {
                    let child = tag == 0x8769 ? "exif" : tag == 0x8825 ? "gps" : "interop"
                    try directory(read(entry + 8, 4), path + "/" + child, depth + 1)
                }
            }
            let next = try read(start + 2 + count * 12, 4)
            if next != 0 { try directory(next, path + "/next", depth + 1) }
        }
        try directory(read(base + 4, 4), "0", 0)
        for value in fields.values {
            guard !tables.contains(where: { $0.overlaps(value.range) }) else { throw Failure.invalidContainer }
        }
        return fields
    }

    private struct Box { let type: String; let body: Range<Int> }
    private static func boxes(_ data: Data, in range: Range<Int>) throws -> [Box] {
        var result: [Box] = [], cursor = range.lowerBound
        while cursor < range.upperBound {
            let shortSize = try number(data, at: cursor, size: 4, limit: range.upperBound)
            guard range.upperBound - cursor >= 8 else { throw Failure.invalidContainer }
            let type = String(decoding: data[(cursor + 4)..<(cursor + 8)], as: UTF8.self)
            let header = shortSize == 1 ? 16 : 8
            let size = shortSize == 1 ? try number(data, at: cursor + 8, size: 8, limit: range.upperBound)
                : shortSize == 0 ? UInt64(range.upperBound - cursor) : shortSize
            guard size >= header, size <= range.upperBound - cursor, result.count < 100_000 else { throw Failure.invalidContainer }
            result.append(Box(type: type, body: (cursor + header)..<(cursor + Int(size))))
            cursor += Int(size)
        }
        return result
    }

    static func exifRanges(_ data: Data) throws -> [Range<Int>] {
        guard data.count >= 4 else { throw Failure.invalidContainer }
        if data[0] == 0xff, data[1] == 0xd8 {
            var cursor = 2, found: [Range<Int>] = []
            while cursor < data.count {
                guard data[cursor] == 0xff else { throw Failure.invalidContainer }
                while cursor < data.count, data[cursor] == 0xff { cursor += 1 }
                guard cursor < data.count else { throw Failure.invalidContainer }
                let marker = data[cursor]; cursor += 1
                if marker == 0xda || marker == 0xd9 { break }
                if marker == 1 || (0xd0...0xd7).contains(marker) { continue }
                let length = Int(try number(data, at: cursor, size: 2, limit: data.count))
                guard length >= 2, length <= data.count - cursor else { throw Failure.invalidContainer }
                if marker == 0xe1, length >= 8,
                   data[(cursor + 2)..<(cursor + 8)].elementsEqual(Data("Exif\0\0".utf8)) {
                    found.append((cursor + 8)..<(cursor + length))
                }
                cursor += length
            }
            return found
        }
        // PNG/TIFF use their existing lossless property/XMP paths.
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47]) || data.starts(with: [0x49, 0x49])
            || data.starts(with: [0x4d, 0x4d]) { return [] }
        return try heifItemRanges(data, types: ["Exif"]).map { range in
            guard range.count >= 12 else { throw Failure.invalidContainer }
            let relative = try number(data, at: range.lowerBound, size: 4, limit: range.upperBound)
            guard relative <= range.count - 12 else { throw Failure.invalidContainer }
            return (range.lowerBound + 4 + Int(relative))..<range.upperBound
        }
    }

    static func heifImagePayloads(at url: URL) throws -> [Data] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let ranges = try heifItemRanges(data, types: ["hvc1"])
        guard !ranges.isEmpty else { throw Failure.invalidContainer }
        return ranges.map { data.subdata(in: $0) }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// HEVC samples do not carry every decoding or HDR colour parameter.
    /// Compare image properties and their associations without depending on
    /// property indices, item IDs, or box offsets that a metadata writer moves.
    static func verifyHEIFImageConfiguration(source: Data, output: Data) throws {
        guard try heifImageConfiguration(source) == heifImageConfiguration(output) else {
            throw Failure.incompatibleMetadata
        }
    }

    private static func heifImageConfiguration(_ data: Data) throws -> [Data] {
        let top = try boxes(data, in: 0..<data.count)
        guard let meta = top.first(where: { $0.type == "meta" }), meta.body.count >= 4 else {
            throw Failure.invalidContainer
        }
        let children = try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
        func one(_ type: String, in candidates: [Box]) throws -> Box {
            let matches = candidates.filter { $0.type == type }
            guard matches.count == 1 else { throw Failure.invalidContainer }
            return matches[0]
        }
        let info = try one("iinf", in: children)
        let version = try number(data, at: info.body.lowerBound, size: 1, limit: info.body.upperBound)
        let infoHeader = version == 0 ? 6 : 8
        guard info.body.count >= infoHeader else { throw Failure.invalidContainer }
        let entries = try boxes(data, in: (info.body.lowerBound + infoHeader)..<info.body.upperBound)
        // ISO gain maps use a tmap derived item linking the base image and
        // gain-map image. Its payload contains tone-mapping parameters.
        let imageTypes: Set<String> = ["hvc1", "jpeg", "grid", "iden", "iovl", "tmap"]
        var imageKinds: [UInt64: String] = [:]
        for entry in entries where entry.type == "infe" {
            let v = try number(data, at: entry.body.lowerBound, size: 1, limit: entry.body.upperBound)
            guard v == 2 || v == 3 else { throw Failure.invalidContainer }
            let idSize = v == 2 ? 2 : 4
            let id = try number(data, at: entry.body.lowerBound + 4, size: idSize, limit: entry.body.upperBound)
            let offset = entry.body.lowerBound + 4 + idSize + 2
            guard offset <= entry.body.upperBound - 4 else { throw Failure.invalidContainer }
            let kind = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            if imageTypes.contains(kind) {
                guard imageKinds.updateValue(kind, forKey: id) == nil else { throw Failure.invalidContainer }
            }
        }
        guard !imageKinds.isEmpty else { throw Failure.invalidContainer }
        let extents = try heifItemExtents(data, types: imageTypes)
        var payloads: [UInt64: Data] = [:]
        for extent in extents {
            guard payloads[extent.id] == nil else { throw Failure.invalidContainer }
            let payload = data.subdata(in: extent.range)
            payloads[extent.id] = Data(SHA256.hash(data: payload))
        }
        guard payloads.count == imageKinds.count else { throw Failure.invalidContainer }
        let propertyContainer = try one("iprp", in: children)
        let propertyChildren = try boxes(data, in: propertyContainer.body)
        let properties = try boxes(data, in: one("ipco", in: propertyChildren).body)
        let protectedTypes: Set<String> = ["hvcC", "colr", "pixi", "ispe", "clap", "irot", "imir", "auxC"]
        var associated: [UInt64: [Data]] = [:]
        for association in propertyChildren where association.type == "ipma" {
            var cursor = association.body.lowerBound
            func take(_ count: Int) throws -> UInt64 {
                let value = try number(data, at: cursor, size: count, limit: association.body.upperBound)
                cursor += count; return value
            }
            let v = try take(1), flags = try take(3), count = try take(4)
            guard v <= 1, flags & ~UInt64(1) == 0, count <= 100_000 else { throw Failure.invalidContainer }
            for _ in 0..<count {
                let id = try take(v == 0 ? 2 : 4), propertyCount = try take(1)
                for _ in 0..<propertyCount {
                    let value = try take(flags & 1 == 0 ? 1 : 2)
                    let index = Int(value & (flags & 1 == 0 ? 0x7f : 0x7fff))
                    if index == 0 { continue }
                    guard index <= properties.count else { throw Failure.invalidContainer }
                    let property = properties[index - 1]
                    if imageKinds[id] != nil, protectedTypes.contains(property.type) {
                        associated[id, default: []].append(Data(property.type.utf8) + data.subdata(in: property.body))
                    }
                }
            }
            guard cursor == association.body.upperBound else { throw Failure.invalidContainer }
        }
        struct Reference { let kind: String; let targets: [UInt64] }
        var references: [UInt64: [Reference]] = [:]
        for referenceContainer in children where referenceContainer.type == "iref" {
            let v = try number(data, at: referenceContainer.body.lowerBound, size: 1, limit: referenceContainer.body.upperBound)
            guard v <= 1, referenceContainer.body.count >= 4 else { throw Failure.invalidContainer }
            let referenceBoxes = try boxes(data, in: (referenceContainer.body.lowerBound + 4)..<referenceContainer.body.upperBound)
            for reference in referenceBoxes where ["dimg", "auxl", "thmb"].contains(reference.type) {
                var cursor = reference.body.lowerBound
                func take(_ count: Int) throws -> UInt64 {
                    let value = try number(data, at: cursor, size: count, limit: reference.body.upperBound)
                    cursor += count; return value
                }
                let id = try take(v == 0 ? 2 : 4), count = try take(2)
                var targets: [UInt64] = []
                for _ in 0..<count { targets.append(try take(v == 0 ? 2 : 4)) }
                guard cursor == reference.body.upperBound, imageKinds[id] != nil,
                      targets.allSatisfy({ imageKinds[$0] != nil }) else { throw Failure.invalidContainer }
                references[id, default: []].append(Reference(kind: reference.type, targets: targets))
            }
        }
        func packed(_ parts: [Data]) -> Data {
            var result = Data()
            for part in parts {
                var count = UInt64(part.count).bigEndian
                withUnsafeBytes(of: &count) { result.append(contentsOf: $0) }
                result.append(part)
            }
            return result
        }
        var signatures: [UInt64: Data] = [:], active = Set<UInt64>()
        func signature(_ id: UInt64, depth: Int) throws -> Data {
            if let cached = signatures[id] { return cached }
            guard depth <= 64, let kind = imageKinds[id], let payload = payloads[id],
                  active.insert(id).inserted else { throw Failure.invalidContainer }
            defer { active.remove(id) }
            // ImageIO omits an explicit zero rotation on gain-map images.
            // Only that exact no-op equals an absent irot property.
            var propertyValues = (associated[id] ?? []).filter {
                $0 != Data("irot".utf8) + Data([0])
            }
            let colorPrefix = Data("colr".utf8)
            // Canon/Sony grid files can define colour on every coded tile.
            // ImageIO repeats that same colr on the grid without changing its
            // interpretation. Accept only this observed, unanimous inheritance;
            // an explicit grid colour or a changed tile colour stays protected.
            if kind == "grid", !propertyValues.contains(where: { $0.starts(with: colorPrefix) }) {
                let tileLinks = (references[id] ?? []).filter { $0.kind == "dimg" }
                if tileLinks.count == 1, !tileLinks[0].targets.isEmpty,
                   tileLinks[0].targets.allSatisfy({ imageKinds[$0] == "hvc1" }) {
                    let tileColors = tileLinks[0].targets.map { tileID in
                        (associated[tileID] ?? []).filter { $0.starts(with: colorPrefix) }
                    }
                    if let common = tileColors.first, common.count == 1,
                       tileColors.allSatisfy({ $0 == common }) {
                        propertyValues.append(common[0])
                    }
                }
            }
            propertyValues.sort { $0.lexicographicallyPrecedes($1) }
            if kind == "hvc1" {
                guard propertyValues.filter({ $0.starts(with: Data("hvcC".utf8)) }).count == 1 else {
                    throw Failure.invalidContainer
                }
            }
            // dimg order defines tile placement; keep each target in order.
            let links = try (references[id] ?? []).map { reference in
                try packed([Data(reference.kind.utf8)] + reference.targets.map { try signature($0, depth: depth + 1) })
            }.sorted { $0.lexicographicallyPrecedes($1) }
            let result = Data(SHA256.hash(data: packed([Data(kind.utf8), payload,
                packed(propertyValues), packed(links)])))
            signatures[id] = result; return result
        }
        let primary = try one("pitm", in: children)
        let primaryVersion = try number(data, at: primary.body.lowerBound, size: 1, limit: primary.body.upperBound)
        guard primaryVersion <= 1 else { throw Failure.invalidContainer }
        let primaryID = try number(data, at: primary.body.lowerBound + 4,
            size: primaryVersion == 0 ? 2 : 4, limit: primary.body.upperBound)
        let primarySignature = try signature(primaryID, depth: 0)
        let allSignatures = try imageKinds.keys.map { try signature($0, depth: 0) }
            .sorted { $0.lexicographicallyPrecedes($1) }
        return [primarySignature] + allSignatures
    }

    private static func heifItemRanges(_ data: Data, types: Set<String>) throws -> [Range<Int>] {
        try heifItemExtents(data, types: types).map(\.range)
    }

    private struct HEIFItemExtent { let id: UInt64; let range: Range<Int> }
    private static func heifItemExtents(_ data: Data, types: Set<String>) throws -> [HEIFItemExtent] {
        let top = try boxes(data, in: 0..<data.count)
        guard top.contains(where: { $0.type == "ftyp" }) else { throw Failure.invalidContainer }
        guard let meta = top.first(where: { $0.type == "meta" }), meta.body.count >= 4 else { return [] }
        let children = try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
        guard let info = children.first(where: { $0.type == "iinf" }) else { return [] }
        let infoVersion = try number(data, at: info.body.lowerBound, size: 1, limit: info.body.upperBound)
        let infoHeader = infoVersion == 0 ? 6 : 8
        guard info.body.count >= infoHeader else { throw Failure.invalidContainer }
        let entries = try boxes(data, in: (info.body.lowerBound + infoHeader)..<info.body.upperBound)
        var ids = Set<UInt64>()
        for entry in entries where entry.type == "infe" {
            let version = try number(data, at: entry.body.lowerBound, size: 1, limit: entry.body.upperBound)
            guard version == 2 || version == 3 else { continue }
            let idSize = version == 2 ? 2 : 4
            let id = try number(data, at: entry.body.lowerBound + 4, size: idSize, limit: entry.body.upperBound)
            let typeOffset = entry.body.lowerBound + 4 + idSize + 2
            guard typeOffset <= entry.body.upperBound - 4 else { throw Failure.invalidContainer }
            if types.contains(String(decoding: data[typeOffset..<(typeOffset + 4)], as: UTF8.self)) { ids.insert(id) }
        }
        if ids.isEmpty { return [] }
        guard let location = children.first(where: { $0.type == "iloc" }) else { throw Failure.invalidContainer }
        var cursor = location.body.lowerBound
        func take(_ size: Int) throws -> UInt64 {
            let value = try number(data, at: cursor, size: size, limit: location.body.upperBound)
            cursor += size; return value
        }
        let version = try take(1); _ = try take(3)
        guard version <= 2 else { throw Failure.invalidContainer }
        let sizes = try take(1), moreSizes = try take(1)
        let offsetSize = Int(sizes >> 4), lengthSize = Int(sizes & 15)
        let baseSize = Int(moreSizes >> 4), indexSize = version == 0 ? 0 : Int(moreSizes & 15)
        guard [offsetSize, lengthSize, baseSize, indexSize].allSatisfy({ [0, 4, 8].contains($0) }) else { throw Failure.invalidContainer }
        let count = try take(version == 2 ? 4 : 2)
        guard count <= 100_000 else { throw Failure.invalidContainer }
        var found: [HEIFItemExtent] = []
        var totalExtents: UInt64 = 0
        for _ in 0..<count {
            let id = try take(version == 2 ? 4 : 2)
            let method = version == 0 ? 0 : try take(2) & 15
            let reference = try take(2), base = try take(baseSize), extentCount = try take(2)
            totalExtents += extentCount
            guard totalExtents <= 100_000 else { throw Failure.invalidContainer }
            for _ in 0..<extentCount {
                if version != 0, indexSize != 0 { _ = try take(indexSize) }
                let offset = try take(offsetSize), length = try take(lengthSize)
                guard ids.contains(id) else { continue }
                guard reference == 0, extentCount == 1, method <= 1,
                      base <= data.count, offset <= UInt64(data.count) - base else { throw Failure.invalidContainer }
                let payloads = method == 0 ? top.filter { $0.type == "mdat" }.map(\.body)
                    : children.filter { $0.type == "idat" }.map(\.body)
                guard method == 0 || payloads.count == 1 else { throw Failure.invalidContainer }
                let origin = method == 0 ? 0 : payloads[0].lowerBound
                guard base + offset <= data.count - origin else { throw Failure.invalidContainer }
                let start = origin + Int(base + offset)
                guard length > 0, length <= data.count - start,
                      payloads.contains(where: { $0.lowerBound <= start && start + Int(length) <= $0.upperBound }) else { throw Failure.invalidContainer }
                found.append(HEIFItemExtent(id: id, range: start..<(start + Int(length))))
            }
        }
        guard found.count == ids.count else { throw Failure.invalidContainer }
        return found
    }
}

/// ImageIO can copy the source JPEG's old XMP APP1 after its new packet. Some
/// readers then choose the old packet and hide freshly written contact fields.
/// Remove only byte-identical stale source packets when a distinct new packet
/// exists; retain all other JPEG segments. The caller validates every field.
/// Serialize one complete edited XMP tree, including large opaque camera
/// properties. Extended packets are rebuilt together with their standard GUID
/// reference; old packets never survive alongside edited managed fields.
enum JPEGXMPPacketWriter {
    static let standardPrefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    static let extendedPrefix = Data("http://ns.adobe.com/xmp/extension/\0".utf8)

    static func segments(metadata: CGImageMetadata) throws -> Data {
        guard let edited = CGImageMetadataCreateMutableCopy(metadata) else {
            throw PhotoLibraryImagePreservation.ReplacementError.imageDataChanged
        }
        CGImageMetadataRemoveTagWithPath(edited, nil, "xmpNote:HasExtendedXMP" as CFString)
        guard let value = CGImageMetadataCreateXMPData(edited, nil) else {
            throw PhotoLibraryImagePreservation.ReplacementError.imageDataChanged
        }
        return try segments(xmp: value as Data)
    }

    static func segments(xmp: Data) throws -> Data {
        let capacity = 65533
        func segment(_ payload: Data) -> Data {
            let length = payload.count + 2
            return Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]) + payload
        }
        guard xmp.count <= Int(UInt32.max) else {
            throw PhotoLibraryImagePreservation.ReplacementError.imageDataChanged
        }
        if xmp.count <= capacity - standardPrefix.count { return segment(standardPrefix + xmp) }
        // Extended XMP uses the RDF serialization without xpacket wrappers.
        guard let text = String(data: xmp, encoding: .utf8) else {
            throw PhotoLibraryImagePreservation.ReplacementError.imageDataChanged
        }
        let extended = Data(text
            .replacingOccurrences(of: #"^\s*<\?xpacket\b[^?]*\?>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<\?xpacket\b[^?]*\?>\s*$"#, with: "", options: .regularExpression)
            .utf8)
        let guid = Insecure.MD5.hash(data: extended).map { String(format: "%02X", $0) }.joined()
        let reference = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:xmpNote=\"http://ns.adobe.com/xmp/note/\" xmpNote:HasExtendedXMP=\"\(guid)\"/></rdf:RDF></x:xmpmeta>"
        var output = segment(standardPrefix + Data(reference.utf8))
        func bigEndian(_ number: Int) -> Data {
            Data((0..<4).map { UInt8(truncatingIfNeeded: number >> (24 - 8 * $0)) })
        }
        let chunkSize = capacity - extendedPrefix.count - 40
        for start in stride(from: 0, to: extended.count, by: chunkSize) {
            let chunk = extended.subdata(in: start..<min(start + chunkSize, extended.count))
            output.append(segment(extendedPrefix + Data(guid.utf8) + bigEndian(extended.count) + bigEndian(start) + chunk))
        }
        return output
    }
}

enum JPEGExtendedXMPPacketReader {
    // Exact prefix/layout used by current JPEGXMPPacketWriter.
    static let extendedPrefix = JPEGXMPPacketWriter.extendedPrefix
    static let maximumPacketBytes = 16 * 1024 * 1024
    static let maximumAPP1PayloadBytes = 65_533
    static let maximumFragments = 100_000

    enum Failure: Error {
        case invalidGUID, missingReference, missingFragments, malformedHeader
        case tooLarge, inconsistentLength, multipleGUIDs, referenceMismatch
        case invalidRange, emptyFragment, duplicateOffset, gap, overlap, incomplete, hashMismatch
    }
    private struct Fragment { let offset: Int; let bytes: Data }

    private static func normalizedGUID(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 32,
              bytes.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw Failure.invalidGUID
        }
        return String(decoding: bytes.map { (97...102).contains($0) ? $0 - 32 : $0 }, as: UTF8.self)
    }

    /// nil means no extension and no reference. A reference without fragments,
    /// or any extension without its standard packet's reference, is rejected.
    static func reassemble(app1Payloads: [Data], referencedGUID: String?) throws -> Data? {
        let expectedGUID = try referencedGUID.map { try normalizedGUID(Array($0.utf8)) }
        var fragments: [Fragment] = []
        var declaredTotal: Int?, observedGUID: String?
        var retainedFragmentBytes = 0
        let prefixCount = extendedPrefix.count
        let headerCount = prefixCount + 32 + 4 + 4
        for payload in app1Payloads where payload.starts(with: extendedPrefix) {
            guard expectedGUID != nil else { throw Failure.missingReference }
            guard payload.count <= maximumAPP1PayloadBytes, fragments.count < maximumFragments else {
                throw Failure.tooLarge
            }
            guard payload.count >= headerCount else { throw Failure.malformedHeader }
            // Data may be a non-zero-index slice. A bounded APP1 byte array
            // gives the following fixed-width accesses a reliable zero index.
            let bytes = Array(payload)
            let guid = try normalizedGUID(Array(bytes[prefixCount..<prefixCount+32]))
            if let observedGUID, observedGUID != guid { throw Failure.multipleGUIDs }
            observedGUID = guid
            guard guid == expectedGUID else { throw Failure.referenceMismatch }
            func uint32(_ start: Int) -> UInt64 {
                bytes[start..<start+4].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            let total = uint32(prefixCount+32), offset = uint32(prefixCount+36)
            let count = UInt64(bytes.count-headerCount)
            guard total > 0, total <= UInt64(maximumPacketBytes) else { throw Failure.tooLarge }
            guard offset <= total, count <= total-offset else { throw Failure.invalidRange }
            guard count > 0 else { throw Failure.emptyFragment }
            if let declaredTotal, declaredTotal != Int(total) { throw Failure.inconsistentLength }
            declaredTotal = Int(total)
            guard count <= UInt64(maximumPacketBytes-retainedFragmentBytes) else { throw Failure.tooLarge }
            retainedFragmentBytes += Int(count)
            fragments.append(Fragment(offset: Int(offset), bytes: Data(bytes[headerCount...])))
        }
        guard !fragments.isEmpty else {
            if expectedGUID != nil { throw Failure.missingFragments }
            return nil
        }
        guard let total = declaredTotal, let expectedGUID else { throw Failure.missingReference }
        fragments.sort { $0.offset < $1.offset }
        var expectedOffset = 0, previousOffset: Int?
        var result = Data(); result.reserveCapacity(total)
        for fragment in fragments {
            if previousOffset == fragment.offset { throw Failure.duplicateOffset }
            guard fragment.offset >= expectedOffset else { throw Failure.overlap }
            guard fragment.offset == expectedOffset else { throw Failure.gap }
            result.append(fragment.bytes)
            expectedOffset += fragment.bytes.count
            previousOffset = fragment.offset
        }
        guard expectedOffset == total, result.count == total else { throw Failure.incomplete }
        let digest = Insecure.MD5.hash(data: result).map { String(format: "%02X", $0) }.joined()
        guard digest == expectedGUID else { throw Failure.hashMismatch }
        return result
    }
}

enum JPEGCopiedXMPPreservation {
    private static let prefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    private struct Packet { let range: Range<Int>; let bytes: Data }

    static func standardXMPPackets(in data: Data) throws -> [Data] {
        try packets(in: data).map { Data($0.bytes.dropFirst(prefix.count)) }
    }

    static func sourceXMPPackets(in data: Data) throws -> [Data] {
        let payloads = try packets(in: data, includingExtended: true).map(\.bytes)
        let standard = payloads.filter { $0.starts(with: prefix) }.map { Data($0.dropFirst(prefix.count)) }
        let references = try standard.compactMap { try extensionReference(in: $0) }
        guard references.count <= 1 else { throw ExifNumericPreservation.Failure.incompatibleMetadata }
        let extended: Data?
        do {
            extended = try JPEGExtendedXMPPacketReader.reassemble(app1Payloads: payloads,
                referencedGUID: references.first)
        } catch { throw ExifNumericPreservation.Failure.incompatibleMetadata }
        if extended != nil, standard.count != 1 { throw ExifNumericPreservation.Failure.incompatibleMetadata }
        return standard + (extended.map { [$0] } ?? [])
    }

    private final class ExtensionReferenceReader: NSObject, XMLParserDelegate {
        let noteNamespace = "http://ns.adobe.com/xmp/note/"
        let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        var pending: [String: String] = [:]
        var mappings: [[String: String]] = []
        var elements: [(String?, String)] = []
        var references: [String] = []
        var capture: (depth: Int, text: String)?
        var count = 0
        var rejected = false
        func reject(_ parser: XMLParser) { rejected = true; parser.abortParsing() }
        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            pending[prefix] = namespaceURI
        }
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            count += 1
            guard elements.count < 64, count <= 100_000, attributes.count <= 128,
                  capture == nil else { reject(parser); return }
            var current = mappings.last ?? [:]
            current.merge(pending) { _, new in new }; pending.removeAll()
            for (attribute, value) in attributes {
                let parts = attribute.split(separator: ":", omittingEmptySubsequences: false)
                if parts.count == 2, parts[1] == "HasExtendedXMP",
                   current[String(parts[0])] == noteNamespace {
                    guard namespaceURI == rdfNamespace, name == "Description" else {
                        reject(parser); return
                    }
                    references.append(value)
                }
            }
            if namespaceURI == noteNamespace, name == "HasExtendedXMP" {
                guard elements.last?.0 == rdfNamespace, elements.last?.1 == "Description" else {
                    reject(parser); return
                }
                capture = (elements.count + 1, "")
            }
            mappings.append(current); elements.append((namespaceURI, name))
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capture != nil {
                guard capture!.text.utf8.count + string.utf8.count <= 128 else { reject(parser); return }
                capture!.text += string
            }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if capture?.depth == elements.count {
                references.append(capture!.text); capture = nil
            }
            if !elements.isEmpty { elements.removeLast(); mappings.removeLast() }
        }
    }

    static func extensionReference(in packet: Data) throws -> String? {
        try XMPPacketReadWriteSafety.validate(packet)
        // ImageIO terminates a standard JPEG APP1 XMP packet with NUL. Those
        // container padding bytes are not XML; keep the original packet for
        // the complete risk check and trim only its terminal NULs for parsing.
        var xml = packet
        while xml.last == 0 { xml.removeLast() }
        let reader = ExtensionReferenceReader(), parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true; parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false; parser.delegate = reader
        guard parser.parse(), !reader.rejected, reader.references.count <= 1 else {
            throw ExifNumericPreservation.Failure.incompatibleMetadata
        }
        guard let reference = reader.references.first?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard reference.utf8.count == 32,
              reference.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw ExifNumericPreservation.Failure.incompatibleMetadata
        }
        return reference.uppercased()
    }

    private static let captureFields = ["exif:DateTimeOriginal", "exif:DateTimeDigitized",
                                        "xmp:CreateDate", "photoshop:DateCreated",
                                        "tiff:DateTime", "xmp:ModifyDate"]

    static func preservesCaptureFields(_ expected: [String: String], in actual: [String: String],
                                      allowingEquivalentUTCSpelling: Bool) -> Bool {
        expected.allSatisfy { key, value in
            actual[key] == value || (allowingEquivalentUTCSpelling && captureFields.contains(key)
                && value.hasSuffix("Z") && actual[key] == String(value.dropLast()) + "+00:00")
        }
    }

    static func removeStalePackets(sourceURL: URL, outputURL: URL) throws {
        let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        let oldPackets = try packets(in: source)
        guard !oldPackets.isEmpty else { return }
        let output = try Data(contentsOf: outputURL)
        var corrected = try removingStalePackets(from: output, sourcePackets: oldPackets)
        if oldPackets.count == 1, output != source {
            var original = Data(oldPackets[0].bytes.dropFirst(prefix.count))
            while original.last == 0 { original.removeLast() }
            if let dates = try? EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: original),
               captureFields.contains(where: {
                   dates[$0]?.contains(".") == true && dates[$0]?.hasSuffix("Z") == true
               }),
               try packets(in: source, includingExtended: true).count == 1 {
                let written = try packets(in: corrected, includingExtended: true)
                if written.count == 1, let current = written.first, current.bytes.starts(with: prefix) {
                    // ImageIO materializes subsecond aliases while copying a
                    // JPEG. Keep the original RDF and merge only edited fields.
                    var packet = Data(current.bytes.dropFirst(prefix.count))
                    while packet.last == 0 { packet.removeLast() }
                    let desired = CGImageMetadataCreateFromXMPData(packet as CFData)
                    let merged = try? desired.flatMap {
                        try TIFFMetadataDirectoryWriter.xmp(original: original, desired: $0,
                            mergeIntoPrimaryDescription: true)
                    }
                    if let merged {
                        packet = merged
                        corrected.replaceSubrange(current.range, with: try JPEGXMPPacketWriter.segments(xmp: merged))
                    }
                    // The ordinary writer can preserve a complex RDF subject
                    // while spelling UTC as +00:00. Only that exact offset
                    // spelling may differ. Every digit and companion field
                    // still has to match before the full image verification.
                    let retained = try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: packet)
                    guard preservesCaptureFields(dates, in: retained, allowingEquivalentUTCSpelling: merged == nil) else {
                        throw ExifNumericPreservation.Failure.incompatibleMetadata
                    }
                }
            }
        }
        if corrected != output { try corrected.write(to: outputURL, options: .atomic) }
    }

    static func removingStalePackets(source: Data, output: Data) throws -> Data {
        try removingStalePackets(from: output, sourcePackets: packets(in: source))
    }

    private static func removingStalePackets(from output: Data, sourcePackets: [Packet]) throws -> Data {
        guard !sourcePackets.isEmpty else { return output }
        let candidates = try packets(in: output)
        let stale = candidates.filter { packet in sourcePackets.contains { $0.bytes == packet.bytes } }
        let fresh = candidates.filter { packet in !sourcePackets.contains { $0.bytes == packet.bytes } }
        guard !stale.isEmpty, !fresh.isEmpty else { return output }
        // Multiple differing new trees cannot safely be resolved by order.
        guard fresh.allSatisfy({ $0.bytes == fresh[0].bytes }) else {
            throw ExifNumericPreservation.Failure.incompatibleMetadata
        }
        var result = output
        for packet in stale.reversed() { result.removeSubrange(packet.range) }
        return result
    }

    private static func packets(in data: Data, includingExtended: Bool = false) throws -> [Packet] {
        guard data.starts(with: [0xff, 0xd8]) else { return [] }
        var cursor = 2, result: [Packet] = []
        while cursor < data.count {
            let start = cursor
            guard data[cursor] == 0xff else { throw ExifNumericPreservation.Failure.invalidContainer }
            while cursor < data.count, data[cursor] == 0xff { cursor += 1 }
            guard cursor < data.count else { throw ExifNumericPreservation.Failure.invalidContainer }
            let marker = data[cursor]; cursor += 1
            if marker == 0xda || marker == 0xd9 { return result }
            if marker == 1 || (0xd0...0xd7).contains(marker) { continue }
            guard data.count - cursor >= 2 else { throw ExifNumericPreservation.Failure.invalidContainer }
            let size = Int(data[cursor]) << 8 | Int(data[cursor + 1])
            guard size >= 2, size <= data.count - cursor else { throw ExifNumericPreservation.Failure.invalidContainer }
            let end = cursor + size
            if marker == 0xe1, data[(cursor + 2)..<end].starts(with: prefix)
                || includingExtended && marker == 0xe1
                    && data[(cursor + 2)..<end].starts(with: JPEGXMPPacketWriter.extendedPrefix) {
                result.append(Packet(range: start..<end, bytes: Data(data[(cursor + 2)..<end])))
            }
            cursor = end
        }
        throw ExifNumericPreservation.Failure.invalidContainer
    }
}


/// Native EXIF preservation. Source TIFF-relative offsets and all
/// unmanaged bytes remain stable. Managed root fields/GPS are rebuilt from a
/// verified ImageIO donor; superseded managed data is erased, never only unlinked.
/// A checksummed private tail permits bounded reuse without truncating unknown
/// input bytes. JPEG and HEIF install the merged TIFF in their own containers.
enum EXIFOriginalDirectoryPreservation {
    enum Failure: LocalizedError {
        case invalid, unsupported, tooLarge
        var errorDescription: String? { L10n.text("无法保留其他信息，原文件未修改。") }
    }

    static func preserve(sourceURL: URL, outputURL: URL,
                         gpsChanges: ExifNumericPreservation.GPSChanges? = nil,
                         managedRootTags: Set<Int> = [0x013b, 0x8298],
                         clearingScope: PhotoMetadataClearScope? = nil) throws {
        let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard source.starts(with: [0xff, 0xd8]) else { return }
        let output = try Data(contentsOf: outputURL)
        let preserved = try merge(source: source, donor: output, gpsChanges: gpsChanges,
            managedRootTags: managedRootTags, clearingScope: clearingScope)
        if preserved != output { try preserved.write(to: outputURL, options: .atomic) }
    }
    /// Some camera files store ISO-form dates in native EXIF, which ImageIO
    /// omits from both properties and XMP. Read the three date/offset/subsecond groups;
    /// never substitute a download's filesystem date for a readable camera date.
    static func captureDates(at url: URL) throws -> [(String?, String?, String?)] {
        try captureDates(in: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func managedFields(at url: URL) throws -> (hasLocation: Bool, hasWrittenInformation: Bool, hasLegacyPNGProfiles: Bool) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let nativeBlocks: [Data]
        if data.starts(with: [0xff, 0xd8]) {
            nativeBlocks = try exifSegments(data).map { data.subdata(in: $0.tiff) }
        } else if data.starts(with: [0x89, 0x50, 0x4e, 0x47]) {
            return try PNGEmbeddedXMPPolicy.managedFields(in: data)
        } else { return (false, false, false) }
        var location = false, written = false
        for block in nativeBlocks {
            // Validate every directory and owned tail even when its editable
            // fields are hidden or absent; a readable primary image is not
            // enough to authorize a successful byte-preserving no-op.
            let fields = try managedFields(inTIFF: block, allowingVerbatimEmptyThumbnail: nativeBlocks.count == 1)
            location = location || fields.hasLocation
            written = written || fields.hasWrittenInformation
        }
        return (location, written, false)
    }

    static func managedFields(inTIFF block: Data, allowingVerbatimEmptyThumbnail: Bool = false,
                              rejectingNestedProfiles: Bool = false) throws
        -> (hasLocation: Bool, hasWrittenInformation: Bool) {
        try validateTIFF(block, allowingVerbatimEmptyThumbnail: allowingVerbatimEmptyThumbnail,
                         rejectingNestedProfiles: rejectingNestedProfiles)
        let tiff = try TIFF(block)
        let root = try tiff.directory(tiff.read(4, 4))
        let gps = root.entries.first { $0.tag == 0x8825 }
        if let gps {
            guard gps.count == 1, gps.type == 4 || gps.type == 13 else { throw Failure.invalid }
            _ = try tiff.directory(tiff.integer(gps))
        }
        return (gps != nil, root.entries.contains { [0x013b, 0x8298].contains($0.tag) })
    }

    /// A readable image is not evidence that its native metadata is valid.
    /// Validate the same directory graph and owned tail used by the writer,
    /// including when the requested fields appear absent and no edit is needed.
    static func validateTIFF(_ data: Data, allowingVerbatimEmptyThumbnail: Bool = false,
                             rejectingNestedProfiles: Bool = false) throws {
        if allowingVerbatimEmptyThumbnail, try hasTruncatedEmptyThumbnail(data) { return }
        let parsed = try TIFF(data)
        let owned = try ownedBase(parsed)
        _ = try pristineBase(parsed, rootLayoutBoundary: owned?.count, rejectingNestedProfiles: rejectingNestedProfiles)
    }

    static func captureDates(in data: Data) throws -> [(String?, String?, String?)] {
        if isClassicCaptureTIFF(data) {
            return try captureTIFFDateGroups(in: data)
        }
        let blocks: [Data]
        if data.starts(with: [0xff, 0xd8]) {
            blocks = try exifSegments(data).map { data.subdata(in: $0.tiff) }
        } else if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) {
            blocks = try PNGEmbeddedXMPPolicy.nativeEXIF(in: data)
        } else if data.count >= 12, data[4..<8].elementsEqual(Data("ftyp".utf8)) {
            if let dates = try canonCR3CaptureDateGroups(in: data) { return dates }
            // A gain map can carry its own EXIF. Only the primary image's
            // associated metadata may supply the photo's capture time.
            blocks = try HEIFOriginalContainerPreservation.primaryEXIFTIFF(in: data).map { [$0] } ?? []
        } else { return [] }
        return try blocks.flatMap { block in
            let tiff = try TIFF(block)
            let root = try tiff.directory(tiff.read(4, 4))
            let exif: Directory?
            if let pointer = root.entries.first(where: { $0.tag == 0x8769 }) {
                guard pointer.count == 1, pointer.type == 4 || pointer.type == 13 else { throw Failure.invalid }
                exif = try tiff.directory(tiff.integer(pointer))
            } else { exif = nil }
            func text(_ tag: Int, in directory: Directory?) -> String? {
                guard let entry = directory?.entries.first(where: { $0.tag == tag }),
                      entry.type == 2, entry.count > 1, entry.count <= 128,
                      let value = String(data: entry.value, encoding: .ascii) else { return nil }
                return value.trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
            }
            return [(text(0x9003, in: exif), text(0x9011, in: exif), text(0x9291, in: exif)),
                    (text(0x9004, in: exif), text(0x9012, in: exif), text(0x9292, in: exif)),
                    (text(0x0132, in: root), text(0x9010, in: exif), text(0x9290, in: exif))]
        }
    }

    /// TIFF/RAW XMP belongs to IFD0, not a thumbnail's NextIFD or SubIFD.
    /// Read only that bounded packet; ImageIO can flatten its zoned dates into
    /// EXIF properties while silently dropping the original UTC offset.
    static func primaryCaptureXMP(at url: URL) throws -> Data? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard isClassicCaptureTIFF(data) else { return nil }
        let tiff = try TIFF(data)
        let root = try captureTIFFDirectories(in: tiff).root
        guard let entry = root[0x02bc] else { return nil }
        guard entry.type == 1, entry.count > 0, entry.count <= 16 * 1024 * 1024 else {
            throw Failure.invalid
        }
        return try captureValue(entry, in: tiff)
    }

    static func primaryCaptureXMPDateFields(at url: URL) throws -> [String: String]? {
        guard let packet = try primaryCaptureXMP(at: url) else { return nil }
        return try captureXMPDateFields(in: packet)
    }

    static func captureXMPDateFields(in packet: Data) throws -> [String: String] {
        guard packet.count <= 16 * 1024 * 1024 else { throw Failure.tooLarge }
        let reader = CaptureXMPDateReader()
        let parser = XMLParser(data: packet)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.invalid else { throw Failure.invalid }
        return reader.fields
    }

    /// Date-only XMP recovery accepts valid XML packets that ImageIO's XMP
    /// decoder cannot normalize. Only properties on the primary RDF subject
    /// count; nested structures, auxiliary subjects and entities cannot lend
    /// a date or offset to the photograph.
    private final class CaptureXMPDateReader: NSObject, XMLParserDelegate {
        private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        private static let namespaces: [String: String] = [
            "http://ns.adobe.com/exif/1.0/": "exif",
            "http://ns.adobe.com/photoshop/1.0/": "photoshop",
            "http://ns.adobe.com/xap/1.0/": "xmp",
            "http://ns.adobe.com/tiff/1.0/": "tiff"
        ]
        private static let wanted: Set<String> = [
            "exif:DateTimeOriginal", "exif:DateTimeDigitized", "exif:SubsecTimeOriginal",
            "exif:SubsecTimeDigitized", "exif:SubsecTime", "photoshop:DateCreated",
            "xmp:CreateDate", "xmp:ModifyDate", "tiff:DateTime"
        ]
        private(set) var fields: [String: String] = [:]
        private(set) var invalid = false
        private var prefixes: [String: [String]] = [:]
        private var depth = 0
        private var elementCount = 0
        private var primaryRDFDepth: Int?
        private var hasXMPEnvelope = false
        private var primarySubject: String?
        private var descriptionDepth: Int?
        private var property: (name: String, depth: Int, text: String)?

        private func reject(_ parser: XMLParser) { invalid = true; parser.abortParsing() }
        private func key(_ local: String, namespace: String?) -> String? {
            guard let namespace, let prefix = Self.namespaces[namespace] else { return nil }
            let key = prefix + ":" + local
            return Self.wanted.contains(key) ? key : nil
        }
        private func attribute(_ name: String) -> (namespace: String?, local: String) {
            let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return (nil, name) }
            return (prefixes[parts[0]]?.last, parts[1])
        }
        private func store(_ value: String, key: String, parser: XMLParser) {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= 128,
                  fields[key] == nil || fields[key] == value else { reject(parser); return }
            fields[key] = value
        }
        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            prefixes[prefix, default: []].append(namespaceURI)
        }
        func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) { _ = prefixes[prefix]?.popLast() }
        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            depth += 1
            elementCount += 1
            guard depth <= 32, elementCount <= 100_000, property == nil else { reject(parser); return }
            if depth == 1 { hasXMPEnvelope = elementName == "xmpmeta" && namespaceURI == "adobe:ns:meta/" }
            if namespaceURI == Self.rdf, elementName == "RDF",
               depth == 1 || depth == 2 && hasXMPEnvelope { primaryRDFDepth = depth }
            if namespaceURI == Self.rdf, elementName == "Description" {
                guard let primaryRDFDepth, depth == primaryRDFDepth + 1,
                      descriptionDepth == nil else { return }
                let subjects = attributeDict.filter { entry in
                    let attr = attribute(entry.key)
                    return attr.namespace == Self.rdf && ["about", "ID", "nodeID"].contains(attr.local)
                }
                guard subjects.count <= 1, subjects.keys.allSatisfy({ attribute($0).local == "about" }) else { return }
                // A packet can name its document with a UUID rather than an
                // empty about. All direct descriptions must identify that
                // same subject; differing subjects are ambiguous.
                let about = subjects.values.first ?? ""
                guard primarySubject == nil || primarySubject == about else { reject(parser); return }
                primarySubject = about
                descriptionDepth = depth
                for (name, value) in attributeDict {
                    let attr = attribute(name)
                    if let key = key(attr.local, namespace: attr.namespace) { store(value, key: key, parser: parser) }
                }
            } else if let descriptionDepth, depth == descriptionDepth + 1,
                      let key = key(elementName, namespace: namespaceURI) {
                property = (key, depth, "")
            }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard var value = property else { return }
            guard value.text.utf8.count + string.utf8.count <= 128 else { reject(parser); return }
            value.text += string
            property = value
        }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let text = String(data: CDATABlock, encoding: .utf8) else { reject(parser); return }
            self.parser(parser, foundCharacters: text)
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            if let value = property, depth == value.depth {
                store(value.text, key: value.name, parser: parser)
                property = nil
            }
            if depth == descriptionDepth { descriptionDepth = nil }
            if namespaceURI == Self.rdf, elementName == "RDF", depth == primaryRDFDepth { primaryRDFDepth = nil }
            depth -= 1
        }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            reject(parser)
        }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                    publicID: String?, systemID: String?) { reject(parser) }
    }

    private struct CaptureEntry {
        let type: Int
        let count: Int
        let slot: Int
        let directoryRange: Range<Int>
        var otherDirectoryRanges: [Range<Int>] = []
    }

    private static func isClassicCaptureTIFF(_ data: Data) -> Bool {
        data.starts(with: [0x49, 0x49, 42, 0])
            || data.starts(with: [0x4d, 0x4d, 0, 42])
    }

    /// Reading a date does not require decoding opaque MakerNotes or pixel
    /// allocations. Validate every consumed field and the directory table,
    /// without following image/thumbnail pointers or copying unrelated blobs.
    private static func captureDirectory(in tiff: TIFF, offset: Int) throws -> [Int: CaptureEntry] {
        guard offset >= 8 else { throw Failure.invalid }
        let count = try tiff.read(offset, 2)
        guard count <= 4096, count * 12 + 6 <= tiff.data.count - offset else { throw Failure.invalid }
        let directoryRange = offset..<offset + count * 12 + 6
        let wanted: Set<Int> = [0x0132, 0x02bc, 0x8769, 0x9003, 0x9004,
                                0x9010, 0x9011, 0x9012, 0x9290, 0x9291, 0x9292]
        var entries: [Int: CaptureEntry] = [:]
        for index in 0..<count {
            let start = offset + 2 + index * 12
            let tag = try tiff.read(start, 2)
            guard wanted.contains(tag) else { continue }
            guard entries[tag] == nil else { throw Failure.invalid }
            entries[tag] = CaptureEntry(type: try tiff.read(start + 2, 2),
                count: try tiff.read(start + 4, 4), slot: start + 8, directoryRange: directoryRange)
        }
        return entries
    }

    private static func captureValue(_ entry: CaptureEntry, in tiff: TIFF) throws -> Data {
        guard entry.count >= 0, entry.count <= tiff.data.count else { throw Failure.invalid }
        let offset = entry.count <= 4 ? entry.slot : try tiff.read(entry.slot, 4)
        guard offset >= 0, entry.count <= tiff.data.count - offset,
              entry.count <= 4 || offset >= 8 else { throw Failure.invalid }
        guard entry.count <= 4 || !(offset..<offset + entry.count).overlaps(entry.directoryRange) else {
            throw Failure.invalid
        }
        guard entry.count <= 4 || entry.otherDirectoryRanges.allSatisfy({
            !(offset..<offset + entry.count).overlaps($0)
        }) else { throw Failure.invalid }
        return tiff.data.subdata(in: offset..<offset + entry.count)
    }

    private static func captureText(_ tag: Int, directory: [Int: CaptureEntry], tiff: TIFF) throws -> String? {
        guard let entry = directory[tag] else { return nil }
        guard entry.type == 2, entry.count > 1, entry.count <= 128,
              let value = String(data: try captureValue(entry, in: tiff), encoding: .ascii) else {
            throw Failure.invalid
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
    }

    private static func captureTIFFDirectories(in tiff: TIFF) throws
        -> (root: [Int: CaptureEntry], exif: [Int: CaptureEntry]) {
        let rootOffset = try tiff.read(4, 4)
        var root = try captureDirectory(in: tiff, offset: rootOffset)
        // Some TIFF-derived camera layouts put the EXIF date tags directly in
        // IFD0. Use that one group only when there is no explicit ExifIFD.
        var exif = root
        if let pointer = root[0x8769] {
            guard pointer.count == 1, pointer.type == 4 || pointer.type == 13 else { throw Failure.invalid }
            let offset = try tiff.read(pointer.slot, 4)
            let rootRange = rootOffset..<rootOffset + (try tiff.read(rootOffset, 2)) * 12 + 6
            let exifCount = try tiff.read(offset, 2)
            guard exifCount <= 4096 else { throw Failure.invalid }
            let exifRange = offset..<offset + exifCount * 12 + 6
            guard !exifRange.overlaps(rootRange) else { throw Failure.invalid }
            exif = try captureDirectory(in: tiff, offset: offset).mapValues { entry in
                var entry = entry; entry.otherDirectoryRanges.append(rootRange); return entry
            }
            root = root.mapValues { entry in
                var entry = entry; entry.otherDirectoryRanges.append(exifRange); return entry
            }
        }
        return (root, exif)
    }

    private static func captureTIFFDateGroups(in data: Data) throws -> [(String?, String?, String?)] {
        let tiff = try TIFF(data)
        let (root, exif) = try captureTIFFDirectories(in: tiff)
        func exifText(_ tag: Int) throws -> String? { try captureText(tag, directory: exif, tiff: tiff) }
        return try [(exifText(0x9003), exifText(0x9011), exifText(0x9291)),
                    (exifText(0x9004), exifText(0x9012), exifText(0x9292)),
                    (captureText(0x0132, directory: root, tiff: tiff), exifText(0x9010), exifText(0x9290))]
    }

    private struct CaptureBox {
        let type: String
        let body: Range<Int>
    }

    private static func captureBoxes(in data: Data, range: Range<Int>) throws -> [CaptureBox] {
        guard range.lowerBound >= 0, range.upperBound <= data.count else { throw Failure.invalid }
        var cursor = range.lowerBound
        var boxes: [CaptureBox] = []
        while cursor < range.upperBound {
            guard boxes.count < 100_000, range.upperBound - cursor >= 8 else { throw Failure.invalid }
            let shortSize = be32(data, cursor)
            var header = 8
            let size: Int
            if shortSize == 1 {
                guard range.upperBound - cursor >= 16 else { throw Failure.invalid }
                let wide = data[cursor + 8..<cursor + 16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard wide <= UInt64(Int.max) else { throw Failure.invalid }
                size = Int(wide)
                header = 16
            } else {
                size = shortSize == 0 ? range.upperBound - cursor : shortSize
            }
            guard size >= header, size <= range.upperBound - cursor else { throw Failure.invalid }
            boxes.append(CaptureBox(type: String(decoding: data[cursor + 4..<cursor + 8], as: UTF8.self),
                body: cursor + header..<cursor + size))
            cursor += size
        }
        return boxes
    }

    /// Canon's CR3 UUID table stores independent TIFF headers: CMT1 is IFD0,
    /// CMT2 is the ExifIFD itself (ExifTool Canon.pm CMT1/CMT2 definitions).
    /// Only the canonical moov/UUID group belongs to the camera metadata.
    private static func canonCR3CaptureDateGroups(in data: Data) throws -> [(String?, String?, String?)]? {
        let top = try captureBoxes(in: data, range: 0..<data.count)
        guard let ftyp = top.first, ftyp.type == "ftyp", ftyp.body.count >= 8,
              (ftyp.body.count - 8).isMultiple(of: 4) else { throw Failure.invalid }
        let brandOffsets = [ftyp.body.lowerBound]
            + Array(stride(from: ftyp.body.lowerBound + 8, to: ftyp.body.upperBound, by: 4))
        guard brandOffsets.contains(where: { data[$0..<$0 + 4].elementsEqual(Data("crx ".utf8)) }) else { return nil }
        let moov = top.filter { $0.type == "moov" }
        guard moov.count == 1 else { throw Failure.invalid }
        let canonID = Data([0x85,0xc0,0xb6,0x87,0x82,0x0f,0x11,0xe0,
                            0x81,0x11,0xf4,0xce,0x46,0x2b,0x6a,0x48])
        let groups = try captureBoxes(in: data, range: moov[0].body).filter {
            $0.type == "uuid" && $0.body.count >= 16
                && data[$0.body.lowerBound..<$0.body.lowerBound + 16].elementsEqual(canonID)
        }
        guard groups.count == 1 else { throw Failure.invalid }
        let boxes = try captureBoxes(in: data,
            range: groups[0].body.lowerBound + 16..<groups[0].body.upperBound)
        func table(_ name: String) throws -> (TIFF, [Int: CaptureEntry])? {
            let found = boxes.filter { $0.type == name }
            guard found.count <= 1 else { throw Failure.invalid }
            guard let box = found.first else { return nil }
            guard box.body.count <= 16 * 1024 * 1024 else { throw Failure.tooLarge }
            let tiff = try TIFF(data.subdata(in: box.body))
            return (tiff, try captureDirectory(in: tiff, offset: tiff.read(4, 4)))
        }
        let primary = try table("CMT1"), exif = try table("CMT2")
        func exifText(_ tag: Int) throws -> String? {
            guard let exif else { return nil }
            return try captureText(tag, directory: exif.1, tiff: exif.0)
        }
        let modified = try primary.map { try captureText(0x0132, directory: $0.1, tiff: $0.0) } ?? nil
        return try [(exifText(0x9003), exifText(0x9011), exifText(0x9291)),
                    (exifText(0x9004), exifText(0x9012), exifText(0x9292)),
                    (modified, exifText(0x9010), exifText(0x9290))]
    }

    private static let capacity = 65_527 // APP1's length includes 2 bytes + Exif\0\0.
    private static let magic = Data("SMExifKeepV1\0\0\0\0".utf8) // 16 bytes
    private static let footerSize = 88
    private struct Entry {
        let tag: Int; let type: Int; let count: Int; let bytes: Data; let value: Data
        let external: Range<Int>?
    }
    private struct Directory { let entries: [Entry]; let next: Int; let range: Range<Int> }
    private struct TIFF {
        let data: Data
        let little: Bool
        init(_ data: Data) throws {
            guard data.count >= 8 else { throw Failure.invalid }
            let order = Array(data.prefix(2))
            guard order == [0x49,0x49] || order == [0x4d,0x4d] else { throw Failure.invalid }
            self.data = data; little = order[0] == 0x49
            guard try read(2,2) == 42 else { throw Failure.invalid }
        }
        func read(_ offset: Int, _ size: Int) throws -> Int {
            guard offset >= 0, size > 0, size <= 4, offset <= data.count-size else { throw Failure.invalid }
            var n: UInt32 = 0
            for i in 0..<size { n = (n << 8) | UInt32(data[little ? offset+size-1-i : offset+i]) }
            return Int(n)
        }
        func directory(_ offset: Int) throws -> Directory {
            guard offset >= 8 else { throw Failure.invalid }
            let count = try read(offset,2)
            guard count <= 4096, count*12+6 <= data.count-offset else { throw Failure.invalid }
            var entries:[Entry]=[]; var tags=Set<Int>()
            for index in 0..<count {
                let start = offset+2+index*12
                let tag=try read(start,2),type=try read(start+2,2),count=try read(start+4,4)
                // Some phone JPEGs contain several opaque MakerNote entries
                // (0x927c, UNDEFINED), each with different vendor bytes. We never
                // interpret or edit them: retain every entry and allocation in
                // its original order. Duplicate managed tags and IFD pointers
                // remain ambiguous and must still fail closed.
                let unique = tags.insert(tag).inserted
                let repeatedOpaqueMakerNote = tag == 0x927c && type == 7
                    && entries.filter({ $0.tag == tag }).allSatisfy({ $0.type == 7 })
                guard unique || repeatedOpaqueMakerNote,
                      let unit=Self.unit(type), count<=data.count/unit else { throw Failure.invalid }
                let length=count*unit, valueOffset=length<=4 ? start+8 : try read(start+8,4)
                guard valueOffset>=0,length<=data.count,valueOffset<=data.count-length,
                      length<=4 || valueOffset>=8 else { throw Failure.invalid }
                entries.append(Entry(tag:tag,type:type,count:count,bytes:data.subdata(in:start..<start+12),
                    value:data.subdata(in:valueOffset..<valueOffset+length),
                    external:length>4 ? valueOffset..<valueOffset+length : nil))
            }
            return Directory(entries:entries,next:try read(offset+2+count*12,4),range:offset..<offset+count*12+6)
        }
        static func unit(_ type: Int) -> Int? {
            switch type { case 1,2,6,7:1;case 3,8:2;case 4,9,11,13:4;case 5,10,12:8;default:nil }
        }
        func integer(_ entry:Entry,index:Int=0) throws -> Int {
            guard [3,4,13].contains(entry.type),index>=0,index<entry.count else {throw Failure.invalid}
            let size=entry.type==3 ? 2 : 4
            return entry.value[(index*size)..<(index*size+size)].enumerated().reduce(0){$0 | (Int($1.element)<<((little ? $1.offset : size-1-$1.offset)*8))}
        }
    }
    private static func encoded(_ value: Int, size: Int, little: Bool) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded:value >> ((little ? $0 : size-1-$0)*8)) })
    }
    private static func hash(_ data:Data)->Data { Data(SHA256.hash(data:data)) }
    private static func be32(_ data:Data,_ offset:Int)->Int {
        data[offset..<offset+4].reduce(0){($0<<8)|Int($1)}
    }
    private static func exifSegments(_ data: Data) throws -> [(segment: Range<Int>, tiff: Range<Int>)] {
        guard data.count>=4,data[0]==0xff,data[1]==0xd8 else {throw Failure.invalid}
        var cursor=2;var result:[(Range<Int>,Range<Int>)]=[]
        while cursor<data.count {
            let start=cursor
            guard data[cursor]==0xff else {throw Failure.invalid}
            while cursor<data.count,data[cursor]==0xff {cursor+=1}
            guard cursor<data.count else {throw Failure.invalid}
            let marker=data[cursor];cursor+=1
            if marker==0xda || marker==0xd9 {break}
            if marker==1 || (0xd0...0xd7).contains(marker) {continue}
            guard cursor+2<=data.count else {throw Failure.invalid}
            let size=Int(data[cursor])*256+Int(data[cursor+1])
            guard size>=2,size<=data.count-cursor else {throw Failure.invalid}
            if marker==0xe1,size>=8,data[cursor+2..<cursor+8].elementsEqual(Data("Exif\0\0".utf8)) {
                guard result.count < 32 else {throw Failure.unsupported}
                result.append((start..<cursor+size,cursor+8..<cursor+size))
            }
            cursor+=size
        }
        return result
    }
    /// Recover only a tail created by this implementation and whose complete
    /// bytes and immutable native prefix both still match their recorded hashes.
    private static func ownedBase(_ source:TIFF) throws -> Data? {
        let data=source.data
        guard data.count>=footerSize else {return nil}
        let footer=data.count-footerSize
        guard data[footer..<footer+16].elementsEqual(magic) else {return nil}
        let baseLength=be32(data,footer+16),root=be32(data,footer+20)
        guard baseLength>=8,baseLength<=footer,
              hash(data.subdata(in:0..<footer))==data.subdata(in:footer+56..<footer+88) else {throw Failure.invalid}
        var base=data.subdata(in:0..<baseLength)
        base.replaceSubrange(4..<8,with:encoded(root,size:4,little:source.little))
        guard hash(base)==data.subdata(in:footer+24..<footer+56) else {throw Failure.invalid}
        let parsed=try TIFF(base),baseRoot=try parsed.directory(root)
        guard !baseRoot.entries.contains(where:{[0x013b,0x8298,0x8825].contains($0.tag)}) else {throw Failure.invalid}
        let currentRootOffset=try source.read(4,4)
        guard currentRootOffset>=baseLength,currentRootOffset<footer else {throw Failure.invalid}
        let currentRoot=try source.directory(currentRootOffset)
        guard currentRoot.range.upperBound<=footer,currentRoot.next==baseRoot.next,
              currentRoot.entries.filter({![0x013b,0x8298,0x8825].contains($0.tag)}).map(\.bytes)==baseRoot.entries.map(\.bytes) else {throw Failure.invalid}
        return base
    }
    /// First edit only: strip managed native fields from a stable original-size
    /// prefix. Reject overlapping managed/unmanaged allocations before erasing.
    private static func pristineBase(_ source:TIFF, rootLayoutBoundary: Int? = nil,
                                     rejectingNestedProfiles: Bool = false) throws -> Data {
        let rootOffset=try source.read(4,4),root=try source.directory(rootOffset)
        var directories:[(Directory,Bool)]=[],visited=Set<Int>()
        func visit(_ offset:Int,_ isGPS:Bool,_ depth:Int) throws {
            guard offset != 0 else {return}
            guard depth<8,visited.count<32,visited.insert(offset).inserted else {throw Failure.invalid}
            let directory=try source.directory(offset);directories.append((directory,isGPS))
            for entry in directory.entries {
                // Embedded XMP, IPTC, Photoshop resources or a thumbnail's author
                // need separate writers before a legacy EXIF clear can claim success.
                if rejectingNestedProfiles, [0x02bc, 0x83bb, 0x8649, 0x9c9d].contains(entry.tag)
                    || (offset != rootOffset && [0x013b, 0x8298].contains(entry.tag)) { throw Failure.unsupported }
                if [0x8769,0x8825,0xa005,0x014a].contains(entry.tag) {
                    guard entry.count>0,entry.count<=32,entry.type==4 || entry.type==13 else {throw Failure.invalid}
                    // GPS may only be a root child in the supported EXIF layout.
                    if entry.tag==0x8825,offset != rootOffset {throw Failure.unsupported}
                    for index in 0..<entry.count {try visit(source.integer(entry,index:index),isGPS || entry.tag==0x8825,depth+1)}
                }
            }
            try visit(directory.next,isGPS,depth+1)
        }
        try visit(rootOffset,false,0)
        let tableRanges=[0..<8]+directories.map{$0.0.range}
        for i in tableRanges.indices {
            for j in tableRanges.indices where j>i {
                guard !tableRanges[i].overlaps(tableRanges[j]) else {throw Failure.invalid}
            }
        }
        var erased:[Range<Int>]=[],protected:[Range<Int>]=[0..<8]
        for (directory,gps) in directories {
            if gps {erased.append(directory.range)} else {protected.append(directory.range)}
            for entry in directory.entries {
                guard let external=entry.external else {continue}
                guard !tableRanges.contains(where:{$0.overlaps(external)}) else {throw Failure.invalid}
                let managed=gps || (directory.range.lowerBound==rootOffset && [0x013b,0x8298].contains(entry.tag))
                if managed {erased.append(external)} else {protected.append(external)}
            }
            // Preserve thumbnail/strip image allocations which are referenced
            // by numeric pointers rather than ordinary EXIF value allocations.
            let entries=directory.entries
            for pair in [(0x0201,0x0202),(0x0111,0x0117),(0x0144,0x0145)] {
                // In JPEG IFD0, TIFF strip/tile tags can describe the camera's
                // source raster rather than allocations inside this EXIF APP1
                // (the official X2D II HDR sample retains its 305 MB raster size).
                // Keep these entries and any arrays byte-for-byte. Completely
                // external root references are layout metadata, not embedded
                // thumbnails. Valid internal allocations remain protected; a
                // partially overlapping allocation still fails the bounds check.
                // JPEG scans and HDR auxiliary data are verified separately.
                if let offsets=entries.first(where:{$0.tag==pair.0}),let lengths=entries.first(where:{$0.tag==pair.1}) {
                    guard offsets.count==lengths.count,offsets.count<=4096 else {throw Failure.invalid}
                    for i in 0..<offsets.count {
                        let offset=try source.integer(offsets,index:i),length=try source.integer(lengths,index:i)
                        // A verified owned tail adds metadata after the native
                        // prefix. Its unchanged root layout hints still describe
                        // that original prefix, even if an external raster offset
                        // now numerically lands inside our appended metadata.
                        // All current tables, managed values and overlap checks
                        // continue to use the complete current TIFF allocation.
                        if directory.range.lowerBound == rootOffset, pair.0 != 0x0201,
                           offset >= (rootLayoutBoundary ?? source.data.count) { continue }
                        guard offset>=8,length>=0,offset<=source.data.count-length else {throw Failure.invalid}
                        protected.append(offset..<offset+length)
                    }
                }
            }
        }
        guard !erased.contains(where:{range in protected.contains(where:{$0.overlaps(range)})}) else {throw Failure.invalid}
        var base=source.data
        for range in erased {base.replaceSubrange(range,with:Data(count:range.count))}
        // Rebuild the original root in place, preserving its size allocation and
        // every retained entry's original absolute offsets. Erase old entries.
        let retained=root.entries.filter{![0x013b,0x8298,0x8825].contains($0.tag)}.sorted{$0.tag<$1.tag}
        var table=encoded(retained.count,size:2,little:source.little)
        retained.forEach{table.append($0.bytes)};table.append(encoded(root.next,size:4,little:source.little))
        table.append(Data(count:root.range.count-table.count))
        base.replaceSubrange(root.range,with:table)
        return base
    }

    /// Some shared JPEGs retain an empty thumbnail directory whose final
    /// YResolution denominator was cut off. Keep that complete EXIF block
    /// verbatim and write only XMP: appending native fields would turn their
    /// bytes into the missing denominator. Accept only this bounded layout,
    /// with no native managed fields or thumbnail image allocations.
    private static func hasTruncatedEmptyThumbnail(_ data: Data) throws -> Bool {
        let tiff = try TIFF(data)
        let rootOffset = try tiff.read(4, 4), root = try tiff.directory(rootOffset)
        guard root.next >= root.range.upperBound,
              root.next <= data.count - 90,
              !root.entries.contains(where: { [0x013b, 0x8298, 0x8825].contains($0.tag) }),
              try tiff.read(root.next, 2) == 7 else { return false }
        let thumbnail = root.next, tableEnd = thumbnail + 90
        guard tableEnd <= data.count - 12,
              data.count == tableEnd + 12,
              try tiff.read(tableEnd - 4, 4) == 0 else { return false }
        var fields: [Int: (type: Int, count: Int, slot: Int)] = [:]
        for index in 0..<7 {
            let at = thumbnail + 2 + index * 12, tag = try tiff.read(at, 2)
            guard fields[tag] == nil else { return false }
            fields[tag] = (try tiff.read(at + 2, 2), try tiff.read(at + 4, 4), at + 8)
        }
        guard Set(fields.keys) == [0x0112, 0x0103, 0x0128, 0x011a, 0x011b, 0xa002, 0xa003] else {
            return false
        }
        for tag in [0x0112, 0x0103, 0x0128, 0xa002, 0xa003] {
            guard let field = fields[tag], field.count == 1,
                  field.type == ([0xa002, 0xa003].contains(tag) ? 4 : 3) else { return false }
            let value = try tiff.read(field.slot, field.type == 3 ? 2 : 4)
            switch tag {
            case 0x0112: guard (1...8).contains(value) else { return false }
            case 0x0103: guard value == 6 else { return false }
            case 0x0128: guard (1...3).contains(value) else { return false }
            default: guard value > 0 else { return false }
            }
        }
        for (tag, offset) in [(0x011a, tableEnd), (0x011b, tableEnd + 8)] {
            guard let field = fields[tag], field.type == 5, field.count == 1,
                  try tiff.read(field.slot, 4) == offset else { return false }
        }
        guard try tiff.read(tableEnd + 4, 4) > 0 else { return false }
        // Validate every primary allocation independently of the broken tail.
        // No camera value or child directory may borrow thumbnail bytes.
        var primary = data.subdata(in: 0..<thumbnail)
        primary.replaceSubrange(root.range.upperBound - 4..<root.range.upperBound,
            with: Data(count: 4))
        _ = try pristineBase(TIFF(primary))
        return true
    }

    static func merge(source: Data, donor: Data,
                      gpsChanges: ExifNumericPreservation.GPSChanges? = nil,
                      managedRootTags: Set<Int> = [0x013b, 0x8298],
                      clearingScope: PhotoMetadataClearScope? = nil) throws -> Data {
        let sourceRanges = try exifSegments(source)
        guard !sourceRanges.isEmpty else { return donor }
        let effectiveGPSChanges: ExifNumericPreservation.GPSChanges? = clearingScope.map {
            $0.removesLocation ? .all : .none
        } ?? gpsChanges
        let effectiveManagedRootTags: Set<Int> = clearingScope.map {
            $0.removesWrittenInformation ? [0x013b, 0x8298] : []
        } ?? managedRootTags
        func segment(_ tiff: Data) -> Data {
            Data([0xff, 0xe1]) + encoded(tiff.count + 8, size: 2, little: false)
                + Data("Exif\0\0".utf8) + tiff
        }
        var editedDonor = donor
        if clearingScope != nil {
            // ImageIO can omit EXIF entirely, or copy hidden source blocks,
            // when its exposed tree has none of the fields being cleared.
            // A clear is fully defined by its scope: rebuild each native block
            // with an empty edited tree and retain the unselected source fields.
            for range in try exifSegments(donor).reversed() {
                editedDonor.removeSubrange(range.segment)
            }
            let empty = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8]) + Data(count: 6)
            editedDonor.insert(contentsOf: segment(empty), at: 2)
        }
        let donorRanges = try exifSegments(editedDonor)
        // A write still requires one unambiguous edited tree. Keep every
        // original camera block independently rather than flattening them.
        guard donorRanges.count == 1 else { throw Failure.unsupported }
        let donorRange = donorRanges[0]
        var segments = Data()
        for sourceRange in sourceRanges {
            let original = source.subdata(in: sourceRange.tiff)
            if sourceRanges.count == 1, try hasTruncatedEmptyThumbnail(original) {
                // All requested edits live in the donor's XMP. No native
                // controlled field exists in this narrowly supported source;
                // keep its malformed optional tail byte-for-byte on writes,
                // clears and rematches. The caller validates the full readback.
                segments.append(source.subdata(in: sourceRange.segment))
                continue
            }
            var generated = editedDonor.subdata(in: donorRange.tiff)
            if let gpsChanges = effectiveGPSChanges, case .matchedLocation = gpsChanges {
                let originalJPEG = Data([0xff, 0xd8]) + segment(original) + Data([0xff, 0xd9])
                var generatedJPEG = Data([0xff, 0xd8]) + segment(generated) + Data([0xff, 0xd9])
                try ExifNumericPreservation.restore(source: originalJPEG, output: &generatedJPEG,
                    gpsChanges: gpsChanges, restoringGPSOnly: true)
                guard let range = try ExifNumericPreservation.exifRanges(generatedJPEG).first else {
                    throw Failure.unsupported
                }
                generated = generatedJPEG.subdata(in: range)
                if sourceRanges.count > 1 {
                    try validateRetainedGPS(source: original, donor: generated, changes: gpsChanges)
                }
            }
            let output = try mergeTIFF(source: original, donor: generated, capacity: capacity,
                managedRootTags: effectiveManagedRootTags, gpsChanges: effectiveGPSChanges)
            segments.append(segment(output))
        }
        var result = editedDonor
        result.replaceSubrange(donorRange.segment, with: segments)
        return result
    }

    /// ImageIO exposes only one metadata tree for a multi-EXIF JPEG. Do not
    /// overwrite another block's unedited GPS text, flags or opaque fields with
    /// that tree. Fractions have already been restored for this particular block;
    /// every other retained field must also agree before adopting the donor.
    static func validateRetainedGPS(source: Data, donor: Data,
                                   changes: ExifNumericPreservation.GPSChanges) throws {
        let edited: Set<Int>
        switch changes {
        case .all: return
        case .matchedLocation: edited = [1, 2, 3, 4, 5, 6, 18, 31]
        case .none: edited = []
        }
        func fields(_ data: Data) throws -> [Int: Data] {
            let tiff = try TIFF(data)
            let root = try tiff.directory(tiff.read(4, 4))
            guard let gps = root.entries.first(where: { $0.tag == 0x8825 }) else { return [:] }
            guard gps.type == 4, gps.count == 1 else { throw Failure.unsupported }
            let directory = try tiff.directory(tiff.integer(gps))
            guard directory.next == 0 else { throw Failure.unsupported }
            var result: [Int: Data] = [:]
            for entry in directory.entries where !edited.contains(entry.tag) {
                let wordSize: Int
                switch entry.type {
                case 3, 8: wordSize = 2
                case 4, 5, 9, 10, 11, 13: wordSize = 4
                case 12: wordSize = 8
                default: wordSize = 1
                }
                var value = entry.value
                if tiff.little, wordSize > 1 {
                    value = Data()
                    for offset in stride(from: 0, to: entry.value.count, by: wordSize) {
                        value.append(contentsOf: entry.value[offset..<offset + wordSize].reversed())
                    }
                }
                guard result[entry.tag] == nil else { throw Failure.unsupported }
                result[entry.tag] = encoded(entry.type, size: 2, little: false)
                    + encoded(entry.count, size: 4, little: false) + value
            }
            return result
        }
        let original = try fields(source)
        var generated = try fields(donor)
        let newDirectoryVersions = [
            Data([0, 1, 0, 0, 0, 4, 2, 2, 0, 0]),
            Data([0, 1, 0, 0, 0, 4, 2, 3, 0, 0])
        ]
        if case .matchedLocation = changes, original[0] == nil,
           let version = generated[0], newDirectoryVersions.contains(version) {
            // A newly created GPS directory may receive ImageIO's standard
            // version marker, including a legacy marker inherited from another
            // EXIF block. An existing camera version must still agree.
            generated.removeValue(forKey: 0)
        }
        guard original == generated else { throw Failure.unsupported }
    }

    /// The TIFF offsets in camera MakerNotes must remain relative to their
    /// original TIFF. HEIF uses the same EXIF directories without JPEG's APP1
    /// size limit; its container installs this merged block separately.
    static func mergeTIFF(source: Data, donor: Data, capacity: Int = 16 * 1024 * 1024,
                          managedRootTags: Set<Int> = [0x013b, 0x8298],
                          gpsChanges: ExifNumericPreservation.GPSChanges? = nil) throws -> Data {
        guard source.count <= capacity, donor.count <= capacity else { throw Failure.tooLarge }
        let original=try TIFF(source),generated=try TIFF(donor)
        let currentOriginalRoot = try original.directory(original.read(4, 4))
        let base=try ownedBase(original) ?? pristineBase(original),parsedBase=try TIFF(base)
        let originalRoot=try parsedBase.directory(parsedBase.read(4,4)),donorRoot=try generated.directory(generated.read(4,4))
        // Clearing the final native managed fields needs no replacement GPS
        // directory, root allocation or private footer. The cleaned base already
        // has the correct root and preserves every unmanaged byte at its original
        // offset. In particular, a full APP1 must remain clearable without growing.
        let writtenFields = currentOriginalRoot.entries.filter {
            [0x013b, 0x8298].contains($0.tag) && !managedRootTags.contains($0.tag)
        } + donorRoot.entries.filter { managedRootTags.contains($0.tag) && [0x013b, 0x8298].contains($0.tag) }
        let keepsOriginalGPS: Bool
        if case .some(.none) = gpsChanges { keepsOriginalGPS = true } else { keepsOriginalGPS = false }
        let gpsTree = keepsOriginalGPS ? original : generated
        let gpsRoot = keepsOriginalGPS ? currentOriginalRoot : donorRoot
        let gpsEntry = gpsRoot.entries.first { $0.tag == 0x8825 }
        if writtenFields.isEmpty, gpsEntry == nil {
            guard base.count <= capacity else { throw Failure.tooLarge }
            return base
        }
        var output=base
        func append(_ data:Data) throws -> Int {
            let padding=output.count%2
            guard data.count<=capacity-footerSize-padding,output.count<=capacity-footerSize-padding-data.count else {throw Failure.tooLarge}
            if padding != 0 {output.append(0)}
            let offset=output.count;output.append(data);return offset
        }
        func adopt(_ entry:Entry, little: Bool? = nil) throws -> Data {
            var payload=entry.value
            if original.little != (little ?? generated.little) {
                let wordSize:Int
                switch entry.type {case 3,8:wordSize=2;case 4,5,9,10,11,13:wordSize=4;case 12:wordSize=8;default:wordSize=1}
                if wordSize>1 {var converted=Data();for n in stride(from:0,to:payload.count,by:wordSize){converted.append(contentsOf:payload[n..<n+wordSize].reversed())};payload=converted}
            }
            let slot:Data
            if payload.count<=4 {slot=payload+Data(count:4-payload.count)}
            else {slot=encoded(try append(payload),size:4,little:original.little)}
            return encoded(entry.tag,size:2,little:original.little)+encoded(entry.type,size:2,little:original.little)+encoded(entry.count,size:4,little:original.little)+slot
        }
        var root=originalRoot.entries.map{($0.tag,$0.bytes)}
        for entry in writtenFields {
            guard entry.type==2 else {throw Failure.unsupported}
            root.append((entry.tag,try adopt(entry,
                little: managedRootTags.contains(entry.tag) ? generated.little : original.little)))
        }
        if let gps = gpsEntry {
            guard gps.type == 4 || (keepsOriginalGPS && gps.type == 13), gps.count == 1 else {throw Failure.unsupported}
            let directory=try gpsTree.directory(gpsTree.integer(gps))
            guard directory.next==0,!directory.entries.contains(where:{[0x8769,0x8825,0xa005,0x014a].contains($0.tag)}) else {throw Failure.unsupported}
            var entries:[Data]=[]
            for entry in directory.entries {entries.append(try adopt(entry, little: gpsTree.little))}
            var table=encoded(entries.count,size:2,little:original.little)
            entries.forEach{table.append($0)};table.append(Data(count:4))
            let offset=try append(table)
            root.append((0x8825,encoded(0x8825,size:2,little:original.little)+encoded(4,size:2,little:original.little)+encoded(1,size:4,little:original.little)+encoded(offset,size:4,little:original.little)))
        }
        root.sort{$0.0<$1.0}
        var table=encoded(root.count,size:2,little:original.little)
        root.forEach{table.append($0.1)};table.append(encoded(originalRoot.next,size:4,little:original.little))
        let rootOffset=try append(table)
        output.replaceSubrange(4..<8,with:encoded(rootOffset,size:4,little:original.little))
        let completeHash=hash(output)
        output.append(magic);output.append(encoded(base.count,size:4,little:false));output.append(encoded(try parsedBase.read(4,4),size:4,little:false));output.append(hash(base));output.append(completeHash)
        guard output.count<=capacity else {throw Failure.tooLarge}
        return output
    }
}

/// JPEG HDR/MPO uses an MPF index alongside its encoded images. Metadata edits
/// move the images; rebuild only index sizes/offsets and retain the source index
/// attributes, dependencies, gain map, and every compressed image byte.
enum JPEGMultiPicturePreservation {
    private typealias Failure = PhotoLibraryImagePreservation.ReplacementError
    struct Frame {
        let range: Range<Int>
        let encoded: Data
        let mpf: Range<Int>?
    }
    private struct Index {
        let segment: Range<Int>
        let base: Int
        let little: Bool
        let entries: [Int]
        let imageOffsets: [Int]
    }

    static func isJPEG(_ data: Data) -> Bool { data.starts(with: [0xff, 0xd8]) }

    private static func frame(_ bytes: [UInt8], at start: Int) throws -> Frame {
        guard start >= 0, start <= bytes.count - 4,
              bytes[start] == 0xff, bytes[start + 1] == 0xd8 else { throw Failure.imageDataChanged }
        var output = Data([0xff, 0xd8]), cursor = start + 2
        var mpf: Range<Int>?
        while cursor < bytes.count {
            let markerStart = cursor
            guard bytes[cursor] == 0xff else { throw Failure.imageDataChanged }
            while cursor < bytes.count && bytes[cursor] == 0xff { cursor += 1 }
            guard cursor < bytes.count else { throw Failure.imageDataChanged }
            let marker = bytes[cursor]; cursor += 1
            if marker == 0xd9 {
                output.append(contentsOf: [0xff, 0xd9])
                return Frame(range: start..<cursor, encoded: output, mpf: mpf)
            }
            guard marker != 0xd8, marker != 0x00, !(0xd0...0xd7).contains(marker) else { throw Failure.imageDataChanged }
            if marker == 0x01 { output.append(contentsOf: bytes[markerStart..<cursor]); continue }
            guard cursor <= bytes.count - 2 else { throw Failure.imageDataChanged }
            let length = Int(bytes[cursor]) * 256 + Int(bytes[cursor + 1])
            guard length >= 2, length <= bytes.count - cursor else { throw Failure.imageDataChanged }
            let end = cursor + length
            if marker == 0xe2, length >= 6,
               bytes[(cursor + 2)..<(cursor + 6)].elementsEqual([0x4d, 0x50, 0x46, 0]) {
                guard mpf == nil else { throw Failure.imageDataChanged }
                mpf = (cursor + 2)..<end
            }
            if !(0xe0...0xef).contains(marker) && marker != 0xfe {
                output.append(contentsOf: bytes[markerStart..<end])
            }
            cursor = end
            if marker == 0xda {
                let scan = cursor
                while cursor + 1 < bytes.count {
                    if bytes[cursor] != 0xff { cursor += 1; continue }
                    var next = cursor + 1
                    while next < bytes.count && bytes[next] == 0xff { next += 1 }
                    guard next < bytes.count else { throw Failure.imageDataChanged }
                    if bytes[next] == 0x00 || (0xd0...0xd7).contains(bytes[next]) { cursor = next + 1; continue }
                    break
                }
                output.append(contentsOf: bytes[scan..<cursor])
            }
        }
        throw Failure.imageDataChanged
    }

    private static func index(_ bytes: [UInt8], frame: Frame) throws -> Index? {
        guard let payload = frame.mpf else { return nil }
        let base = payload.lowerBound + 4, limit = payload.upperBound
        guard base <= limit - 8 else { throw Failure.imageDataChanged }
        let little = bytes[base] == 0x49 && bytes[base + 1] == 0x49
        guard little || (bytes[base] == 0x4d && bytes[base + 1] == 0x4d) else { throw Failure.imageDataChanged }
        func number(_ at: Int, _ size: Int) throws -> Int {
            guard at >= base, at <= limit - size else { throw Failure.imageDataChanged }
            return (0..<size).reduce(0) { $0 | (Int(bytes[at + $1]) << (8 * (little ? $1 : size - 1 - $1))) }
        }
        guard try number(base + 2, 2) == 42 else { throw Failure.imageDataChanged }
        let ifd = base + (try number(base + 4, 4)), count = try number(ifd, 2)
        guard count <= (limit - ifd - 6) / 12 else { throw Failure.imageDataChanged }
        var numberOfImages: Int?, entryStart: Int?, entryBytes: Int?
        for i in 0..<count {
            let e = ifd + 2 + i * 12, tag = try number(e, 2)
            if tag == 0xb001 {
                guard numberOfImages == nil, try number(e + 2, 2) == 4,
                      try number(e + 4, 4) == 1 else { throw Failure.imageDataChanged }
                numberOfImages = try number(e + 8, 4)
            } else if tag == 0xb002 {
                guard entryStart == nil, try number(e + 2, 2) == 7 else { throw Failure.imageDataChanged }
                entryBytes = try number(e + 4, 4); entryStart = base + (try number(e + 8, 4))
            }
        }
        guard let n = numberOfImages, n > 0, n <= 4095,
              let first = entryStart, let size = entryBytes, size == n * 16,
              first >= ifd + 2 + count * 12 + 4, first <= limit - size else { throw Failure.imageDataChanged }
        let entries = (0..<n).map { first + $0 * 16 }
        var offsets: [Int] = []
        for (i, e) in entries.enumerated() {
            let attributes = try number(e, 4), offset = try number(e + 8, 4)
            guard attributes & 0x07000000 == 0, (i == 0) == (offset == 0) else { throw Failure.imageDataChanged }
            offsets.append(i == 0 ? 0 : base + offset)
        }
        return Index(segment: (payload.lowerBound - 4)..<limit, base: base,
            little: little, entries: entries, imageOffsets: offsets)
    }

    private static func frames(_ bytes: [UInt8]) throws -> (frames: [Frame], index: Index?) {
        let first = try frame(bytes, at: 0), mpf = try index(bytes, frame: first)
        var result = [first]
        if let mpf {
            // Camera files may contain arbitrary alignment/storage bytes between
            // images. Only the MP index identifies the next image; scanning for
            // SOI or skipping zeroes can mistake that opaque data for an image.
            let offsets = mpf.imageOffsets.sorted()
            guard Set(offsets).count == offsets.count, offsets.first == 0 else {
                throw Failure.imageDataChanged
            }
            for offset in offsets.dropFirst() {
                guard offset >= result.last!.range.upperBound else { throw Failure.imageDataChanged }
                result.append(try frame(bytes, at: offset))
            }
        }
        return (result, mpf)
    }

    /// ImageIO cannot copy some valid camera HDR JPEG containers. Use only the
    /// primary JPEG as a metadata donor, then put its metadata into the original
    /// container. No decoded image, gain map, inter-image data, or tail is used
    /// from the donor. The normal EXIF and full-image checks still run afterward.
    static func writeMetadataIfMultiPicture(sourceURL: URL, outputURL: URL,
                                            metadata: CGImageMetadata,
                                            excludingGPS: Bool) throws -> Bool {
        let original = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard isJPEG(original) else { return false }
        let parsed = try frames([UInt8](original))
        guard let index = parsed.index else { return false }
        // Even contiguous MPF images can have opaque camera data after the
        // final JPEG. ImageIO may discard that tail or alter auxiliary metadata
        // when copying the whole container. Use a primary-only metadata donor
        // for every MPF file and retain the original complete image container.
        var primary = original.subdata(in: parsed.frames[0].range)
        primary.removeSubrange(index.segment)
        guard let source = CGImageSourceCreateWithData(primary as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let destination = CGImageDestinationCreateWithURL(
                outputURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.imageDataChanged
        }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata,
            kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: excludingGPS
        ]
        var error: Unmanaged<CFError>?
        let copied = CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error)
        _ = error?.takeRetainedValue()
        guard copied else { throw Failure.imageDataChanged }
        try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL: sourceURL, metadataURL: outputURL,
            replacingXMPWith: metadata)
        return true
    }

    static func imagePayloads(_ data: Data) throws -> [Data] {
        try frames([UInt8](data)).frames.map(\.encoded)
    }

    static func preserve(sourceURL: URL, outputURL: URL) throws {
        let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard isJPEG(source) else { return }
        var output = try Data(contentsOf: outputURL)
        try preserve(source: source, output: &output)
        try output.write(to: outputURL, options: .atomic)
    }

    static func preserve(source: Data, output: inout Data) throws {
        let before = try frames([UInt8](source))
        let afterPrimary = try frame([UInt8](output), at: 0)
        // Metadata changes shift the MP index's offsets. Establish that the
        // entire original tail, including all images and opaque gaps, is still
        // byte-identical before repairing those offsets. Never search the tail.
        guard before.frames[0].encoded == afterPrimary.encoded,
              source.suffix(from: before.frames[0].range.upperBound)
                == output.suffix(from: afterPrimary.range.upperBound) else { throw Failure.imageDataChanged }
        // Clearing fields that were absent must remain a byte-exact no-op.
        if source == output { return }
        let afterIndex = try index([UInt8](output), frame: afterPrimary)
        guard let original = before.index else {
            guard afterIndex == nil else { throw Failure.imageDataChanged }; return
        }
        guard let rewritten = afterIndex else { throw Failure.imageDataChanged }
        // Source entry offsets establish the mapping. Camera primary-size hints
        // may be stale; real JPEG marker boundaries determine the new sizes.
        let starts = before.frames.map { $0.range.lowerBound }
        let mapping = try original.imageOffsets.map { offset -> Int in
            guard let i = starts.firstIndex(of: offset) else { throw Failure.imageDataChanged }; return i
        }
        guard Set(mapping).count == before.frames.count else { throw Failure.imageDataChanged }
        var updated = output
        updated.replaceSubrange(rewritten.segment, with: source.subdata(in: original.segment))
        let finalPrimary = try frame([UInt8](updated), at: 0)
        guard let finalIndex = try index([UInt8](updated), frame: finalPrimary) else { throw Failure.imageDataChanged }
        let shift = finalPrimary.range.upperBound - before.frames[0].range.upperBound
        for (i, entry) in finalIndex.entries.enumerated() {
            let frame = before.frames[mapping[i]]
            let values = [i == 0 ? finalPrimary.range.count : frame.range.count,
                          i == 0 ? 0 : frame.range.lowerBound + shift - finalIndex.base]
            for (j, value) in values.enumerated() {
                guard value >= 0, value <= Int(UInt32.max) else { throw Failure.imageDataChanged }
                for byte in 0..<4 {
                    updated[entry + 4 + j * 4 + byte] = UInt8(truncatingIfNeeded:
                        value >> (8 * (finalIndex.little ? byte : 3 - byte)))
                }
            }
        }
        guard try frames([UInt8](updated)).frames.map(\.encoded) == before.frames.map(\.encoded) else {
            throw Failure.imageDataChanged
        }
        output = updated
    }
}
