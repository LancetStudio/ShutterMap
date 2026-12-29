import CoreTransferable
import Photos
import PhotosUI
import SwiftUI
#if DEBUG
import notify
#endif
import UniformTypeIdentifiers
#if DEBUG
import ImageIO
#endif

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One explanation per matching batch. Its preference affects this app's
/// explanation only; PhotoKit still owns every system deletion confirmation.
@MainActor
final class PhotoReplacementNotice: ObservableObject {
    enum Purpose: CaseIterable {
        case matching, clearing
        var preferenceKey: String {
            switch self {
            case .matching: "skipPhotoReplacementExplanation"
            case .clearing: "skipPhotoClearReplacementExplanation"
            }
        }
    }
    struct Request: Identifiable {
        let id: UUID
        let purpose: Purpose
    }
    static let preferenceKey = Purpose.matching.preferenceKey
    @Published private(set) var request: Request?
    private let defaults: UserDefaults
    private var presenterIsActive = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingPurpose: Purpose = .matching
    @Published private(set) var pendingID: UUID?
    private var pendingBatch: UUID?
    private var approvedBatch: UUID?
    private var declinedBatch: UUID?
    private var choice: (proceed: Bool, skipNextTime: Bool)?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func restorePrompts(defaults: UserDefaults = .standard) {
        for purpose in Purpose.allCases { defaults.removeObject(forKey: purpose.preferenceKey) }
    }

    func wasDeclined(batch: UUID) -> Bool { declinedBatch == batch }

    func sheetItem(for id: UUID) -> Binding<Request?> {
        Binding(get: { self.request?.id == id ? self.request : nil }, set: { newValue in
            if newValue == nil, self.request?.id == id { self.request = nil }
        })
    }

    func setPresenterActive(_ active: Bool) {
        presenterIsActive = active
        if !active { cancelPending() }
    }

    func confirm(batch: UUID, purpose: Purpose = .matching) async throws {
        try Task.checkCancellation()
        if declinedBatch == batch { throw CancellationError() }
        if approvedBatch == batch || defaults.bool(forKey: purpose.preferenceKey) { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled, continuation == nil else {
                    waiting.resume(throwing: CancellationError())
                    return
                }
                guard presenterIsActive else {
                    declinedBatch = batch
                    waiting.resume(throwing: CancellationError())
                    return
                }
                continuation = waiting
                pendingID = id
                pendingBatch = batch
                pendingPurpose = purpose
                choice = nil
                request = Request(id: id, purpose: purpose)
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in self.cancelPending(id: id) }
        }
    }

    func choose(_ id: UUID, proceed: Bool, skipNextTime: Bool = false) {
        guard request?.id == id else { return }
        choice = (proceed, skipNextTime)
        request = nil
        // Resume only after the app sheet has closed, so the system prompt
        // never competes with a sheet that is still being dismissed.
    }

    func finishDismissal(of id: UUID) {
        guard pendingID == id, let waiting = continuation else { return }
        let accepted = choice?.proceed == true
        if accepted {
            approvedBatch = pendingBatch
            if choice?.skipNextTime == true { defaults.set(true, forKey: pendingPurpose.preferenceKey) }
        } else { declinedBatch = pendingBatch }
        continuation = nil
        pendingID = nil
        pendingBatch = nil
        choice = nil
        request = nil
        if accepted { waiting.resume() }
        else { waiting.resume(throwing: CancellationError()) }
    }

    func cancelPending(id: UUID? = nil) {
        guard let pendingID, id == nil || id == pendingID else { return }
        choice = (false, false)
        finishDismissal(of: pendingID)
    }
}

private struct PhotoReplacementNoticeView: View {
    @ObservedObject var notice: PhotoReplacementNotice
    let request: PhotoReplacementNotice.Request
    private var purpose: PhotoReplacementNotice.Purpose { request.purpose }
    @State private var skipNextTime = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(purpose == .clearing ? L10n.text("清除信息前需替换图库原件") : L10n.text("替换图库照片前")).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("photos.replacement-notice.title")
                    explanation
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(isOn: $skipNextTime) {
                            Text("以后不再显示本应用说明")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("photos.replacement-notice.skip")
                        Text(purpose == .clearing ? L10n.text("此设置只隐藏应用内说明。删除确认由系统管理。")
                             : L10n.text("仅关闭本应用说明；系统仍会对每批替换请求确认一次。"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealHeight: 360, maxHeight: 420)
            .accessibilityIdentifier("photos.replacement-notice.scroll")

            noticeActions
                .controlSize(.large)
        }
        .padding(24)
        .frame(idealWidth: 440, maxWidth: 520)
        .presentationSizing(.fitted)
        #if os(iOS)
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.height(480), .large])
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        #endif
    }

    @ViewBuilder
    private var noticeActions: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stackedNoticeActions
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    cancelButton.fixedSize()
                    continueButton.fixedSize()
                }
                stackedNoticeActions
            }
        }
    }

    private var stackedNoticeActions: some View {
        VStack(spacing: 12) {
            cancelButton.frame(maxWidth: .infinity)
            continueButton.frame(maxWidth: .infinity)
        }
    }

    private var cancelButton: some View {
        Button("取消", role: .cancel) { notice.choose(request.id, proceed: false) }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("photos.replacement-notice.cancel")
    }

    private var continueButton: some View {
        Button("继续") { notice.choose(request.id, proceed: true, skipNextTime: skipNextTime) }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("photos.replacement-notice.continue")
    }

    private var explanation: some View {
        Text(purpose == .clearing
            ? L10n.text("清除这些信息需要在图库中新建副本并删除原件。替换后，人物标注、回忆归属和编辑历史无法保留。\n\n系统可能要求确认删除原件。取消会停止后续替换。")
            : L10n.text("1. 你开启了写入信息。这些图库照片或视频需要新建一份，再删除原片，才能完成替换。\n\n2. 替换时无法保留原片的人物标注、回忆归属和编辑历史。\n\n3. 准备完成后，整批项目会一起替换。每批只需在系统弹窗中确认一次；点“删除”完成替换。\n\n4. 关闭全部写入开关时，仅更新图库位置，无需删除原片。"))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ImportedMediaFile: Transferable, Sendable {
    let url: URL
    let sourceName: String
    /// Retains the provider-owned staging batch until the selected batch has
    /// adopted the file. Each provider callback receives its own registry, so
    /// a cancelled or stalled Photos request can never route a late file into
    /// a newer picker batch.
    private let providerLeaseRegistry: PhotoLibraryTemporaryFileRegistry?

    fileprivate init(
        url: URL,
        sourceName: String,
        providerLeaseRegistry: PhotoLibraryTemporaryFileRegistry? = nil
    ) {
        self.url = url
        self.sourceName = sourceName
        self.providerLeaseRegistry = providerLeaseRegistry
    }

    static func prepareImportDirectory(
        for registry: PhotoLibraryTemporaryFileRegistry
    ) throws {
        try registry.prepareBatchDirectory()
    }

    static func metadataOnlyPlaceholder(originalName: String, directory: URL? = nil) -> ImportedMediaFile {
        let safeName = URL(fileURLWithPath: originalName).lastPathComponent
        if let directory {
            return ImportedMediaFile(url: directory.appendingPathComponent("\(UUID().uuidString)-\(safeName)"),
                                     sourceName: safeName)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-PhotosMetadata", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safeName)
        return ImportedMediaFile(url: url, sourceName: safeName)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .rawImage) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try importFile(received.file, fallbackName: L10n.text("RAW 照片"))
        }
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try importFile(received.file, fallbackName: L10n.text("照片"))
        }
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try importFile(received.file, fallbackName: L10n.text("视频"))
        }
    }

    private static func importFile(_ source: URL, fallbackName: String) throws -> ImportedMediaFile {
        let providerName = source.lastPathComponent.isEmpty
            ? fallbackName
            : source.lastPathComponent
        let originalName = normalizedProviderName(providerName)
        let providerLeaseRegistry = PhotoLibraryTemporaryFileRegistry()
        try providerLeaseRegistry.prepareBatchDirectory()
        return try providerLeaseRegistry.importFile(
            from: source,
            originalName: originalName,
            providerLeaseRegistry: providerLeaseRegistry
        )
    }

    private static func normalizedProviderName(_ name: String) -> String {
        guard name.count > 37 else { return name }
        let prefix = String(name.prefix(36))
        let separatorIndex = name.index(name.startIndex, offsetBy: 36)
        guard UUID(uuidString: prefix) != nil,
              name[separatorIndex] == "-" else { return name }
        let candidate = String(name[name.index(after: separatorIndex)...])
        return candidate.isEmpty ? name : candidate
    }

    fileprivate func adopted(
        by registry: PhotoLibraryTemporaryFileRegistry
    ) throws -> ImportedMediaFile {
        guard let providerLeaseRegistry else { return self }
        let destination = try registry.moveFileIntoBatch(
            from: url,
            originalName: sourceName,
            sourceRegistry: providerLeaseRegistry
        )
        return ImportedMediaFile(url: destination, sourceName: sourceName)
    }
}

private struct PhotoLibraryAssetInfo: Sendable {
    let captureDate: Date?
    let modificationDate: Date?
    let mediaKind: TaggedMediaKind
    let originalFilename: String?
}

enum PhotoLibraryMetadataFallbackPolicy {
    static func placeholderName(
        originalFilename: String?,
        mediaKind: TaggedMediaKind
    ) -> String? {
        if let originalFilename {
            let name = URL(fileURLWithPath: originalFilename).lastPathComponent
            if !name.isEmpty { return name }
        }
        switch mediaKind {
        case .photo:
            return L10n.text("照片")
        case .video:
            return L10n.text("视频")
        case .rawPhoto:
            // A RAW XMP must retain the camera filename stem. Without the
            // original name we must not invent a misleading sidecar name.
            return nil
        }
    }
}

enum PhotoLibraryResourceRole: Equatable {
    case photo
    case video
    case other
}

struct PhotoLibraryResourceDescriptor: Equatable {
    let originalFilename: String
    let uniformTypeIdentifier: String
    let assetResourceType: PHAssetResourceType
    let role: PhotoLibraryResourceRole
}

enum PhotoLibraryResourceFilenamePolicy {
    static func preferredFilename(
        mediaKind: TaggedMediaKind,
        resources: [PhotoLibraryResourceDescriptor]
    ) -> String? {
        let candidates = resources.filter {
            !$0.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !candidates.isEmpty else { return nil }

        let exactCandidates = candidates.filter {
            inferredMediaKind(for: $0) == mediaKind
        }
        if let exact = exactCandidates.first(where: {
            isPrimaryOriginalResource($0, for: mediaKind)
        }) {
            return exact.originalFilename
        }
        if let exact = exactCandidates.first {
            return exact.originalFilename
        }

        // A RAW sidecar must use the camera RAW filename. A generic photo
        // resource is not a safe fallback because it may only be a JPEG/HEIC
        // preview with a different basename.
        if mediaKind == .rawPhoto { return nil }

        let expectedRole: PhotoLibraryResourceRole = mediaKind == .video ? .video : .photo
        let roleCandidates = candidates.filter { $0.role == expectedRole }
        if let primaryOriginal = roleCandidates.first(where: {
            isPrimaryOriginalResource($0, for: mediaKind)
        }) {
            return primaryOriginal.originalFilename
        }
        return roleCandidates.first?.originalFilename
    }

    private static func isPrimaryOriginalResource(
        _ resource: PhotoLibraryResourceDescriptor,
        for mediaKind: TaggedMediaKind
    ) -> Bool {
        switch mediaKind {
        case .photo, .rawPhoto:
            // PhotoKit defines `.photo` as the asset's original photo data;
            // full-size, alternate, and adjustment resources are derived or
            // secondary representations whose filenames may be generated.
            return resource.assetResourceType == .photo
        case .video:
            return resource.assetResourceType == .video
        }
    }

    private static func inferredMediaKind(
        for resource: PhotoLibraryResourceDescriptor
    ) -> TaggedMediaKind? {
        if let kind = TaggedMediaKind.infer(
            from: URL(fileURLWithPath: resource.originalFilename)
        ) {
            return kind
        }
        guard let type = UTType(resource.uniformTypeIdentifier) else { return nil }
        if type.conforms(to: .rawImage) { return .rawPhoto }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .image) { return .photo }
        return nil
    }
}

enum PhotoLibraryContentTypePolicy {
    static func mediaKind(for contentTypes: [UTType]) -> TaggedMediaKind? {
        let inferred = contentTypes.compactMap { type -> TaggedMediaKind? in
            guard let ext = type.preferredFilenameExtension else { return nil }
            return TaggedMediaKind.infer(
                from: URL(fileURLWithPath: "selected.\(ext)")
            )
        }
        if inferred.contains(.rawPhoto) { return .rawPhoto }
        if inferred.contains(.video) { return .video }
        if inferred.contains(.photo) { return .photo }

        if contentTypes.contains(where: { $0.conforms(to: .rawImage) }) {
            return .rawPhoto
        }
        if contentTypes.contains(where: { $0.conforms(to: .movie) }) {
            return .video
        }
        if contentTypes.contains(where: { $0.conforms(to: .image) }) {
            return .photo
        }
        return nil
    }
}

enum PhotoLibraryTransferIssue: Equatable, Hashable, Sendable {
    case metadataOnlyVideo
    case cloudAssetUnavailable
    case missingResource
    case permissionDenied
    case unreadableMedia
}

enum PhotoLibraryTransferIssuePolicy {
    static func issue(for error: Error) -> PhotoLibraryTransferIssue {
        issue(for: error as NSError, depth: 0)
    }

    private static func issue(
        for error: NSError,
        depth: Int
    ) -> PhotoLibraryTransferIssue {
        if error.domain == PHPhotosErrorDomain {
            switch error.code {
            case PHPhotosError.networkAccessRequired.rawValue,
                 PHPhotosError.networkError.rawValue:
                return .cloudAssetUnavailable
            case PHPhotosError.missingResource.rawValue:
                // A missing Photos resource is not proof of an in-progress
                // iCloud download. Keep it separate so the UI does not send
                // the user to wait for a sync that may already be complete.
                return .missingResource
            case PHPhotosError.accessRestricted.rawValue,
                 PHPhotosError.accessUserDenied.rawValue:
                return .permissionDenied
            default:
                break
            }
        }
        if depth < 3,
           let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying !== error {
            return issue(for: underlying, depth: depth + 1)
        }
        return .unreadableMedia
    }
}

enum PhotoLibraryOutputAvailabilityPolicy {
    static func copyUnavailableForMetadataFallback(
        mediaKind: TaggedMediaKind
    ) -> Bool {
        mediaKind != .rawPhoto
    }

    static func requiresLocationOnlyUpdate(
        mediaKind: TaggedMediaKind?,
        copyUnavailableWithoutReselection: Bool
    ) -> Bool {
        copyUnavailableWithoutReselection
            || mediaKind == .rawPhoto
            || mediaKind == .video
    }
}

enum PhotoLibrarySelectionRefreshPolicy {
    static func restoredAssetIdentifiers(afterUndo report: PhotoEditUndoBatch.Report) -> Set<String> {
        Set(report.restoredLibraryVersions.keys).union(report.libraryIdentifierChanges.values)
    }

    static func invalidateVideoCache(mediaKind: TaggedMediaKind, sourceURL: URL,
                                     registry: PhotoLibraryTemporaryFileRegistry) -> Bool {
        guard mediaKind == .video else { return false }
        registry.remove([sourceURL])
        registry.register(sourceURL)
        return true
    }
    static func needsPhotoBytes(mediaKind: TaggedMediaKind, hasCachedFile: Bool,
                                copyUnavailable: Bool) -> Bool {
        mediaKind == .photo && hasCachedFile && !copyUnavailable
    }

    static func allowsProviderOnlyCopy(hasLibraryVersion: Bool, hasReadableProviderFile: Bool,
                                      mediaKind: TaggedMediaKind) -> Bool {
        !hasLibraryVersion && hasReadableProviderFile && mediaKind != .rawPhoto
    }
}

private struct LibraryTransferResult: Sendable {
    let index: Int
    let imported: ImportedMediaFile?
    let assetIdentifier: String?
    let captureDate: Date?
    let mediaKind: TaggedMediaKind?
    let originalFilename: String?
    let availabilityIssue: PhotoLibraryTransferIssue?
    let copyUnavailableWithoutReselection: Bool
}

struct PhotoLibraryPreflightFailure: Identifiable, Equatable {
    let id: Int
    let sourceName: String
    let issue: PhotoLibraryTransferIssue
}

enum PhotoLibraryImportDirectoryStore {
    static let maximumBatchAge: TimeInterval = 24 * 60 * 60
    private static let rootDirectoryName = "ShutterMap-PhotosPicker"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var activeBatchDirectories: Set<URL> = []

    static func batchDirectory(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        batchID: UUID = UUID()
    ) -> URL {
        rootDirectory(temporaryDirectory: temporaryDirectory)
            .appendingPathComponent(batchID.uuidString, isDirectory: true)
            .standardizedFileURL
    }

    static func registerActiveBatch(_ directory: URL) {
        lock.lock()
        activeBatchDirectories.insert(directory.standardizedFileURL)
        lock.unlock()
    }

    static func isBatchActive(_ directory: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeBatchDirectories.contains(directory.standardizedFileURL)
    }

    static func prepareBatchDirectory(
        _ directory: URL,
        now: Date = Date(),
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws {
        let root = rootDirectory(temporaryDirectory: temporaryDirectory)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        removeStaleBatchDirectories(
            olderThan: now.addingTimeInterval(-maximumBatchAge),
            temporaryDirectory: temporaryDirectory
        )
        guard isDirectBatchDirectory(directory, under: root) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
    }

    static func releaseAndRemoveBatch(
        _ directory: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        let standardized = directory.standardizedFileURL
        lock.lock()
        activeBatchDirectories.remove(standardized)
        lock.unlock()
        removeBatchDirectory(
            standardized,
            temporaryDirectory: temporaryDirectory
        )
    }

    static func removeBatchDirectory(
        _ directory: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        let root = rootDirectory(temporaryDirectory: temporaryDirectory)
        let standardized = directory.standardizedFileURL
        guard isDirectBatchDirectory(standardized, under: root) else { return }
        try? FileManager.default.removeItem(at: standardized)
    }

    static func removeStaleBatchDirectories(
        olderThan cutoff: Date,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        let root = rootDirectory(temporaryDirectory: temporaryDirectory)
        lock.lock()
        let active = activeBatchDirectories
        lock.unlock()
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .creationDateKey
        ]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        for child in children {
            let standardized = child.standardizedFileURL
            guard !active.contains(standardized),
                  isDirectBatchDirectory(standardized, under: root),
                  let values = try? standardized.resourceValues(forKeys: keys),
                  values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let creationDate = values.creationDate,
                  creationDate < cutoff else { continue }
            try? FileManager.default.removeItem(at: standardized)
        }
    }

    static func shouldRemoveStaleBatch(
        isActive: Bool,
        creationDate: Date?,
        cutoff: Date
    ) -> Bool {
        guard !isActive, let creationDate else { return false }
        return creationDate < cutoff
    }

    private static func rootDirectory(temporaryDirectory: URL) -> URL {
        temporaryDirectory.standardizedFileURL
            .appendingPathComponent(rootDirectoryName, isDirectory: true)
            .standardizedFileURL
    }

    private static func isDirectBatchDirectory(
        _ directory: URL,
        under root: URL
    ) -> Bool {
        directory.deletingLastPathComponent() == root
            && UUID(uuidString: directory.lastPathComponent) != nil
    }
}

final class PhotoLibraryTemporaryFileRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let removeFile: (URL) -> Void
    private let copyFile: (URL, URL) throws -> Void
    private var urls: Set<URL> = []
    private var isCancelled = false
    private var didReleaseBatchDirectory = false
    let batchDirectoryURL: URL
    private let temporaryDirectoryURL: URL

    init(
        batchDirectoryURL: URL = PhotoLibraryImportDirectoryStore.batchDirectory(),
        removeFile: @escaping (URL) -> Void = { url in
            try? FileManager.default.removeItem(at: url)
        },
        copyFile: @escaping (URL, URL) throws -> Void = { source, destination in
            try FileManager.default.copyItem(at: source, to: destination)
        }
    ) {
        self.batchDirectoryURL = batchDirectoryURL.standardizedFileURL
        temporaryDirectoryURL = self.batchDirectoryURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        self.removeFile = removeFile
        self.copyFile = copyFile
        PhotoLibraryImportDirectoryStore.registerActiveBatch(self.batchDirectoryURL)
    }

    deinit {
        // A macOS WindowGroup can release this final owner without clearing
        // the current tab's selection first. Keep that transition distinct
        // from ordinary tab changes, but never leave its active batch behind.
        cancelAndRemoveAll()
    }

    var registeredURLs: Set<URL> {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }

    func prepareBatchDirectory() throws {
        try PhotoLibraryImportDirectoryStore.prepareBatchDirectory(
            batchDirectoryURL,
            temporaryDirectory: temporaryDirectoryURL
        )
    }

    func register(_ url: URL?) {
        guard let url else { return }
        lock.lock()
        if isCancelled {
            lock.unlock()
            removeFile(url)
            PhotoLibraryImportDirectoryStore.removeBatchDirectory(
                batchDirectoryURL,
                temporaryDirectory: temporaryDirectoryURL
            )
            return
        }
        urls.insert(url)
        lock.unlock()
    }

    fileprivate func importFile(
        from source: URL,
        originalName: String,
        providerLeaseRegistry: PhotoLibraryTemporaryFileRegistry? = nil
    ) throws -> ImportedMediaFile {
        let destination = try copyFileIntoBatch(
            from: source,
            originalName: originalName
        )
        return ImportedMediaFile(
            url: destination,
            sourceName: URL(fileURLWithPath: originalName).lastPathComponent,
            providerLeaseRegistry: providerLeaseRegistry
        )
    }

    func moveFileIntoBatch(
        from source: URL,
        originalName: String,
        sourceRegistry: PhotoLibraryTemporaryFileRegistry
    ) throws -> URL {
        let safeName = URL(fileURLWithPath: originalName).lastPathComponent
        let destination = batchDirectoryURL
            .appendingPathComponent("\(UUID().uuidString)-\(safeName)")

        lock.lock()
        guard !isCancelled, !didReleaseBatchDirectory else {
            lock.unlock()
            throw CancellationError()
        }
        urls.insert(destination)
        lock.unlock()

        do {
            try FileManager.default.createDirectory(
                at: batchDirectoryURL,
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: source, to: destination)
            sourceRegistry.relinquish([source])

            lock.lock()
            let cancelled = isCancelled || didReleaseBatchDirectory
            lock.unlock()
            if cancelled {
                removeFile(destination)
                PhotoLibraryImportDirectoryStore.removeBatchDirectory(
                    batchDirectoryURL,
                    temporaryDirectory: temporaryDirectoryURL
                )
                throw CancellationError()
            }
            return destination
        } catch {
            removeFile(destination)
            lock.lock()
            urls.remove(destination)
            let cancelled = isCancelled || didReleaseBatchDirectory
            lock.unlock()
            if cancelled {
                PhotoLibraryImportDirectoryStore.removeBatchDirectory(
                    batchDirectoryURL,
                    temporaryDirectory: temporaryDirectoryURL
                )
            }
            throw error
        }
    }

    func copyFileIntoBatch(
        from source: URL,
        originalName: String
    ) throws -> URL {
        let safeName = URL(fileURLWithPath: originalName).lastPathComponent
        let destination = batchDirectoryURL
            .appendingPathComponent("\(UUID().uuidString)-\(safeName)")

        lock.lock()
        guard !isCancelled, !didReleaseBatchDirectory else {
            lock.unlock()
            throw CancellationError()
        }
        urls.insert(destination)
        lock.unlock()

        do {
            try FileManager.default.createDirectory(
                at: batchDirectoryURL,
                withIntermediateDirectories: true
            )
            try copyFile(source, destination)

            lock.lock()
            let cancelled = isCancelled || didReleaseBatchDirectory
            lock.unlock()
            if cancelled {
                removeFile(destination)
                PhotoLibraryImportDirectoryStore.removeBatchDirectory(
                    batchDirectoryURL,
                    temporaryDirectory: temporaryDirectoryURL
                )
                throw CancellationError()
            }
            return destination
        } catch {
            removeFile(destination)
            lock.lock()
            urls.remove(destination)
            let cancelled = isCancelled || didReleaseBatchDirectory
            lock.unlock()
            if cancelled {
                PhotoLibraryImportDirectoryStore.removeBatchDirectory(
                    batchDirectoryURL,
                    temporaryDirectory: temporaryDirectoryURL
                )
            }
            throw error
        }
    }

    func relinquish<S: Sequence>(_ urls: S) where S.Element == URL {
        lock.lock()
        self.urls.subtract(urls)
        lock.unlock()
    }

    func remove<S: Sequence>(_ urls: S) where S.Element == URL {
        lock.lock()
        let registeredURLs = urls.filter { self.urls.remove($0) != nil }
        lock.unlock()
        for url in registeredURLs {
            removeFile(url)
        }
    }

    func cancelAndRemoveAll() {
        lock.lock()
        isCancelled = true
        let registeredURLs = urls
        urls.removeAll()
        let shouldReleaseDirectory = !didReleaseBatchDirectory
        didReleaseBatchDirectory = true
        lock.unlock()
        for url in registeredURLs {
            removeFile(url)
        }
        if shouldReleaseDirectory {
            PhotoLibraryImportDirectoryStore.releaseAndRemoveBatch(
                batchDirectoryURL,
                temporaryDirectory: temporaryDirectoryURL
            )
        }
    }
}

private struct LibraryTransferCandidate: Sendable {
    let index: Int
    let item: PhotosPickerItem
    let assetIdentifier: String?
    let captureDate: Date?
    let mediaKind: TaggedMediaKind?
    let originalFilename: String?
    let temporaryFileRegistry: PhotoLibraryTemporaryFileRegistry

    func load() async throws -> LibraryTransferResult {
        try Task.checkCancellation()

        // Apple Photos RAW only needs the library asset identifier, capture
        // time, and original filename to match a point or create an XMP. Avoid
        // downloading a potentially large iCloud original when Photos already
        // exposes all three values.
        if mediaKind == .rawPhoto,
           captureDate != nil,
           let originalFilename {
            return try registeredResult(LibraryTransferResult(
                index: index,
                imported: .metadataOnlyPlaceholder(originalName: originalFilename),
                assetIdentifier: assetIdentifier,
                captureDate: captureDate,
                mediaKind: mediaKind,
                originalFilename: originalFilename,
                availabilityIssue: nil,
                copyUnavailableWithoutReselection: false
            ))
        }

        // A library update needs no video bytes. Keep the asset identifier for
        // an on-demand PhotoKit download if the user later exports a copy.
        if mediaKind == .video,
           assetIdentifier != nil,
           captureDate != nil,
           let originalFilename {
            return try registeredResult(LibraryTransferResult(
                index: index,
                imported: .metadataOnlyPlaceholder(originalName: originalFilename,
                    directory: temporaryFileRegistry.batchDirectoryURL),
                assetIdentifier: assetIdentifier,
                captureDate: captureDate,
                mediaKind: mediaKind,
                originalFilename: originalFilename,
                availabilityIssue: .metadataOnlyVideo,
                copyUnavailableWithoutReselection: false
            ))
        }

        let pickerMediaKind = PhotoLibraryContentTypePolicy.mediaKind(
            for: item.supportedContentTypes
        )
        let expectsImage = (mediaKind ?? pickerMediaKind).map { $0 != .video } ?? false

        var lastIssue: PhotoLibraryTransferIssue = .unreadableMedia
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                guard let providerFile = try await item.loadTransferable(
                    type: ImportedMediaFile.self
                ) else {
                    if attempt == 0 { continue }
                    break
                }
                let imported = try providerFile.adopted(
                    by: temporaryFileRegistry
                )
                guard !Task.isCancelled else {
                    temporaryFileRegistry.remove([imported.url])
                    throw CancellationError()
                }

                let contentKind = TaggedMediaKind.inferFromImageContent(
                    at: imported.url
                )
                if expectsImage, contentKind == nil {
                    lastIssue = .unreadableMedia
                    temporaryFileRegistry.remove([imported.url])
                    if attempt == 0 {
                        try await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                    break
                }

                guard let resolvedKind = contentKind
                    ?? mediaKind
                    ?? TaggedMediaKind.infer(from: imported.url) else {
                    temporaryFileRegistry.remove([imported.url])
                    return failureResult(issue: .unreadableMedia)
                }
                return try registeredResult(LibraryTransferResult(
                    index: index,
                    imported: imported,
                    assetIdentifier: assetIdentifier,
                    captureDate: captureDate,
                    mediaKind: resolvedKind,
                    originalFilename: originalFilename,
                    availabilityIssue: nil,
                    copyUnavailableWithoutReselection: false
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastIssue = PhotoLibraryTransferIssuePolicy.issue(for: error)
                if attempt == 0 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
            }
        }

        // A selected Photos asset can still be matched and have its library
        // location updated even when Photos did not materialize readable media
        // bytes. Keep the asset metadata and let the output stage report the
        // unavailable copy separately.
        if assetIdentifier != nil,
           captureDate != nil,
           let mediaKind,
           let placeholderName = PhotoLibraryMetadataFallbackPolicy.placeholderName(
               originalFilename: originalFilename,
               mediaKind: mediaKind
           ) {
            return try registeredResult(LibraryTransferResult(
                index: index,
                imported: .metadataOnlyPlaceholder(originalName: placeholderName),
                assetIdentifier: assetIdentifier,
                captureDate: captureDate,
                mediaKind: mediaKind,
                originalFilename: originalFilename,
                availabilityIssue: lastIssue,
                copyUnavailableWithoutReselection:
                    PhotoLibraryOutputAvailabilityPolicy
                        .copyUnavailableForMetadataFallback(mediaKind: mediaKind)
            ))
        }
        return failureResult(issue: lastIssue)
    }

    private func registeredResult(
        _ result: LibraryTransferResult
    ) throws -> LibraryTransferResult {
        // Ownership moves into the batch registry before the child returns.
        // If a sibling has already cancelled the batch, register removes the
        // late file immediately; otherwise cancellation cleanup owns it even
        // when the parent never consumes this child's result.
        temporaryFileRegistry.register(result.imported?.url)
        try Task.checkCancellation()
        return result
    }

    private func failureResult(
        issue: PhotoLibraryTransferIssue
    ) -> LibraryTransferResult {
        LibraryTransferResult(
            index: index,
            imported: nil,
            assetIdentifier: assetIdentifier,
            captureDate: captureDate,
            mediaKind: mediaKind,
            originalFilename: originalFilename,
            availabilityIssue: issue,
            copyUnavailableWithoutReselection: false
        )
    }
}

enum PhotoTaggerOutputPickerPresentationPolicy {
    private static let minimumMenuLabelCharacters = 16

    static func usesStaticValue(availableModeCount: Int) -> Bool {
        availableModeCount == 1
    }

    static func usesMenu(
        isCompact: Bool,
        isAccessibilitySize: Bool,
        labels: [String]
    ) -> Bool {
        isCompact
            || isAccessibilitySize
            || labels.contains { $0.count >= minimumMenuLabelCharacters }
    }
}

enum PhotoTaggerDefaultOutputSource: Equatable {
    case file
    case applePhotos(copyUnavailableWithoutReselection: Bool)
}

struct PhotoTaggerDefaultOutputItem: Equatable {
    let mediaKind: TaggedMediaKind?
    let source: PhotoTaggerDefaultOutputSource
}

enum PhotoTaggerDefaultOutputModePolicy {
    static func mode(
        for items: [PhotoTaggerDefaultOutputItem],
        preferred: PhotoOutputMode = .replace
    ) -> PhotoOutputMode {
        PhotoTaggerOutputGroupPolicy.defaultMode(for: items, preferred: preferred)
    }
}

enum PhotoTaggerOutputGroupPolicy {
    static func availableModes(for items: [PhotoTaggerDefaultOutputItem]) -> [PhotoOutputMode] {
        guard !items.isEmpty else { return PhotoOutputMode.allCases }
        let onlyFileRAW = items.allSatisfy {
            $0.mediaKind == .rawPhoto && $0.source == .file
        }
        if onlyFileRAW { return [.copy] }
        let onlyUnavailableLibraryMedia = items.allSatisfy {
            guard $0.mediaKind != .rawPhoto,
                  case .applePhotos(let unavailable) = $0.source else { return false }
            return unavailable
        }
        return onlyUnavailableLibraryMedia ? [.replace] : PhotoOutputMode.allCases
    }

    static func defaultMode(
        for items: [PhotoTaggerDefaultOutputItem],
        preferred: PhotoOutputMode = .replace
    ) -> PhotoOutputMode {
        let available = availableModes(for: items)
        return available.contains(preferred) ? preferred : available[0]
    }

    static func effectiveMode(
        requested: PhotoOutputMode,
        for item: PhotoTaggerDefaultOutputItem
    ) -> PhotoOutputMode {
        if item.mediaKind == .rawPhoto, item.source == .file { return .copy }
        return requested
    }

    static func outputDirectoriesByURL(
        modeByURL: [URL: PhotoOutputMode],
        copyDirectory: URL,
        replacementDirectory: URL
    ) -> [URL: URL] {
        modeByURL.mapValues { $0 == .copy ? copyDirectory : replacementDirectory }
    }
}

enum PhotoTaggerCopyOutputLabelKind: Equatable {
    case mediaCopies
    case mediaCopiesWithMatchOnlyMedia
    case matchOnlyMedia
    case xmpSidecars
    case xmpAndMediaCopies
    case xmpAndMediaCopiesWithMatchOnlyMedia
    case xmpWithMatchOnlyMedia
}

enum PhotoTaggerCopyOutputLabelPolicy {
    static func kind(
        for items: [PhotoTaggerDefaultOutputItem]
    ) -> PhotoTaggerCopyOutputLabelKind {
        let hasRAW = items.contains(where: { $0.mediaKind == .rawPhoto })
        let nonRAWItems = items.filter { $0.mediaKind != .rawPhoto }
        let hasMediaCopy = nonRAWItems.contains { item in
            switch item.source {
            case .file:
                return true
            case .applePhotos(let copyUnavailableWithoutReselection):
                return !copyUnavailableWithoutReselection
            }
        }
        let hasMatchOnlyMedia = nonRAWItems.contains { item in
            guard case .applePhotos(let copyUnavailable) = item.source else {
                return false
            }
            return copyUnavailable
        }

        if !hasRAW {
            if hasMediaCopy && hasMatchOnlyMedia {
                return .mediaCopiesWithMatchOnlyMedia
            }
            return hasMatchOnlyMedia ? .matchOnlyMedia : .mediaCopies
        }
        guard !nonRAWItems.isEmpty else { return .xmpSidecars }
        if hasMediaCopy && hasMatchOnlyMedia {
            return .xmpAndMediaCopiesWithMatchOnlyMedia
        }
        return hasMediaCopy ? .xmpAndMediaCopies : .xmpWithMatchOnlyMedia
    }
}

enum PhotoTaggerReplaceOutputLabelKind: Equatable {
    case originalFiles
    case applePhotos
    case libraryLocation
    case filesAndApplePhotos
}

enum PhotoTaggerReplaceOutputLabelPolicy {
    static func kind(
        for items: [PhotoTaggerDefaultOutputItem]
    ) -> PhotoTaggerReplaceOutputLabelKind {
        let hasFiles = items.contains { item in
            if case .file = item.source { return true }
            return false
        }
        let applePhotosItems = items.filter { item in
            if case .applePhotos = item.source { return true }
            return false
        }

        guard !applePhotosItems.isEmpty else { return .originalFiles }
        if hasFiles { return .filesAndApplePhotos }

        let onlyLibraryLocationUpdates = applePhotosItems.allSatisfy { item in
            guard case .applePhotos(let copyUnavailable) = item.source else {
                return false
            }
            return PhotoLibraryOutputAvailabilityPolicy.requiresLocationOnlyUpdate(
                mediaKind: item.mediaKind,
                copyUnavailableWithoutReselection: copyUnavailable
            )
        }
        return onlyLibraryLocationUpdates ? .libraryLocation : .applePhotos
    }
}

struct PhotoTaggerResultSummary: Equatable {
    let totalCount: Int
    let matchedCount: Int
    let resultFailureCount: Int
    let preflightFailureCount: Int
    let completedOutputCount: Int
    let locationOnlyUpdateCount: Int
    let failedOutputCount: Int
    let pendingOutputCount: Int

    var unmatchedOrUnprocessedCount: Int {
        resultFailureCount + preflightFailureCount
    }
}

enum PhotoCopyDeliveryOutcome: Equatable {
    case saved
    case failure(String)
}

enum PhotoCopyDestinationPolicy {
    static func allowsPhotos(copyMediaKinds: [TaggedMediaKind]) -> Bool {
        !copyMediaKinds.isEmpty && !copyMediaKinds.contains(.rawPhoto)
    }
}

struct PhotoTaggerShareSelection {
    let resultCount: Int
    let urls: [URL]

    var canShareAll: Bool { resultCount > 1 }
}

enum PhotoTaggerShareSelectionPolicy {
    static func selection(
        results: [TaggedPhotoResult],
        mode: PhotoOutputMode,
        modeByURL: [URL: PhotoOutputMode] = [:]
    ) -> PhotoTaggerShareSelection {
        var resultCount = 0
        var urls: [URL] = []
        for result in results {
            guard (modeByURL[result.sourceURL] ?? mode) == .copy,
                  case .success(let outputURL?, _, _, _, let embeddedGPS, let mediaKind) = result.outcome,
                  embeddedGPS || mediaKind == .rawPhoto else { continue }
            resultCount += 1
            urls.append(outputURL)
            if let pairedVideoURL = result.pairedVideoURL {
                urls.append(pairedVideoURL)
            }
        }
        return PhotoTaggerShareSelection(resultCount: resultCount, urls: urls)
    }
}

enum PhotoTaggerRetryPolicy {
    static func retryableURLs(
        results: [TaggedPhotoResult],
        availableURLs: Set<URL>,
        mode: PhotoOutputMode,
        modeByURL: [URL: PhotoOutputMode],
        replacementOutcomes: [UUID: PhotoReplacementOutcome],
        copyDeliveryOutcomes: [UUID: PhotoCopyDeliveryOutcome]?,
        savedResultIDs: Set<UUID>
    ) -> Set<URL> {
        Set(results.compactMap { result in
            guard availableURLs.contains(result.sourceURL),
                  !savedResultIDs.contains(result.id) else { return nil }
            let state = PhotoTaggerResultPresentationPolicy.outputState(
                result: result, mode: modeByURL[result.sourceURL] ?? mode,
                replacementOutcome: replacementOutcomes[result.id],
                copyDeliveryOutcome: copyDeliveryOutcomes?[result.id],
                expectsCopyDelivery: copyDeliveryOutcomes != nil
            )
            return state == .completed ? nil : result.sourceURL
        })
    }

    /// Locks retry runs to the per-file output mode committed by the original
    /// batch so a shared preference change in another window can never turn a
    /// failed `.copy` run into an unintended `.replace` overwrite.
    static func runModesByURL(
        urls: [URL],
        retryingFailedOnly: Bool,
        liveModeByURL: [URL: PhotoOutputMode],
        previousModeByURL: [URL: PhotoOutputMode],
        previousFallbackMode: PhotoOutputMode?
    ) -> [URL: PhotoOutputMode] {
        let runURLs = Set(urls)
        guard retryingFailedOnly else {
            return liveModeByURL.filter { runURLs.contains($0.key) }
        }
        var locked: [URL: PhotoOutputMode] = [:]
        for url in urls {
            if let mode = previousModeByURL[url] ?? previousFallbackMode ?? liveModeByURL[url] {
                locked[url] = mode
            }
        }
        return locked
    }

    /// Renewing an expired security-scoped folder grant for the exact same
    /// directory must preserve prior results so a pending retry can proceed.
    static func exportDestinationDidChange(
        previousExportsToPhotos: Bool,
        previousDirectoryURL: URL?,
        newExportsToPhotos: Bool,
        newDirectoryURL: URL?
    ) -> Bool {
        previousExportsToPhotos != newExportsToPhotos
            || previousDirectoryURL?.standardizedFileURL != newDirectoryURL?.standardizedFileURL
    }

    /// Keep prior successes and failures not reached after cancellation, in
    /// their original order. A cancellation placeholder represents a missing
    /// first-run row, but must not erase a prior match or failure on a retry.
    static func merging(
        previous: [TaggedPhotoResult], output: [TaggedPhotoResult]
    ) -> [TaggedPhotoResult] {
        let replacements = Dictionary(
            output.filter { !$0.wasUnprocessedWhenCancelled }.map { ($0.sourceURL, $0) },
            uniquingKeysWith: { _, last in last }
        )
        let previousURLs = Set(previous.map(\.sourceURL))
        return previous.map { replacements[$0.sourceURL] ?? $0 }
            + output.filter { !previousURLs.contains($0.sourceURL) }
    }
}

enum PhotoTaggerResultSummaryPolicy {
    static func summary(
        results: [TaggedPhotoResult],
        mode: PhotoOutputMode,
        modeByURL: [URL: PhotoOutputMode] = [:],
        replacementOutcomes: [UUID: PhotoReplacementOutcome],
        preflightFailureCount: Int = 0,
        copyDeliveryOutcomes: [UUID: PhotoCopyDeliveryOutcome]? = nil
    ) -> PhotoTaggerResultSummary {
        var matchedResultIDs = Set<UUID>()
        var resultFailureCount = 0
        var completedOutputCount = 0
        var locationOnlyUpdateCount = 0
        var failedOutputCount = 0
        var replacementResultIDs = Set<UUID>()
        var pendingOutputCount = 0

        for result in results {
            let resultMode = modeByURL[result.sourceURL] ?? mode
            switch result.outcome {
            case .success(let outputURL, _, _, _, _, _):
                matchedResultIDs.insert(result.id)
                if resultMode == .copy {
                    if outputURL == nil {
                        failedOutputCount += 1
                    } else if let copyDeliveryOutcomes {
                        switch copyDeliveryOutcomes[result.id] {
                        case .saved: completedOutputCount += 1
                        case .failure: failedOutputCount += 1
                        case nil: pendingOutputCount += 1
                        }
                    } else {
                        completedOutputCount += 1
                    }
                } else { replacementResultIDs.insert(result.id) }
            case .matchedOnly:
                matchedResultIDs.insert(result.id)
                if resultMode == .copy { failedOutputCount += 1 }
                else { replacementResultIDs.insert(result.id) }
            case .failure:
                resultFailureCount += 1
            }
        }

        let safePreflightFailureCount = max(0, preflightFailureCount)

        if !replacementResultIDs.isEmpty {
            for resultID in replacementResultIDs {
                switch replacementOutcomes[resultID] {
                case .success:
                    completedOutputCount += 1
                case .locationOnly:
                    completedOutputCount += 1
                    locationOnlyUpdateCount += 1
                case .failure:
                    failedOutputCount += 1
                case nil:
                    pendingOutputCount += 1
                }
            }
        }

        return PhotoTaggerResultSummary(
            totalCount: results.count + safePreflightFailureCount,
            matchedCount: matchedResultIDs.count,
            resultFailureCount: resultFailureCount,
            preflightFailureCount: safePreflightFailureCount,
            completedOutputCount: completedOutputCount,
            locationOnlyUpdateCount: locationOnlyUpdateCount,
            failedOutputCount: failedOutputCount,
            pendingOutputCount: pendingOutputCount
        )
    }
}

enum PhotoTaggerResultPresentationPolicy {
    enum OutputState: Equatable {
        case completed
        case pending
        case failed
    }

    /// Matching and saving are separate steps. A matched location must not make
    /// a rejected file replacement or Photos import look successful.
    static func outputState(
        result: TaggedPhotoResult,
        mode: PhotoOutputMode,
        replacementOutcome: PhotoReplacementOutcome?,
        copyDeliveryOutcome: PhotoCopyDeliveryOutcome?,
        expectsCopyDelivery: Bool
    ) -> OutputState {
        if case .failure = result.outcome { return .failed }
        if mode == .replace {
            switch replacementOutcome {
            case .success, .locationOnly: return .completed
            case .failure: return .failed
            case nil: return .pending
            }
        }
        guard case .success(let outputURL, _, _, _, _, _) = result.outcome,
              outputURL != nil else { return .failed }
        switch copyDeliveryOutcome {
        case .saved: return .completed
        case .failure: return .failed
        case nil: return expectsCopyDelivery ? .pending : .completed
        }
    }

    /// Keep a distinct preparation diagnostic, but do not repeat it when the
    /// final replacement error already explains the same failure.
    static func shouldShowOutputNotice(
        _ message: String,
        replacementOutcome: PhotoReplacementOutcome?
    ) -> Bool {
        switch replacementOutcome {
        case .success, .locationOnly:
            return false
        case .failure(let replacementMessage):
            let notice = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let failure = replacementMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !notice.isEmpty, !failure.isEmpty else { return !notice.isEmpty }
            return !failure.contains(notice) && !notice.contains(failure)
        case nil:
            return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func replacementFailureMessage(_ message: String, outputNotice: String?) -> String {
        guard let outputNotice else { return message }
        let failure = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let notice = outputNotice.trimmingCharacters(in: .whitespacesAndNewlines)
        // If the preparation notice includes the same error plus useful
        // context, keep that fuller version in the single final error row.
        return !failure.isEmpty && notice.contains(failure) ? notice : message
    }

    static func hasConfirmedLocationOnlyUpdate(
        result: TaggedPhotoResult,
        mode: PhotoOutputMode,
        replacementOutcomes: [UUID: PhotoReplacementOutcome]
    ) -> Bool {
        guard mode == .replace,
              case .matchedOnly = result.outcome,
              case .locationOnly = replacementOutcomes[result.id] else { return false }
        return true
    }

    static func shouldShow(
        resultCount: Int,
        selectedMediaCount: Int,
        preflightFailureCount: Int,
        isLoadingLibrary: Bool
    ) -> Bool {
        guard !isLoadingLibrary else { return false }
        if resultCount > 0 { return true }
        return selectedMediaCount == 0 && preflightFailureCount > 0
    }
}

enum PhotoLibraryLoadTimeoutPolicy {
    static let noProgressTimeoutNanoseconds: UInt64 = 120_000_000_000
    static let noProgressTimeout: TimeInterval = 120

    static func hasTimedOut(lastProgress: Date, now: Date) -> Bool {
        now.timeIntervalSince(lastProgress) >= noProgressTimeout
    }
}

enum PhotoLibraryLoadFailure: LocalizedError {
    case providerCancelled

    var errorDescription: String? {
        switch self {
        case .providerCancelled:
            L10n.text("Apple 照片已停止提供所选媒体，请重新选择后重试。")
        }
    }
}

enum PhotoTaggerFileImportSelectionPolicy {
    /// Preserves first-seen order while removing exact duplicate URLs so
    /// downstream keyed state dictionaries cannot trap on duplicate keys.
    /// Distinct directories with identical filenames keep different URLs.
    static func deduplicatedURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        seen.reserveCapacity(urls.count)
        return urls.filter { seen.insert($0).inserted }
    }
}

enum PhotoClearTarget: Hashable {
    case fileRAW, libraryRAW, editable, readOnlyLibrary

    init(url: URL, kind: TaggedMediaKind?, origin: PhotoInputOrigin?,
         modificationDate: Date?, providerOnly: Bool) {
        switch origin ?? .file {
        case .file:
            self = kind == .rawPhoto || TaggedMediaKind.infer(from: url) == .rawPhoto ? .fileRAW : .editable
        case .applePhotos(let identifier, _, let libraryKind, _):
            guard !providerOnly, let identifier, !identifier.isEmpty,
                  let modificationDate, modificationDate.timeIntervalSinceReferenceDate.isFinite else {
                self = .readOnlyLibrary
                return
            }
            self = libraryKind == .rawPhoto ? .libraryRAW : .editable
        }
    }

    func skipMessage(for scope: PhotoMetadataClearScope) -> String? {
        switch self {
        case .fileRAW: L10n.text("从“文件”选择的 RAW 不支持清除信息。可在 XMP 旁车文件中管理位置信息和写入信息。")
        case .readOnlyLibrary: L10n.text("无法确认所选图库原件的当前版本，暂时不能清除其信息。请重新选择图库原件。")
        case .libraryRAW where scope == .writtenInformation: L10n.text("图库中的 RAW 只能清除图库位置。写入信息请在 XMP 旁车文件中管理。")
        default: nil
        }
    }
}

enum PhotoInputOrigin {
    case file
    case applePhotos(
        assetIdentifier: String?,
        captureDate: Date?,
        mediaKind: TaggedMediaKind,
        copyUnavailableWithoutReselection: Bool
    )
}

private enum MetadataEditorField: Hashable {
    case author
    case email
    case website
    case copyright
}

enum PhotoTaggerPresentation {
    case standalone
    case workspace
}

enum PhotoLibrarySelectionAction: Equatable {
    case ignorePickerReset
    case consumeAndResetPicker
    case clearImportedMedia
}

enum PhotoLibrarySelectionSessionPolicy {
    static func action(
        itemCount: Int,
        ignoreEmptySelectionChange: Bool
    ) -> PhotoLibrarySelectionAction {
        if itemCount > 0 {
            return .consumeAndResetPicker
        }
        if ignoreEmptySelectionChange {
            return .ignorePickerReset
        }
        return .clearImportedMedia
    }
}

enum PhotoTaggerTaskGate {
    // Removing a photo's location does not need a track or capture-time match.
    static func allowsLocationClearing(
        hasPhotos: Bool,
        isLoadingLibrary: Bool,
        isProcessing: Bool,
        hasPendingPhotoSave: Bool,
        isImportingGPX: Bool
    ) -> Bool {
        hasPhotos && !isLoadingLibrary && !isProcessing
            && !hasPendingPhotoSave && !isImportingGPX
    }

    static func allowsOutputModeChange(
        isProcessing: Bool,
        hasPendingPhotoSave: Bool
    ) -> Bool {
        !isProcessing && !hasPendingPhotoSave
    }

    static func allowsProcessing(
        hasSelection: Bool,
        hasPoints: Bool,
        isLoadingHistory: Bool,
        isLoadingLibrary: Bool,
        isProcessing: Bool,
        hasPendingPhotoSave: Bool,
        isImportingGPX: Bool
    ) -> Bool {
        hasSelection
            && hasPoints
            && !isLoadingHistory
            && !isLoadingLibrary
            && !isProcessing
            && !hasPendingPhotoSave
            && !isImportingGPX
    }

    static func allowsExportDestinationChange(
        isLoadingLibrary: Bool,
        isProcessing: Bool,
        hasPendingPhotoSave: Bool
    ) -> Bool {
        !isLoadingLibrary && !isProcessing && !hasPendingPhotoSave
    }
}

enum PhotoTaggerCommittedReplacementPolicy {
    static func shouldPublishOutcome(runIsCurrent: Bool) -> Bool {
        runIsCurrent
    }

    static func shouldContinueAfterCommit(
        taskIsCancelled: Bool,
        runIsCurrent: Bool
    ) -> Bool {
        !taskIsCancelled && runIsCurrent
    }
}

struct PhotoTaggerOutputDestination: Equatable {
    let directoryURL: URL
    let isAppOwnedSession: Bool
}

enum PhotoTaggerOutputSessionStore {
    static let maximumSessionAge: TimeInterval = 24 * 60 * 60
    private static let rootDirectoryName = "ShutterMap-PhotoOutputs"
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var counts: [URL: Int] = [:]
        var pendingRemoval: [URL: URL] = [:]
    }
    private static let registry = Registry()

    /// Process-wide RAII ownership. Windows and asynchronous consumers keep
    /// their own lease; the registry never retains the leases themselves.
    final class Lease: @unchecked Sendable {
        fileprivate let directory: URL
        fileprivate let temporaryDirectory: URL

        fileprivate init(directory: URL, temporaryDirectory: URL) {
            self.directory = directory
            self.temporaryDirectory = temporaryDirectory
        }

        deinit { PhotoTaggerOutputSessionStore.releaseLease(self) }
    }

    static func retainSession(
        _ candidate: URL?,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        createIfNeeded: Bool = false
    ) -> Lease? {
        guard let candidate else { return nil }
        registry.lock.lock()
        defer { registry.lock.unlock() }
        if createIfNeeded {
            guard let root = trustedRootDirectory(temporaryDirectory: temporaryDirectory, createIfNeeded: true),
                  candidate.isFileURL,
                  candidate.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath() == root,
                  UUID(uuidString: candidate.lastPathComponent) != nil else { return nil }
            // The UUID directory does not exist yet. Resolve its existing
            // parent first: Foundation may leave an unresolved temporary-path
            // alias when resolving the whole nonexistent child.
            let directory = root.appendingPathComponent(candidate.lastPathComponent, isDirectory: true)
            do {
                if !FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: false
                    )
                }
            } catch { return nil }
        }
        guard let directory = validatedSessionDirectory(candidate, temporaryDirectory: temporaryDirectory) else {
            return nil
        }
        registry.counts[directory, default: 0] += 1
        return Lease(directory: directory, temporaryDirectory: temporaryDirectory)
    }

    static func retainSessions(
        containing urls: [URL],
        fallbackSession: URL? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> [Lease] {
        var leases: [Lease] = []
        var directories = Set<URL>()
        let candidates = urls.compactMap {
            sessionDirectory(containing: $0, temporaryDirectory: temporaryDirectory)
        }
            + (fallbackSession.map { [$0] } ?? [])
        for candidate in candidates {
            guard let lease = retainSession(candidate, temporaryDirectory: temporaryDirectory),
                  directories.insert(lease.directory).inserted else { continue }
            leases.append(lease)
        }
        return leases
    }

    static func retainingReferencedSessions(
        _ sessions: [(URL, Lease)],
        referencedBy urls: [URL],
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> [(URL, Lease)] {
        let referencedDirectories = Set(urls.compactMap {
            sessionDirectory(containing: $0, temporaryDirectory: temporaryDirectory)
        })
        return sessions.filter { _, lease in
            if referencedDirectories.contains(lease.directory) { return true }
            removeSession(lease.directory, temporaryDirectory: temporaryDirectory)
            return false
        }
    }

    private static func sessionDirectory(
        containing fileURL: URL,
        temporaryDirectory: URL
    ) -> URL? {
        guard fileURL.isFileURL else { return nil }
        var ancestor = fileURL.standardizedFileURL.deletingLastPathComponent()
        while ancestor.pathComponents.count > 1 {
            if let session = validatedSessionDirectory(ancestor, temporaryDirectory: temporaryDirectory) {
                return session
            }
            ancestor.deleteLastPathComponent()
        }
        return nil
    }

    private static func releaseLease(_ lease: Lease) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        let remaining = (registry.counts[lease.directory] ?? 1) - 1
        if remaining > 0 {
            registry.counts[lease.directory] = remaining
        } else {
            registry.counts.removeValue(forKey: lease.directory)
            if let temporaryDirectory = registry.pendingRemoval.removeValue(forKey: lease.directory),
               let directory = validatedSessionDirectory(lease.directory, temporaryDirectory: temporaryDirectory) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    static func sessionDirectory(
        temporaryDirectory: URL,
        sessionID: UUID
    ) -> URL {
        temporaryDirectory
            .appendingPathComponent(rootDirectoryName, isDirectory: true)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    /// Cancels and joins every consumer before removing an output session.
    /// This prevents a Photos save from losing its source while PhotoKit is
    /// still reading it.
    static func cancelTasksAndRemoveSession(
        _ candidate: URL?,
        waitingFor tasks: [Task<Void, Never>],
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async {
        let consumerLease = retainSession(candidate, temporaryDirectory: temporaryDirectory)
        defer { withExtendedLifetime(consumerLease) {} }
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        removeSession(candidate, temporaryDirectory: temporaryDirectory)
    }

    static func removeSession(
        _ candidate: URL?,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        guard let candidate,
              let validated = validatedSessionDirectory(
                candidate,
                temporaryDirectory: temporaryDirectory
              ) else { return }
        if registry.counts[validated, default: 0] > 0 {
            registry.pendingRemoval[validated] = temporaryDirectory
            return
        }
        try? FileManager.default.removeItem(at: validated)
    }

    static func removeStaleSessions(
        olderThan cutoff: Date,
        excluding excludedSession: URL?,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        guard let root = trustedRootDirectory(
            temporaryDirectory: temporaryDirectory,
            createIfNeeded: false
        ) else { return }
        let excluded = excludedSession.flatMap {
            validatedSessionDirectory($0, temporaryDirectory: temporaryDirectory)
        }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey,
            .creationDateKey
        ]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        for child in children {
            registry.lock.lock()
            defer { registry.lock.unlock() }
            guard let validated = validatedSessionDirectory(
                    child,
                    temporaryDirectory: temporaryDirectory
                  ),
                  validated != excluded,
                  registry.counts[validated, default: 0] == 0,
                  let values = try? child.resourceValues(forKeys: keys),
                  values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let date = values.contentModificationDate ?? values.creationDate,
                  date < cutoff else { continue }
            try? FileManager.default.removeItem(at: validated)
        }
    }

    static func validatedSessionDirectory(
        _ candidate: URL,
        temporaryDirectory: URL
    ) -> URL? {
        guard let root = trustedRootDirectory(
            temporaryDirectory: temporaryDirectory,
            createIfNeeded: false
        ) else { return nil }
        let standardizedCandidate = candidate.standardizedFileURL
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let values = try? standardizedCandidate.resourceValues(forKeys: keys),
              values.isDirectory == true,
              values.isSymbolicLink != true else { return nil }
        let resolvedCandidate = standardizedCandidate.resolvingSymlinksInPath()
        guard resolvedCandidate.deletingLastPathComponent() == root,
              UUID(uuidString: resolvedCandidate.lastPathComponent) != nil else {
            return nil
        }
        // Directory hints must not split one physical session into separate
        // registry keys when a share/save consumer receives a file URL.
        return root.appendingPathComponent(resolvedCandidate.lastPathComponent, isDirectory: true)
    }

    private static func trustedRootDirectory(
        temporaryDirectory: URL,
        createIfNeeded: Bool
    ) -> URL? {
        let resolvedTemporaryDirectory = temporaryDirectory
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let root = resolvedTemporaryDirectory
            .appendingPathComponent(rootDirectoryName, isDirectory: true)
            .standardizedFileURL
        if createIfNeeded {
            try? FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true
            )
        }
        guard FileManager.default.fileExists(atPath: root.path),
              root.resolvingSymlinksInPath() == root else { return nil }
        return root
    }
}

enum PhotoTaggerOutputDestinationPolicy {
    static func destination(
        userSelectedDirectory: URL?,
        temporaryDirectory: URL,
        sessionID: UUID
    ) -> PhotoTaggerOutputDestination {
        if let userSelectedDirectory {
            return PhotoTaggerOutputDestination(
                directoryURL: userSelectedDirectory,
                isAppOwnedSession: false
            )
        }
        return PhotoTaggerOutputDestination(
            directoryURL: PhotoTaggerOutputSessionStore.sessionDirectory(
                temporaryDirectory: temporaryDirectory,
                sessionID: sessionID
            ),
            isAppOwnedSession: true
        )
    }
}

/// Keep a folder-picker grant alive while results can still be read or shared.
final class PhotoExportDirectoryAccess {
    let url: URL
    private let accessed: Bool

    init(_ url: URL) {
        self.url = url
        accessed = url.startAccessingSecurityScopedResource()
    }

    /// Keep the exact directory grant that passed the probe for export and undo.
    static func writableDirectory(_ url: URL) -> PhotoExportDirectoryAccess? {
        let access = PhotoExportDirectoryAccess(url)
        return access.canCreateAndRemoveFile() ? access : nil
    }

    func canCreateAndRemoveFile() -> Bool {
        // FileProvider may allow a sibling write only while a source file's
        // scope is open. A later undo must be able to use this directory alone.
        let probe = url.appendingPathComponent(".ShutterMap-write-check-\(UUID().uuidString)")
        do {
            try Data().write(to: probe, options: .withoutOverwriting)
        } catch { return false }
        do {
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            // Best-effort cleanup is safe only after our exclusive create succeeded.
            try? FileManager.default.removeItem(at: probe)
            return false
        }
    }

    deinit {
        if accessed { url.stopAccessingSecurityScopedResource() }
    }
}

/// A chosen file export finishes independently of the caller's cancellation.
/// FileManager copying is synchronous and cannot safely stop halfway through;
/// publish only a fully copied staging file, and report the actual outcome.
enum PhotoTaggerResultFileExporter {
    static func export(
        sourceURL: URL,
        destinationURL: URL,
        retaining lease: PhotoTaggerOutputSessionStore.Lease? = nil,
        copy: @escaping @Sendable (URL, URL) throws -> Void = {
            try FileManager.default.copyItem(at: $0, to: $1)
        }
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(lease) {} }
            let sourceAccessed = sourceURL.startAccessingSecurityScopedResource()
            let destinationAccessed = destinationURL.startAccessingSecurityScopedResource()
            defer {
                if sourceAccessed { sourceURL.stopAccessingSecurityScopedResource() }
                if destinationAccessed { destinationURL.stopAccessingSecurityScopedResource() }
            }
            // NSSavePanel grants the chosen file, not sibling creation rights.
            // The system supplies an authorized staging directory on its volume.
            let replacementDirectory = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask,
                appropriateFor: destinationURL, create: true
            )
            defer { try? FileManager.default.removeItem(at: replacementDirectory) }
            let stagingURL = replacementDirectory.appendingPathComponent(destinationURL.lastPathComponent)
            try copy(sourceURL, stagingURL)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
            } else {
                try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
            }
        }.value
    }
}

#if os(iOS)
/// The system activity owns a separate lease, not the SwiftUI results view.
/// Clearing a batch/window therefore cannot delete files during an export.
private final class PhotoTaggerActivityViewController: UIActivityViewController,
    UIAdaptivePresentationControllerDelegate {
    private var outputSessionLeases: [PhotoTaggerOutputSessionStore.Lease]
    private var directoryAccess: PhotoExportDirectoryAccess?

    init(urls: [URL], sessionURL: URL?, directoryURL: URL?) {
        outputSessionLeases = PhotoTaggerOutputSessionStore.retainSessions(
            containing: urls, fallbackSession: sessionURL)
        directoryAccess = directoryURL.map(PhotoExportDirectoryAccess.init)
        super.init(activityItems: urls, applicationActivities: nil)
        completionWithItemsHandler = { [weak self] _, _, _, _ in
            self?.outputSessionLeases = []
            self?.directoryAccess = nil
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        outputSessionLeases = []
        directoryAccess = nil
    }
}

@MainActor
private final class PhotoTaggerSharePresentation {
    weak var anchor: UIViewController?

    func present(urls: [URL], sessionURL: URL?, directoryURL: URL?) {
        guard !urls.isEmpty, let anchor, anchor.view.window != nil,
              anchor.presentedViewController == nil else { return }
        let activity = PhotoTaggerActivityViewController(
            urls: urls, sessionURL: sessionURL, directoryURL: directoryURL
        )
        if let popover = activity.popoverPresentationController {
            popover.sourceView = anchor.view
            popover.sourceRect = anchor.view.bounds
        }
        activity.presentationController?.delegate = activity
        anchor.present(activity, animated: true)
    }
}

private struct PhotoTaggerShareAnchor: UIViewControllerRepresentable {
    let presentation: PhotoTaggerSharePresentation

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        presentation.anchor = controller
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        presentation.anchor = controller
    }
}

private struct PhotoTaggerShareButton<LabelContent: View>: View {
    let urls: [URL]
    let sessionURL: URL?
    var directoryURL: URL? = nil
    @ViewBuilder let label: () -> LabelContent
    @State private var presentation = PhotoTaggerSharePresentation()

    var body: some View {
        Button {
            presentation.present(urls: urls, sessionURL: sessionURL, directoryURL: directoryURL)
        } label: {
            label()
        }
        .background {
            PhotoTaggerShareAnchor(presentation: presentation)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
#endif

private struct PhotoSourceSelectionLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(L10n.text(title), systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(Color.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Measure the same native label and style as Photos/Files. Invisible touch
/// padding must not become extra thickness in the output selection thumb.
private struct PhotoSourceSizingButton: View {
    var body: some View {
        Button {} label: {
            PhotoSourceSelectionLabel(title: "Apple 照片", systemImage: "photo.on.rectangle")
        }
        .modifier(ShutterMapActionControlStyle(tint: .gray, expandsTouchTarget: false))
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Cache the native artwork size, excluding the extra iPhone touch target.
/// Adding that height as padding doubles the primary action without changing
/// its native font, corner treatment, or press animation.
@MainActor
private enum PhotoProcessButtonMetrics {
    private static var heights: [DynamicTypeSize: CGFloat] = [:]
    static func nativeHeight(for textSize: DynamicTypeSize) -> CGFloat {
        if let value = heights[textSize] { return value }
        #if os(iOS)
        let host = UIHostingController(rootView:
            PhotoSourceSizingButton().environment(\.dynamicTypeSize, textSize))
        let value = host.sizeThatFits(in: CGSize(width: 240, height: 400)).height
        #else
        let host = NSHostingView(rootView:
            PhotoSourceSizingButton().environment(\.dynamicTypeSize, textSize))
        let value = host.fittingSize.height
        #endif
        heights[textSize] = value
        return value
    }
}

/// Reveals the destination without compressing its text or leaving a gap when
/// collapsed. Its height follows the same transaction as the surrounding card.
private struct PhotoOutputDisclosure<Content: View>: View {
    let isExpanded: Bool
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        content
            // A hidden sizing view keeps the final height available without
            // leaving an invisible native Menu in the accessibility hierarchy.
            .hidden()
            .overlay(alignment: .top) {
                if isExpanded {
                    content.transition(.opacity)
                }
            }
            .padding(.top, ShutterMapDesign.trackSectionSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                // Measure at natural height even while hidden. Form can then
                // animate to one final row size without per-frame remeasurement.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { contentHeight = height }
            }
            .frame(height: isExpanded ? contentHeight : 0, alignment: .top)
            .clipped()
            .allowsHitTesting(isExpanded)
            .accessibilityElement(children: .contain)
            .accessibilityHidden(!isExpanded)
    }
}

private extension PhotoOutputMode {
    var actionTint: Color {
        switch self {
        case .copy: .green
        case .replace: .blue
        }
    }
}

#if os(iOS)
private final class PhotoOutputSegmentedControl: UISegmentedControl {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let verticalExpansion = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -verticalExpansion).contains(point)
    }
}

/// Keep UIKit's track, glass thumb, gestures, and accessibility together.
struct PhotoOutputNativePicker: UIViewRepresentable {
    let title: String
    let modes: [PhotoOutputMode]
    let labels: [String]
    let identifier: String
    @Binding var selection: PhotoOutputMode

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = PhotoOutputSegmentedControl(items: labels)
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)),
                          for: .valueChanged)
        control.apportionsSegmentWidthsByContent = false
        // Preserve the system artwork: custom background images disable its
        // interactive glass thumb and replace the native spacing.
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.parent = self
        if control.numberOfSegments != labels.count {
            control.removeAllSegments()
            for (index, label) in labels.enumerated() {
                control.insertSegment(withTitle: label, at: index, animated: false)
            }
        } else {
            for (index, label) in labels.enumerated() where control.titleForSegment(at: index) != label {
                control.setTitle(label, forSegmentAt: index)
            }
        }
        control.isEnabled = context.environment.isEnabled
        if context.coordinator.appliedMode != selection
            || context.coordinator.appliedEnabled != control.isEnabled {
            // Tint the system thumb without replacing its glass artwork.
            control.selectedSegmentTintColor = control.isEnabled ? UIColor(selection.actionTint) : nil
            context.coordinator.appliedMode = selection
            context.coordinator.appliedEnabled = control.isEnabled
        }
        let selectedIndex = modes.firstIndex(of: selection) ?? UISegmentedControl.noSegment
        // Reassigning the selection during tracking can restart UIKit's spring.
        if control.selectedSegmentIndex != selectedIndex {
            control.selectedSegmentIndex = selectedIndex
        }
        let direction: UISemanticContentAttribute = context.environment.layoutDirection == .rightToLeft
            ? .forceRightToLeft : .forceLeftToRight
        if control.semanticContentAttribute != direction { control.semanticContentAttribute = direction }
        let font = UIFont.preferredFont(forTextStyle: .callout)
        if context.coordinator.appliedFont != font
            || context.coordinator.appliedTitleMode != selection {
            // Keep both labels at regular weight; selection is conveyed by glass.
            let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.label, .font: font]
            for state: UIControl.State in [.normal, .highlighted] {
                control.setTitleTextAttributes(attributes, for: state)
            }
            let selected: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor.white, .font: font
            ]
            control.setTitleTextAttributes(selected, for: .selected)
            control.setTitleTextAttributes(selected, for: [.selected, .highlighted])
            let disabled: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.tertiaryLabel, .font: font]
            control.setTitleTextAttributes(disabled, for: .disabled)
            control.setTitleTextAttributes(disabled, for: [.selected, .disabled])
            context.coordinator.appliedFont = font
            context.coordinator.appliedTitleMode = selection
        }
        control.accessibilityLabel = title
        control.accessibilityIdentifier = identifier
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl,
                      context: Context) -> CGSize? {
        // Match the colored thumb to the Photos/Files source buttons, leaving
        // UIKit's two-point track rim above and below the selection intact.
        CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width,
               height: max(uiView.intrinsicContentSize.height,
                           context.coordinator.sourceButtonHeight(
                            for: context.environment.dynamicTypeSize
                           ) + 4))
    }

    final class Coordinator: NSObject {
        var parent: PhotoOutputNativePicker
        var appliedFont: UIFont?
        var appliedTitleMode: PhotoOutputMode?
        var appliedMode: PhotoOutputMode?
        var appliedEnabled: Bool?
        private var measuredDynamicTypeSize: DynamicTypeSize?
        private var measuredButtonHeight: CGFloat = 0
        init(_ parent: PhotoOutputNativePicker) { self.parent = parent }

        func sourceButtonHeight(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
            if measuredDynamicTypeSize != dynamicTypeSize {
                // Cache native source-button artwork size until text size changes.
                let host = UIHostingController(rootView:
                    PhotoSourceSizingButton()
                        .environment(\.dynamicTypeSize, dynamicTypeSize)
                )
                measuredButtonHeight = host.sizeThatFits(in: CGSize(
                    width: 200, height: CGFloat.greatestFiniteMagnitude
                )).height
                measuredDynamicTypeSize = dynamicTypeSize
            }
            return measuredButtonHeight
        }

        @objc func changed(_ control: UISegmentedControl) {
            let index = control.selectedSegmentIndex
            guard control.isEnabled, parent.modes.indices.contains(index),
                  parent.selection != parent.modes[index] else { return }
            parent.selection = parent.modes[index]
        }
    }
}
#elseif os(macOS)
struct PhotoOutputNativePicker: View {
    let title: String
    let modes: [PhotoOutputMode]
    let labels: [String]
    let identifier: String
    @Binding var selection: PhotoOutputMode

    var body: some View {
        if #available(macOS 26.0, *) {
            PhotoOutputGlassPicker(title: title, modes: modes, labels: labels,
                                   identifier: identifier, selection: $selection)
        } else {
            PhotoOutputAppKitPicker(title: title, modes: modes, labels: labels,
                                    identifier: identifier, selection: $selection)
                .transaction { $0.animation = nil }
        }
    }
}

/// Physical geometry is shared by pointer tracking and RTL selection.
struct PhotoOutputSliderGeometry {
    let width: CGFloat
    let count: Int
    let isRightToLeft: Bool
    let inset: CGFloat = 2

    var segmentWidth: CGFloat { max(0, width - inset * 2) / CGFloat(max(1, count)) }

    func center(for index: Int) -> CGFloat {
        let visualIndex = isRightToLeft ? count - 1 - index : index
        return inset + segmentWidth * (CGFloat(visualIndex) + 0.5)
    }

    func clampedCenter(_ x: CGFloat) -> CGFloat {
        min(max(x, inset + segmentWidth / 2), width - inset - segmentWidth / 2)
    }

    func dragCenter(startX: CGFloat, translation: CGFloat, selectedIndex: Int) -> CGFloat {
        // Preserve where the pointer grabbed the selected thumb; its center
        // must not jump to the pointer when dragging begins near an edge.
        let origin = index(at: startX) == selectedIndex ? center(for: selectedIndex) : startX
        return clampedCenter(origin + translation)
    }

    func index(at x: CGFloat) -> Int? {
        guard count > 0, segmentWidth > 0, x.isFinite else { return nil }
        let visualIndex = min(count - 1, max(0, Int((clampedCenter(x) - inset) / segmentWidth)))
        return isRightToLeft ? count - 1 - visualIndex : visualIndex
    }
}

/// AppKit's segmented control on macOS 26 does not track a sliding thumb.
/// Use the system glass material, with a single moving selection and no
/// hand-drawn refraction, scale changes, or additional spring physics.
@available(macOS 26.0, *)
struct PhotoOutputGlassPicker: View {
    let title: String
    let modes: [PhotoOutputMode]
    let labels: [String]
    let identifier: String
    @Binding var selection: PhotoOutputMode
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.controlActiveState) private var controlActiveState
    @GestureState private var isPressing = false
    @State private var dragLocation: CGFloat?

    private static let controlHeight: CGFloat = {
        // Match the actual Photos/Files artwork, including its icon and native
        // style. The two-point track inset remains outside that visible height.
        let host = NSHostingView(rootView: PhotoSourceSizingButton())
        return host.fittingSize.height + 4
    }()

    private var selectedIndex: Int { modes.firstIndex(of: selection) ?? 0 }
    private var selectionAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.26, extraBounce: 0)
    }

    var body: some View {
        GeometryReader { proxy in
            let geometry = PhotoOutputSliderGeometry(width: proxy.size.width, count: modes.count,
                isRightToLeft: layoutDirection == .rightToLeft)
            let location = isEnabled ? dragLocation : nil
            let previewIndex = location.flatMap { geometry.index(at: $0) } ?? selectedIndex
            let center = location.map { geometry.clampedCenter($0) }
                ?? geometry.center(for: selectedIndex)
            let active = isEnabled && controlActiveState != .inactive
            let tint = active && modes.indices.contains(previewIndex)
                ? modes[previewIndex].actionTint : Color.primary.opacity(0.06)

            ZStack {
                Capsule().fill(.primary.opacity(0.06))
                if modes.indices.contains(previewIndex) {
                    selectionThumb(tint: tint, isTracking: isPressing)
                        .frame(width: geometry.segmentWidth,
                               height: max(0, proxy.size.height - geometry.inset * 2))
                        .position(x: center, y: proxy.size.height / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 0) {
                    ForEach(modes.indices, id: \.self) { index in
                        Button {
                            select(index)
                        } label: {
                            Text(labels.indices.contains(index) ? labels[index] : "")
                                .font(.system(size: NSFont.systemFontSize(for: .regular)))
                                .fontWeight(.regular)
                                .foregroundStyle(index == previewIndex && active ? Color.white : .primary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .accessibilityAddTraits(index == selectedIndex ? [.isSelected] : [])
                    }
                }
                .padding(geometry.inset)
                .environment(\.layoutDirection, layoutDirection)
            }
            // Pointer coordinates and the thumb use physical left-to-right
            // geometry. Only the option order follows the locale direction.
            .environment(\.layoutDirection, .leftToRight)
            .contentShape(Capsule())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { _, pressing, transaction in
                        guard isEnabled else { return }
                        transaction.animation = nil
                        pressing = true
                    }
                    .onChanged { value in
                        // A click chooses a segment on release. Only an actual
                        // horizontal drag should take over the thumb's position.
                        guard isEnabled,
                              dragLocation != nil || abs(value.translation.width) >= 3 else { return }
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            dragLocation = geometry.dragCenter(startX: value.startLocation.x,
                                translation: value.translation.width, selectedIndex: selectedIndex)
                        }
                    }
                    .onEnded { value in
                        let x = dragLocation == nil ? value.location.x : geometry.dragCenter(
                            startX: value.startLocation.x, translation: value.translation.width,
                            selectedIndex: selectedIndex)
                        // Commit and release the tracked position together, so
                        // the thumb cannot briefly return to its previous side.
                        withAnimation(selectionAnimation) {
                            dragLocation = nil
                            if (-proxy.size.height...proxy.size.height * 2).contains(value.location.y),
                               let index = geometry.index(at: x) {
                                select(index)
                            }
                        }
                    }
            )
        }
        .frame(height: Self.controlHeight)
        .onChange(of: isPressing) { _, pressing in
            // SwiftUI also resets the press when a gesture is cancelled.
            if !pressing { releaseDrag() }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { releaseDrag() }
        }
        // Match native buttons: show a focus ring for keyboard navigation,
        // rather than automatically focusing an editable control on launch.
        .focusable(isEnabled, interactions: .activate)
        .onMoveCommand { direction in
            let step: Int
            switch direction {
            case .left: step = layoutDirection == .rightToLeft ? 1 : -1
            case .right: step = layoutDirection == .rightToLeft ? -1 : 1
            default: return
            }
            select(selectedIndex + step)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private func selectionThumb(tint: Color, isTracking: Bool) -> some View {
        if reduceTransparency {
            Capsule().fill(tint)
        } else {
            // Match the action's solid color at rest. During a press/drag,
            // uncover Apple's tinted glass so its optical response is visible;
            // an opaque foreground must not mask the interactive material.
            Color.clear
                .glassEffect(.regular.tint(tint).interactive(isEnabled), in: Capsule())
                .overlay {
                    Capsule().fill(tint).opacity(isTracking ? 0 : 1)
                        .animation(selectionAnimation, value: isTracking)
                }
        }
    }

    private func select(_ index: Int) {
        guard isEnabled, modes.indices.contains(index), selection != modes[index] else { return }
        withAnimation(selectionAnimation) { selection = modes[index] }
    }

    private func releaseDrag() {
        guard dragLocation != nil else { return }
        withAnimation(selectionAnimation) { dragLocation = nil }
    }
}

/// Retain the standard AppKit control on systems without Liquid Glass.
struct PhotoOutputAppKitPicker: NSViewRepresentable {
    let title: String
    let modes: [PhotoOutputMode]
    let labels: [String]
    let identifier: String
    @Binding var selection: PhotoOutputMode

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.trackingMode = .selectOne
        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.controlSize = .large
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        if #available(macOS 26.0, *) { control.borderShape = .capsule }
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        if control.segmentCount != labels.count { control.segmentCount = labels.count }
        if context.coordinator.appliedLabels != labels {
            for (index, label) in labels.enumerated() {
                control.setLabel(label, forSegment: index)
            }
            context.coordinator.appliedLabels = labels
        }
        control.isEnabled = context.environment.isEnabled
        if context.coordinator.appliedMode != selection
            || context.coordinator.appliedEnabled != control.isEnabled {
            control.selectedSegmentBezelColor = control.isEnabled ? NSColor(selection.actionTint) : nil
            context.coordinator.appliedMode = selection
            context.coordinator.appliedEnabled = control.isEnabled
        }
        let selectedIndex = modes.firstIndex(of: selection) ?? -1
        if control.selectedSegment != selectedIndex { control.selectedSegment = selectedIndex }
        control.userInterfaceLayoutDirection = context.environment.layoutDirection == .rightToLeft
            ? .rightToLeft : .leftToRight
        control.setAccessibilityLabel(title)
        control.setAccessibilityIdentifier(identifier)
        control.cell?.setAccessibilityLabel(title)
        control.cell?.setAccessibilityIdentifier(identifier)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl,
                     context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width,
               height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject {
        var parent: PhotoOutputAppKitPicker
        var appliedLabels: [String] = []
        var appliedMode: PhotoOutputMode?
        var appliedEnabled: Bool?
        init(_ parent: PhotoOutputAppKitPicker) { self.parent = parent }

        @objc func changed(_ control: NSSegmentedControl) {
            let index = control.selectedSegment
            guard control.isEnabled, parent.modes.indices.contains(index),
                  parent.selection != parent.modes[index] else { return }
            parent.selection = parent.modes[index]
        }
    }
}
#endif

struct PhotoLocationRemovalPresentation: Identifiable {
    let sourceURL: URL
    let sourceName: String
    let message: String
    let succeeded: Bool
    var outputURL: URL? = nil

    var id: URL { sourceURL }

    static func completingStoppedBatch(_ processed: [Self], urls: [URL], names: [URL: String]) -> [Self] {
        // Clearing visits the selection in order and records one row per attempted item.
        processed + urls.dropFirst(processed.count).map { url in
            Self(sourceURL: url, sourceName: names[url] ?? url.lastPathComponent,
                 message: L10n.text("已停止处理，可重试。"), succeeded: false)
        }
    }
}

private enum PhotoExportPendingAction {
    case match
    case retryFailed
}

struct PhotoTaggerView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    #endif
    @Environment(\.purchaseOfferPresentationTarget) private var purchaseOfferPresentationTarget
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var dailyGPX: DailyGPXExportService
    @EnvironmentObject private var purchase: PurchaseManager

    @State private var showingFileImporter = false
    @State private var showingGPXImporter = false
    @StateObject private var gpxCoordinateImport = GPXCoordinateImportPresentation()
    @State private var showingPhotoLibraryPicker = false
    @State private var librarySelection: [PhotosPickerItem] = []
    @State private var selectedURLs: [URL] = []
    @State private var originsByURL: [URL: PhotoInputOrigin] = [:]
    @State private var displayNamesByURL: [URL: String] = [:]
    @State private var fallbackCaptureDatesByURL: [URL: Date] = [:]
    @State private var selectedLibraryModificationDatesByURL: [URL: Date] = [:]
    // Set only during import. A later conflict or refresh failure must never
    // downgrade a versioned Photos asset into an unchecked provider copy.
    @State private var providerOnlyCopyURLs: Set<URL> = []
    @State private var mediaKindsByURL: [URL: TaggedMediaKind] = [:]
    @State private var availabilityIssuesByURL: [URL: PhotoLibraryTransferIssue] = [:]
    @State private var libraryPreflightFailures: [PhotoLibraryPreflightFailure] = []
    @State private var exportDirectoryAccess: PhotoExportDirectoryAccess?
    @State private var expiredExportDirectoryURL: URL?
    @State private var exportsToPhotos = true
    @State private var retainedExportAllowsPhotos = true
    @State private var showingExportDirectoryPicker = false
    @State private var pendingExportAction: PhotoExportPendingAction?
    @State private var outputMode: PhotoOutputMode = .replace
    @State private var outputModesByKind: [TaggedMediaKind: PhotoOutputMode] = [:]
    @State private var processedMode: PhotoOutputMode?
    @State private var processedModeByURL: [URL: PhotoOutputMode] = [:]
    @State private var results: [TaggedPhotoResult] = []
    @State private var isShowingDetailedResults = false
    @State private var replacementOutcomes: [UUID: PhotoReplacementOutcome] = [:]
    // nil means files; an empty dictionary means Photos delivery is pending.
    @State private var copyDeliveryOutcomes: [UUID: PhotoCopyDeliveryOutcome]?
    @State private var isLoadingLibrary = false
    @State private var libraryLoadCompletedCount = 0
    @State private var libraryLoadTotalCount = 0
    @State private var libraryLoadShowsCloudHint = false
    @State private var libraryLoadDidBeginProviders = false
    @State private var isProcessing = false
    @State private var videoLoadingURL: URL?
    @State private var videoLoadingProgress = 0.0
    @State private var libraryReplacementProgress: PhotoLibraryReplacementProgress?
    @State private var libraryLoadToken = UUID()
    @State private var libraryLoadTask: Task<Void, Never>?
    @State private var libraryLoadTimeoutTask: Task<Void, Never>?
    @State private var libraryLoadHintTask: Task<Void, Never>?
    @State private var libraryLoadTemporaryFiles: PhotoLibraryTemporaryFileRegistry?
    @State private var selectedLibraryTemporaryFiles: PhotoLibraryTemporaryFileRegistry?
    @State private var supersededLibraryCacheURLs: Set<URL> = []
    @State private var ignoreEmptyLibrarySelectionChange = false
    @State private var photoProcessingTask: Task<Void, Never>?
    @StateObject private var replacementNotice = PhotoReplacementNotice()
    @State private var isPhotoPageMounted = false
    #if DEBUG
    @State private var noticeFixtureMessage: String?
    #endif
    @State private var photoProcessingToken = UUID()
    @State private var isClearingLocations = false
    @State private var isUndoingPhotoEdits = false
    @State private var showingLocationClearConfirmation = false
    @State private var showingPhotoUndoConfirmation = false
    @State private var photoUndoHistory = PhotoEditUndoHistory()
    @State private var clearUndoBatchIDs: Set<ObjectIdentifier> = []
    @State private var resultsUndoBatch: PhotoEditUndoBatch?
    @State private var locationRemovalResults: [PhotoLocationRemovalPresentation] = []
    @State private var isShowingClearDetails = false
    @State private var savedResultIDs = Set<UUID>()
    @State private var savingResultIDs = Set<UUID>()
    @State private var exportingResultID: UUID?
    @State private var photoSaveTasks: [UUID: Task<Void, Never>] = [:]
    @State private var mediaSelectionToken = UUID()
    @State private var appOwnedOutputSessionURL: URL?
    @State private var appOwnedOutputSessionLease: PhotoTaggerOutputSessionStore.Lease?
    @State private var retainedRetrySessions: [(URL, PhotoTaggerOutputSessionStore.Lease)] = []
    @State private var statusMessage: String?
    @State private var gpxImportMessage: String?
    @State private var isImportingGPX = false
    @Environment(\.isImportingExternalGPX) private var isImportingExternalGPX
    @State private var gpxImportTask: Task<Void, Never>?
    @State private var gpxImportToken = UUID()
    #if os(iOS)
    @Environment(\.selectedGPXExportTrack) private var selectedGPXExportTrack
    @State private var trackExportDocument = GPXDocument(points: [], name: L10n.text("轨迹"))
    @State private var exportingTrack = false
    @State private var trackExportFilename = L10n.text("轨迹")
    @State private var trackExportMessage: String?
    #endif
    @FocusState private var focusedMetadataField: MetadataEditorField?
    private let presentation: PhotoTaggerPresentation
    private let isSectionActive: Bool
    private let workspaceHeaderAccessory: AnyView?
    private let workspaceTrackExportButton: AnyView?

    private var exportDirectoryURL: URL? { exportDirectoryAccess?.url }

    init(
        presentation: PhotoTaggerPresentation = .standalone,
        isSectionActive: Bool = true,
        workspaceHeaderAccessory: AnyView? = nil,
        workspaceTrackExportButton: AnyView? = nil
    ) {
        self.presentation = presentation
        self.isSectionActive = isSectionActive
        self.workspaceHeaderAccessory = workspaceHeaderAccessory
        self.workspaceTrackExportButton = workspaceTrackExportButton
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestCalendarGesture"),
           let session = ProcessInfo.processInfo.environment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"],
           let defaults = UserDefaults(suiteName: "ShutterMap-ReplacementNotice-" + session) {
            _replacementNotice = StateObject(wrappedValue: PhotoReplacementNotice(defaults: defaults))
        }
        configureLayoutTestFixture()
        #endif
    }

    #if DEBUG
    // Isolated UI samples use no PhotoKit access or personal media. Release builds omit them.
    private mutating func configureLayoutTestFixture() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-uiTestCalendarGesture"),
              arguments.contains("-uiTestWorkspacePhotos") else { return }
        if arguments.contains("-uiTestPhotoLayoutReadOnlyExport") || arguments.contains("-uiTestPhotoLayoutMixedReadOnlyExport") {
            configureReadOnlyPhotoLayoutFixture(mixed: arguments.contains("-uiTestPhotoLayoutMixedReadOnlyExport"))
            return
        }
        if arguments.contains("-uiTestPhotoLayoutPreflight") {
            _libraryPreflightFailures = State(initialValue: (1...2).map {
                PhotoLibraryPreflightFailure(
                    id: $0, sourceName: "Layout-\($0).jpg", issue: .unreadableMedia
                )
            })
            return
        }
        let locationOnlyCompleted = arguments.contains("-uiTestPhotoLayoutLocationOnlyCompleted")
        let completed = arguments.contains("-uiTestPhotoLayoutCompleted") || locationOnlyCompleted
        let partial = arguments.contains("-uiTestPhotoLayoutPartial")
        let deferredVideo = arguments.contains("-uiTestPhotoLayoutDeferredVideo")
            || arguments.contains("-uiTestPhotoLayoutDeferredMixed")
        let longOutput = arguments.contains("-uiTestPhotoLayoutLongOutput")
            || arguments.contains("-uiTestPhotoLayoutDeferredMixed")
        let videoOnly = arguments.contains("-uiTestPhotoLayoutVideo")
            || arguments.contains("-uiTestPhotoLayoutDeferredVideo")
        let undoExports = arguments.contains("-uiTestPhotoLayoutUndoExports")
        let undoFiles = arguments.contains("-uiTestPhotoLayoutUndoFiles") || undoExports
        let unavailablePhoto = arguments.contains("-uiTestPhotoLayoutUnavailablePhoto")
        let onlyFileRAW = arguments.contains("-uiTestPhotoLayoutFileRAW")
        let onlyLibraryRAW = arguments.contains("-uiTestPhotoLayoutLibraryRAW")
        let mixedRAWFiles = onlyFileRAW || arguments.contains("-uiTestPhotoLayoutMixedRAWFiles")
        let mixedRAWLibrary = onlyLibraryRAW || arguments.contains("-uiTestPhotoLayoutMixedRAWLibrary")
        guard completed || partial || longOutput || videoOnly || mixedRAWFiles || mixedRAWLibrary || undoFiles
            || unavailablePhoto || arguments.contains("-uiTestPhotoLayoutSelected")
            || arguments.contains("-uiTestPhotoLayoutVersionedLibrary") else {
            return
        }
        let urls = (1...2).map {
            FileManager.default.temporaryDirectory
                .appendingPathComponent(undoFiles ? "ShutterMap-UndoUIFixture" : "ShutterMap-LayoutFixture", isDirectory: true)
                .appendingPathComponent($0 == 2 && (mixedRAWFiles || mixedRAWLibrary)
                    ? "Layout-2.dng" : "Layout-\($0).jpg")
        }
        let date = Date(timeIntervalSince1970: 1_788_177_600)
        let point = LocationPoint(
            timestamp: date, latitude: 31.2, longitude: 121.4,
            horizontalAccuracy: 8, source: .timedGPS
        )
        _selectedURLs = State(initialValue: urls)
        _selectedLibraryModificationDatesByURL = State(initialValue: Dictionary(uniqueKeysWithValues:
            urls.map { ($0, date) }
        ))
        _mediaKindsByURL = State(initialValue: Dictionary(uniqueKeysWithValues:
            urls.map { ($0, .photo) }
        ))
        _originsByURL = State(initialValue: Dictionary(uniqueKeysWithValues:
            urls.map { ($0, .applePhotos(
                assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .photo,
                copyUnavailableWithoutReselection: false
            )) }
        ))
        if unavailablePhoto {
            _selectedURLs = State(initialValue: [urls[0]])
            _originsByURL = State(initialValue: [urls[0]: .applePhotos(
                assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .photo, copyUnavailableWithoutReselection: true
            )])
            return
        }
        if undoFiles {
            // Opt-in synthetic files seeded by the UI test command. Production
            // and ordinary layout fixtures never create or modify real media.
            _originsByURL = State(initialValue: Dictionary(uniqueKeysWithValues: urls.map { ($0, .file) }))
            _fallbackCaptureDatesByURL = State(initialValue: Dictionary(uniqueKeysWithValues: urls.map { ($0, date) }))
            _outputMode = State(initialValue: undoExports ? .copy : .replace)
            _outputModesByKind = State(initialValue: [.photo: undoExports ? .copy : .replace])
            if undoExports {
                _exportsToPhotos = State(initialValue: false)
                _exportDirectoryAccess = State(initialValue: PhotoExportDirectoryAccess(
                    urls[0].deletingLastPathComponent().appendingPathComponent("Exports", isDirectory: true)))
            }
            return
        }
        if mixedRAWFiles || mixedRAWLibrary {
            if onlyFileRAW || onlyLibraryRAW { _selectedURLs = State(initialValue: [urls[1]]) }
            _mediaKindsByURL = State(initialValue: [urls[0]: .photo, urls[1]: .rawPhoto])
            _displayNamesByURL = State(initialValue: Dictionary(uniqueKeysWithValues:
                urls.map { ($0, $0.lastPathComponent) }
            ))
            _originsByURL = State(initialValue: mixedRAWFiles
                ? [urls[0]: .file, urls[1]: .file]
                : [
                    urls[0]: .applePhotos(
                        assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .photo,
                        copyUnavailableWithoutReselection: false
                    ),
                    urls[1]: .applePhotos(
                        assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .rawPhoto,
                        copyUnavailableWithoutReselection: false
                    )
                ])
            _outputModesByKind = State(initialValue: [.photo: .copy, .rawPhoto: .copy])
            _outputMode = State(initialValue: .copy)
            return
        }
        if longOutput || videoOnly {
            if videoOnly { _selectedURLs = State(initialValue: [urls[1]]) }
            _mediaKindsByURL = State(initialValue: videoOnly
                ? [urls[1]: .video]
                : [urls[0]: .photo, urls[1]: .video])
            _originsByURL = State(initialValue: [
                urls[0]: .applePhotos(
                    assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .photo,
                    copyUnavailableWithoutReselection: false
                ),
                urls[1]: .applePhotos(
                    assetIdentifier: "layout-versioned", captureDate: date, mediaKind: .video,
                    copyUnavailableWithoutReselection: !deferredVideo
                )
            ])
            _outputModesByKind = State(initialValue: [.photo: .copy, .video: .replace])
            _outputMode = State(initialValue: .copy)
            _availabilityIssuesByURL = State(initialValue: [urls[1]:
                deferredVideo ? .metadataOnlyVideo : .unreadableMedia])
            return
        }
        if arguments.contains("-uiTestPhotoLayoutSelected") {
            // Phase previews render the real progress row without starting a
            // processing task, preparing files, or submitting PhotoKit changes.
            switch ProcessInfo.processInfo.environment["SHUTTERMAP_UI_LIBRARY_REPLACEMENT_PHASE"] {
            case "preparing":
                _libraryReplacementProgress = State(initialValue: .preparing(completed: 2, total: 3))
            case "committing":
                _libraryReplacementProgress = State(initialValue: .committing(total: 3))
            default:
                break
            }
        }
        // Selected samples use the same remembered preference as real imports.
        guard completed || partial else { return }
        _outputMode = State(initialValue: .replace)
        _outputModesByKind = State(initialValue: [.photo: .replace])
        let fixtureResults = urls.map { url in
            TaggedPhotoResult(
                sourceURL: url, sourceName: url.lastPathComponent,
                outcome: .success(
                    outputURL: nil, point: point, captureDate: date,
                    timeDifference: 0, embeddedGPS: !locationOnlyCompleted, mediaKind: .photo
                )
            )
        }
        _results = State(initialValue: fixtureResults)
        _processedMode = State(initialValue: .replace)
        _processedModeByURL = State(initialValue: Dictionary(uniqueKeysWithValues:
            urls.map { ($0, .replace) }
        ))
        _replacementOutcomes = State(initialValue: [
            fixtureResults[0].id: locationOnlyCompleted
                ? .locationOnly(L10n.text("已更新位置，原片未改动。"))
                : .success("Layout update complete"),
            fixtureResults[1].id: partial
                ? .failure("Layout update failure")
                : .success(locationOnlyCompleted ? L10n.text("已更新位置，原片未改动。") : "Layout update complete")
        ])
    }
    // Exercise ordinary export leases using bundled sample pixels and files inside the test app's sandbox.
    private static let readOnlyLayoutFiles: (provider: URL, file: URL, exported: URL)? = {
        #if os(macOS)
        let pixels = NSImage(named: "BrandMark")?.tiffRepresentation
            .flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        #else
        let pixels = UIImage(named: "BrandMark")?.pngData()
        #endif
        guard let pixels else { return nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ShutterMap-ReadOnlyLayoutFixture", isDirectory: true)
        let provider = root.appendingPathComponent("Coast.png")
        let file = root.appendingPathComponent("Harbor.jpg")
        let prior = PhotoTaggerOutputDestinationPolicy.destination(userSelectedDirectory: nil,
            temporaryDirectory: FileManager.default.temporaryDirectory, sessionID: UUID()).directoryURL
        guard let lease = PhotoTaggerOutputSessionStore.retainSession(prior, createIfNeeded: true) else { return nil }
        let exported = prior.appendingPathComponent("Coast-export.png")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try pixels.write(to: provider)
            guard let source = CGImageSourceCreateWithData(pixels as CFData, nil),
                  let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 31.2, kCGImagePropertyGPSLatitudeRef: "N",
                                       kCGImagePropertyGPSLongitude: 121.4, kCGImagePropertyGPSLongitudeRef: "E"]
            CGImageDestinationAddImageFromSource(writer, source, 0, [kCGImagePropertyGPSDictionary: gps] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
            try pixels.write(to: exported)
        } catch {
            PhotoTaggerOutputSessionStore.removeSession(prior)
            return nil
        }
        withExtendedLifetime(lease) {}
        return (provider, file, exported)
    }()

    private mutating func configureReadOnlyPhotoLayoutFixture(mixed: Bool) {
        guard let (provider, file, exported) = Self.readOnlyLayoutFiles else { return }
        let prior = exported.deletingLastPathComponent()
        guard let lease = PhotoTaggerOutputSessionStore.retainSession(prior) else { return }
        let urls = mixed ? [provider, file] : [provider]
        let date = Date(timeIntervalSince1970: 1_788_177_600)
        let point = LocationPoint(timestamp: date, latitude: 31.2, longitude: 121.4,
                                  horizontalAccuracy: 8, source: .timedGPS)
        _selectedURLs = State(initialValue: urls)
        _originsByURL = State(initialValue: [provider: .applePhotos(assetIdentifier: nil, captureDate: date,
            mediaKind: .photo, copyUnavailableWithoutReselection: false)])
        _mediaKindsByURL = State(initialValue: Dictionary(uniqueKeysWithValues: urls.map { ($0, .photo) }))
        _providerOnlyCopyURLs = State(initialValue: [provider])
        _outputMode = State(initialValue: .copy)
        _outputModesByKind = State(initialValue: [.photo: .copy])
        _appOwnedOutputSessionURL = State(initialValue: prior)
        _appOwnedOutputSessionLease = State(initialValue: lease)
        _results = State(initialValue: [TaggedPhotoResult(sourceURL: provider, sourceName: provider.lastPathComponent,
            outcome: .success(outputURL: exported, point: point, captureDate: date, timeDifference: 0,
                              embeddedGPS: true, mediaKind: .photo))])
        _processedMode = State(initialValue: .copy)
    }
    #endif

    var body: some View {
        Group {
            if usesDuoPresentation {
                duoContent
            } else if presentation == .standalone {
                NavigationStack {
                    standaloneContent
                        .navigationTitle("照片与视频")
                        #if os(iOS)
                        .toolbarTitleDisplayMode(.inlineLarge)
                        #endif
                }
            } else {
                #if os(iOS)
                workspaceContent
                #else
                VStack(spacing: 0) {
                    ShutterMapWorkspacePaneHeader(
                        "照片与视频", systemImage: "photo.on.rectangle.angled",
                        accessory: workspaceHeaderAccessory
                    )
                    .accessibilityIdentifier("photos.workspace-header")
                    ScrollView {
                        workspaceCards
                            .padding(MacWorkspaceLayout.contentInsets)
                    }
                    .clipped()
                    .accessibilityIdentifier("photos.workspace-scroll")
                }
                .background(ShutterMapDesign.workspaceBackground)
                #endif
            }
        }
        // Keep system pickers on the page's stable host. Folding replaces
        // the source cards, but must not replace an in-progress picker session.
        .photosPicker(
            isPresented: $showingPhotoLibraryPicker,
            selection: $librarySelection,
            maxSelectionCount: nil,
            selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current,
            photoLibrary: .shared()
        )
        .tint(.blue)
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: supportedMediaFileTypes,
            allowsMultipleSelection: true,
            onCompletion: handleMediaFileImport
        )
        #if os(iOS)
        .fileExporter(
            isPresented: $exportingTrack,
            document: trackExportDocument,
            contentType: .gpx,
            defaultFilename: trackExportFilename
        ) { result in
            trackExportMessage = GPXExportFeedback.failureMessage(for: result)
        }
        .alert("GPX 导出失败", isPresented: Binding(
            get: { trackExportMessage != nil },
            set: { if !$0 { trackExportMessage = nil } }
        )) {
            Button("好") { trackExportMessage = nil }
        } message: {
            Text(trackExportMessage ?? "")
        }
        #endif
        .background {
            if let id = replacementNotice.pendingID {
                // Keep this request's presenter until its sheet finishes dismissing.
                // An old host cannot authorize or dismiss the next batch.
                Color.clear.frame(width: 0, height: 0)
                    .sheet(item: replacementNotice.sheetItem(for: id), onDismiss: {
                        replacementNotice.finishDismissal(of: id)
                    }) { request in
                        PhotoReplacementNoticeView(notice: replacementNotice, request: request)
                            .environment(\.dynamicTypeSize, dynamicTypeSize)
                    }
                    .id(id)
            }
        }
        .gpxCoordinateImportSheet(presentation: gpxCoordinateImport) { selection in
            guard let selection else { return }
            importGPX(selection.request, coordinateSystem: selection.coordinateSystem)
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingExportDirectoryPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
            onCompletion: handleExportDirectorySelection,
            onCancellation: { pendingExportAction = nil }
        )
        #endif
        .onAppear {
            isPhotoPageMounted = true
            replacementNotice.setPresenterActive(isSectionActive)
            let currentSession = appOwnedOutputSessionURL
            Task.detached(priority: .utility) {
                PhotoTaggerOutputSessionStore.removeStaleSessions(
                    olderThan: Date().addingTimeInterval(
                        -PhotoTaggerOutputSessionStore.maximumSessionAge
                    ),
                    excluding: currentSession
                )
            }
        }
        .onChange(of: isSectionActive) { _, active in
            replacementNotice.setPresenterActive(isPhotoPageMounted && active)
        }
        .onDisappear {
            // Commit any marked text before a tab or workspace switch removes
            // the editor from the hierarchy. A normal tab switch must not
            // cancel a running batch or discard completed results; the user can
            // return to this workspace and continue from the same state.
            focusedMetadataField = nil
            isPhotoPageMounted = false
            replacementNotice.setPresenterActive(false)
        }
        .onChange(of: librarySelection) { _, items in
            loadLibraryItems(items)
        }
    }

    private var usesDuoPresentation: Bool {
        #if os(iOS)
        isDuoWorkspace
        #else
        false
        #endif
    }

    @ViewBuilder
    private var duoContent: some View {
        #if os(iOS)
        // The tab owns one PhotoTaggerView and one navigation stack on either
        // display. Folding only changes its content host, preserving imports,
        // completed results, metadata drafts, and active processing tasks.
        NavigationStack {
            Group {
                if duoUsesSingleScreen {
                    standaloneContent
                        .navigationTitle("照片与视频")
                        .toolbarTitleDisplayMode(.inlineLarge)
                        .toolbar(.visible, for: .navigationBar)
                        .transition(.opacity)
                } else {
                    workspacePhotoContent(wrapsNavigationStack: false)
                        .transition(.opacity)
                }
            }
        }
        #endif
    }

    private var standaloneContent: some View {
        #if os(iOS)
        ScrollViewReader { proxy in
            standaloneScrollContent
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom, spacing: focusedMetadataField == nil ? 0 : 8) {
                    metadataEditingBar
                }
                .task(id: focusedMetadataField) {
                    await revealFocusedMetadataRow(using: proxy)
                }
        }
        #else
        standaloneScrollContent
        #endif
    }

    private var standaloneScrollContent: some View {
        // Keep the cards in one SwiftUI layout. A self-sizing Form cell commits
        // its final height before its children finish animating, causing the
        // source header to jump and clipping the moving primary action.
        ScrollView {
            workspaceCards
                .frame(maxWidth: ShutterMapDesign.formMaxWidth, alignment: .leading)
                .padding(.horizontal, ShutterMapDesign.pageContentInset)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .accessibilityIdentifier("photos.standalone-scroll")
        .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
    }

    #if os(iOS)
    private var workspaceContent: some View {
        workspacePhotoContent(wrapsNavigationStack: true)
    }

    private func workspacePhotoContent(wrapsNavigationStack: Bool) -> some View {
        ScrollViewReader { proxy in
            ShutterMapWorkspacePage(
                title: "照片与视频",
                scrollsTitle: false,
                wrapsNavigationStack: wrapsNavigationStack,
                maximumContentWidth: ShutterMapDesign.formMaxWidth,
                bottomAccessory: focusedMetadataField == nil ? nil : AnyView(metadataEditingBar)
            ) {
                workspaceCards
            }
            .task(id: focusedMetadataField) {
                await revealFocusedMetadataRow(using: proxy)
            }
        }
    }

    @MainActor
    private func revealFocusedMetadataRow(using proxy: ScrollViewProxy) async {
        guard let field = focusedMetadataField else { return }
        // Allow the newly inserted editing bar to reduce the visible viewport
        // before positioning the entire row, including its metadata switch.
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        guard !Task.isCancelled, focusedMetadataField == field else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            proxy.scrollTo(field, anchor: .center)
        }
    }

    @ViewBuilder
    private var metadataEditingBar: some View {
        if focusedMetadataField != nil {
            HStack {
                Spacer(minLength: 0)
                metadataDoneButton
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("metadata.editing-bar")
        }
    }

    // Keep the editing action above the keyboard without entering the keyboard
    // ToolbarItem layout path during presentation.
    // The inset also leaves the action reachable with a hardware keyboard.
    @ViewBuilder
    private var metadataDoneButton: some View {
        let button = Button("完成") {
            focusedMetadataField = nil
        }
        .fontWeight(.semibold)
        .accessibilityIdentifier("metadata.done-editing")
        if #available(iOS 26.0, *) {
            button.buttonStyle(.glass)
        } else {
            button.buttonStyle(.bordered)
        }
    }
    #endif

    private var workspaceCards: some View {
        singleColumnWorkspaceCards
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos.workspace-cards")
    }

    private var singleColumnWorkspaceCards: some View {
        LazyVStack(spacing: ShutterMapDesign.trackSectionSpacing) {
            primaryWorkspaceCardContent
            secondaryWorkspaceCardContent
        }
    }

    @ViewBuilder
    private var primaryWorkspaceCardContent: some View {
        mediaSourceWorkspaceCard

        if showsResultPresentation {
            resultsWorkspaceCard
                .transition(.identity)
        }
    }

    @ViewBuilder
    private var secondaryWorkspaceCardContent: some View {
        trackSourceWorkspaceCard
        metadataWorkspaceCard
    }

    private var trackSourceWorkspaceCard: some View {
        ShutterMapWorkspaceCard {
            ShutterMapWorkspaceCardRows {
                trackSourceRows
            }
            .padding(.vertical, 8)
        }
        .accessibilityIdentifier("photos.track-source-card")
    }

    private var mediaSourceWorkspaceCard: some View {
        ShutterMapWorkspaceCard {
            mediaSourceContent
        }
        .accessibilityIdentifier("photos.source-card")
    }

    private var mediaSourceContent: some View {
        ShutterMapWorkspaceCardRows(spacing: ShutterMapDesign.trackSectionSpacing) {
            mediaSourceHeader
            sourceSelectionButtons
            mediaSelectionStatusRows
            if !selectedURLs.isEmpty {
                processingWorkspaceRows
            } else if photoUndoHistory.hasChanges {
                outputModeTitle(L10n.text("输出方式"), kind: .photo)
                if let statusMessage { Text(statusMessage).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .font(ShutterMapDesign.rowTitleFont)
        .padding(.vertical, ShutterMapDesign.formContentInset)
    }

    private var mediaSourceHeader: some View {
        Text("选择来源")
            .font(ShutterMapDesign.sectionTitleFont)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("photos.source-header")
    }

    @ViewBuilder
    private var mediaSelectionStatusRows: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestCalendarGesture"),
           let session = ProcessInfo.processInfo.environment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] {
            Button("Preview replacement") {
                Task { @MainActor in
                    // Let the UI test finish switching tabs before preparation ends.
                    let deferred = noticeFixtureMessage == nil
                        && ProcessInfo.processInfo.arguments.contains("-uiTestDeferFirstReplacementNotice")
                    if deferred {
                        var token: Int32 = 0
                        guard notify_register_check(session + ".prepare", &token) == NOTIFY_STATUS_OK else { return }
                        defer { notify_cancel(token) }
                        var released: Int32 = 0
                        notify_check(token, &released) // Consume the initial registration event.
                        noticeFixtureMessage = "Notice preparing"
                        let clock = ContinuousClock()
                        let deadline = clock.now.advanced(by: .seconds(30))
                        repeat {
                            try? await Task.sleep(for: .milliseconds(50))
                            guard clock.now < deadline else { return }
                            notify_check(token, &released)
                        } while released == 0
                    }
                    do {
                        let isClear = ProcessInfo.processInfo.arguments.contains("-uiTestPhotoLayoutClearReplacementPreview")
                        try await replacementNotice.confirm(batch: UUID(), purpose: isClear ? .clearing : .matching)
                        noticeFixtureMessage = "Notice continued"
                    } catch { noticeFixtureMessage = "Notice cancelled" }
                    if deferred { notify_post(session + ".finished") }
                }
            }
            .accessibilityIdentifier("photos.replacement-notice.preview")
            if let noticeFixtureMessage { Text(noticeFixtureMessage) }
        }
        #endif

        if !selectedURLs.isEmpty {
            selectionSummaryRow
        }
        if isLoadingLibrary {
            libraryLoadingRow
        }
        if let sourceStatusMessage {
            Text(sourceStatusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var processingWorkspaceRows: some View {
        outputModeRow
        processingActionButtons
        processingFeedbackRows
    }

    @ViewBuilder
    private var processingFeedbackRows: some View {
        if videoLoadingURL != nil {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("正在载入视频…")
                        .fixedSize(horizontal: false, vertical: true)
                    ProgressView(value: videoLoadingProgress)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)

                photoCancelButton(identifier: "photos.cancel-video-load") {
                    photoProcessingTask?.cancel()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos.video-load-progress")
        }
        libraryReplacementProgressRow
        locationRemovalSummary

        #if os(iOS)
        if successfulOutputSelection.canShareAll {
            PhotoTaggerShareButton(urls: successfulOutputURLs, sessionURL: appOwnedOutputSessionURL,
                directoryURL: exportDirectoryURL) {
                Label("导出全部结果", systemImage: "square.and.arrow.up.on.square")
                    .frame(maxWidth: .infinity)
            }
            .modifier(ShutterMapActionControlStyle())
        }
        #endif

        if let statusMessage {
            Text(statusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var processingActionButtons: some View {
        VStack(spacing: 10) {
            processButton
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            if canCancelProcessing {
                photoCancelButton(identifier: "photos.cancel-processing") {
                    // Recheck the phase at the tap boundary: an already
                    // committed Photos batch must finish and report its result.
                    guard canCancelProcessing else { return }
                    photoProcessingTask?.cancel()
                    replacementNotice.cancelPending()
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.processing-actions")
    }

    private var canCancelProcessing: Bool {
        isProcessing && !isUndoingPhotoEdits
            && videoLoadingURL == nil && libraryReplacementProgress == nil
            && photoProcessingTask?.isCancelled == false
    }

    @ViewBuilder
    private var libraryReplacementProgressRow: some View {
        if let libraryReplacementProgress {
            VStack(alignment: .leading, spacing: 10) {
                switch libraryReplacementProgress {
                case .preparing(let completed, let total):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.format("正在准备图库替换 %lld/%lld…", Int64(completed), Int64(total)))
                            .fixedSize(horizontal: false, vertical: true)
                        ProgressView(value: Double(completed), total: Double(max(1, total)))
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    photoCancelButton(identifier: "photos.cancel-library-replacement") {
                        photoProcessingTask?.cancel()
                        replacementNotice.cancelPending()
                        self.libraryReplacementProgress = nil
                    }
                case .committing(let total):
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L10n.format("正在替换整批图库项目（%lld）…", Int64(total)))
                        }
                        Text("整批替换进行中，请等待结果。")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos.library-replacement-progress")
        }
    }

    private var metadataWorkspaceCard: some View {
        ShutterMapWorkspaceCard {
            ShutterMapWorkspaceCardRows {
                metadataHeaderRow
                    .shutterMapFormSectionHeader()
                metadataEditor(showsHeader: false)
            }
            .padding(.vertical, 8)
        }
    }

    private var resultsWorkspaceCard: some View {
        ShutterMapWorkspaceCard {
            resultOverview

            if isShowingDetailedResults {
                detailedResultRows
            }
        }
    }

    @ViewBuilder
    private var detailedResultRows: some View {
        ForEach(results) { result in
            resultRow(result)
                .padding(.vertical, 12)
        }
        ForEach(libraryPreflightFailures) { failure in
            preflightFailureRow(failure)
                .padding(.vertical, 12)
        }
    }

    /// Keep the summary and its disclosure together so Form row insets do not
    /// add another gap between the final count and the details action.
    private var resultOverview: some View {
        ShutterMapWorkspaceCardRows(spacing: 4) {
            resultSummaryView
            resultDetailsToggle
            if !retryableResultURLs.isEmpty {
                Button {
                    processPhotos(retryingFailedOnly: true)
                } label: {
                    Label(L10n.format("仅重试失败项目（%lld）", Int64(retryableResultURLs.count)),
                          systemImage: "arrow.clockwise")
                        #if os(iOS)
                        .frame(minHeight: 44)
                        #endif
                }
                #if os(macOS)
                .modifier(ShutterMapActionControlStyle())
                #else
                .buttonStyle(.bordered)
                #endif
                .disabled(isProcessing || isLoadingLibrary || !savingResultIDs.isEmpty
                          || isUndoingPhotoEdits || isClearingLocations
                          || isImportingGPX || gpxCoordinateImport.isChoosing || isImportingExternalGPX)
                .accessibilityIdentifier("photos.retry-failed")
            }
        }
        .padding(.vertical, ShutterMapDesign.trackSectionSpacing)
        .accessibilityElement(children: .contain)
    }
    private var showsResultPresentation: Bool {
        PhotoTaggerResultPresentationPolicy.shouldShow(
            resultCount: results.count,
            selectedMediaCount: selectedURLs.count,
            preflightFailureCount: libraryPreflightFailures.count,
            isLoadingLibrary: isLoadingLibrary
        )
    }

    private var isShowingPreflightOnlyResult: Bool {
        results.isEmpty && !libraryPreflightFailures.isEmpty
    }

    private var sourceStatusMessage: String? {
        guard selectedURLs.isEmpty, !showsResultPresentation else { return nil }
        return statusMessage
    }

    private var retryableResultURLs: Set<URL> {
        PhotoTaggerRetryPolicy.retryableURLs(
            results: results, availableURLs: Set(selectedURLs),
            mode: processedMode ?? outputMode, modeByURL: processedModeByURL,
            replacementOutcomes: replacementOutcomes,
            copyDeliveryOutcomes: copyDeliveryOutcomes, savedResultIDs: savedResultIDs
        )
    }

    private var resultSummary: PhotoTaggerResultSummary {
        PhotoTaggerResultSummaryPolicy.summary(
            results: results,
            mode: processedMode ?? outputMode,
            modeByURL: processedModeByURL,
            replacementOutcomes: replacementOutcomes,
            preflightFailureCount: libraryPreflightFailures.count,
            copyDeliveryOutcomes: copyDeliveryOutcomes
        )
    }

    private var resultSummaryView: some View {
        let summary = resultSummary
        let title = isProcessing
            ? L10n.text("正在处理结果…")
            : L10n.text(isShowingPreflightOnlyResult ? "载入完成"
                : summary.unmatchedOrUnprocessedCount
                    + summary.failedOutputCount + summary.pendingOutputCount > 0
                    ? "部分未完成" : "处理完成")
        let hasIssues = summary.unmatchedOrUnprocessedCount
            + summary.failedOutputCount
            + summary.pendingOutputCount > 0
        let headerImage = isProcessing
            ? "arrow.trianglehead.2.clockwise.rotate.90"
            : (hasIssues ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
        let headerColor: Color = isProcessing
            ? .accentColor
            : (hasIssues ? .orange : .green)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: headerImage)
                    .font(.title3)
                    .foregroundStyle(headerColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                    Text(L10n.format("共 %lld 个项目", Int64(summary.totalCount)))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                resultSummaryMetric(
                    title: "匹配成功",
                    count: summary.matchedCount,
                    color: .primary
                )
                resultSummaryMetric(
                    title: "匹配失败",
                    count: summary.resultFailureCount + summary.preflightFailureCount,
                    color: .secondary
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.result-summary")
    }

    private func resultSummaryMetric(
        title: String,
        count: Int,
        color: Color
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(L10n.text(title))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(count, format: .number)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(color)
                .fixedSize()
        }
        .font(.subheadline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            L10n.format("%@，%lld 个项目", L10n.text(title), Int64(count))
        )
    }

    private var resultDetailsToggle: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                isShowingDetailedResults.toggle()
            }
        } label: {
            HStack(spacing: 10) {
                Text(
                    isShowingDetailedResults
                        ? L10n.text("收起详细结果")
                        : L10n.text("查看详细结果")
                )
                Spacer(minLength: 0)
                Image(
                    systemName: isShowingDetailedResults
                        ? "chevron.up"
                        : "chevron.down"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            isShowingDetailedResults
                ? L10n.text("收起详细结果")
                : L10n.text("查看详细结果")
        )
        .accessibilityValue(
            isShowingDetailedResults ? L10n.text("已展开") : L10n.text("已折叠")
        )
        .accessibilityHint(L10n.text("显示或隐藏每个项目的处理结果"))
        .accessibilityIdentifier("photo-results-detail-toggle")
    }

    @ViewBuilder
    private var trackSourceRows: some View {
        if store.isLoadingHistory {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在载入地点…")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .shutterMapFormRow()
        } else {
            LabeledContent {
                Text("\(store.points.count) 个")
                    .font(ShutterMapDesign.rowTitleFont)
                    .foregroundStyle(.secondary)
            } label: {
                HStack(spacing: 0) {
                    Text("匹配地点")
                        .font(ShutterMapDesign.sectionTitleFont)
                        .accessibilityAddTraits(.isHeader)
                    ShutterMapInfoButton(
                        accessibilityLabel: PhotoHelpTopic.matching.accessibilityLabel,
                        title: PhotoHelpTopic.matching.title,
                        message: helpMessage(for: .matching)
                    )
                }
            }
            .shutterMapFormSectionHeader()
        }

        #if os(macOS)
        if presentation == .workspace, let exportButton = workspaceTrackExportButton {
            sourceColumnsLayout {
                importGPXButton
                exportButton
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos.track-source-actions")
            .shutterMapFormRow()
        } else {
            importGPXButton.shutterMapFormRow()
        }
        #else
        sourceColumnsLayout {
            importGPXButton
            exportGPXButton
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.track-source-actions")
        .shutterMapFormRow()
        #endif

        if let gpxImportMessage {
            Text(gpxImportMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .shutterMapFormRow()
        }
    }

    @ViewBuilder
    private var importGPXButton: some View {
        let button = Button {
            guard !gpxCoordinateImport.isChoosing, !isImportingGPX else { return }
            showingGPXImporter = true
        } label: {
            #if os(macOS)
            if presentation == .workspace, workspaceTrackExportButton != nil {
                Label {
                    Text(isImportingGPX ? L10n.text("正在导入…") : L10n.text("导入 GPX"))
                } icon: {
                    if isImportingGPX {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.arrow.down")
                    }
                }
                .labelStyle(.titleAndIcon)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                sourceActionLabel(
                    isImportingGPX ? "正在导入…" : "导入 GPX",
                    systemImage: "square.and.arrow.down",
                    showsProgress: isImportingGPX
                )
            }
            #else
            Label {
                Text(isImportingGPX ? L10n.text("正在导入…") : L10n.text("导入 GPX"))
            } icon: {
                if isImportingGPX {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "square.and.arrow.down")
                }
            }
            .labelStyle(.titleAndIcon)
            .foregroundStyle(Color.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
        .disabled(
            store.isLoadingHistory
                || isProcessing
                || isLoadingLibrary
                || isImportingGPX
                || gpxCoordinateImport.isChoosing
                || isImportingExternalGPX
                || !savingResultIDs.isEmpty
        )
        .accessibilityLabel(
            isImportingGPX ? L10n.text("正在导入…") : L10n.text("导入 GPX")
        )
        .accessibilityIdentifier("photos.import-gpx")
        .fileImporter(
            isPresented: $showingGPXImporter,
            allowedContentTypes: [.gpx, .xml],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                gpxCoordinateImport.present(url: url)
            case .failure(let error):
                gpxImportMessage = error.localizedDescription
            }
        }
        #if os(macOS)
        if presentation == .workspace, workspaceTrackExportButton != nil {
            button.modifier(ShutterMapActionControlStyle(tint: .gray))
        } else {
            button.buttonStyle(.plain)
        }
        #else
        button.modifier(ShutterMapActionControlStyle(tint: .gray))
        #endif
    }

    #if os(iOS)
    private var trackForGPXExport: DayTrack? {
        let tracks = store.dayTracks
        let selectedID = TrackSelectionPolicy.reconciledSelection(
            current: selectedGPXExportTrack?.wrappedValue,
            trackIDs: Set(tracks.map(\.id))
        )
        return tracks.first { $0.id == selectedID }
    }

    private var exportGPXButton: some View {
        Button {
            guard !store.isLoadingHistory, let track = trackForGPXExport else { return }
            let name = "ShutterMap-" + track.day.formatted(.dateTime.year().month().day())
            trackExportFilename = name
            trackExportDocument = GPXDocument(points: track.chronologicalPoints, name: name)
            exportingTrack = true
        } label: {
            Label("导出 GPX", systemImage: "square.and.arrow.up")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ShutterMapActionControlStyle(tint: .gray))
        .disabled(store.isLoadingHistory || trackForGPXExport == nil)
        .accessibilityHint(L10n.text("导出所选日期的 GPX"))
        .accessibilityValue(trackForGPXExport?.day.formatted(date: .complete, time: .omitted) ?? "")
        .accessibilityIdentifier("photos.export-gpx")
    }
    #endif

    private var selectionSummaryRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            selectionSummaryContent
            if dynamicTypeSize.isAccessibilitySize {
                clearPhotoLocationsButton.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                clearPhotoLocationsButton
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var selectionSummaryContent: some View {
        // Keep help beside the label, including when larger text wraps the count.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            HStack(spacing: 0) {
                selectionOutputTitle(L10n.text("已选择"))
                ShutterMapInfoButton(
                    accessibilityLabel: L10n.text("了解清除信息"),
                    title: L10n.text("清除信息"),
                    message: clearHelpMessage
                )
                .accessibilityIdentifier("photos.selection-help")
            }
            Text(selectionSummary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(L10n.text("已选择")), \(selectionSummary)")
        .accessibilityIdentifier("photos.selection-summary")
        .font(ShutterMapDesign.rowTitleFont)
        .frame(maxWidth: .infinity, minHeight: ShutterMapDesign.compactControlHeight,
               alignment: .leading)
    }

    private func selectionOutputTitle(_ title: String) -> some View {
        // Use the same text-sized column in both rows, in either language.
        ZStack(alignment: .leading) {
            ZStack {
                Text("已选择")
                Text("输出方式")
                if outputGroups.count > 1 {
                    ForEach(outputGroups, id: \.self) { kind in
                        Text(outputGroupTitle(kind))
                    }
                }
            }
            .hidden()
            .accessibilityHidden(true)
            Text(title)
        }
        .font(ShutterMapDesign.rowTitleFont)
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
    }

    private var outputModeRow: some View {
        VStack(alignment: .leading, spacing: ShutterMapDesign.trackSectionSpacing) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: ShutterMapDesign.trackSectionSpacing) {
                    ForEach(outputGroups, id: \.self) { kind in
                        outputModePicker(for: kind)
                    }
                }

                // Keep the destination at its natural size inside a shrinking
                // viewport. The action below cannot cross a fading-out row.
                PhotoOutputDisclosure(isExpanded: hasCopyOutput) {
                    VStack(alignment: .leading, spacing: ShutterMapDesign.trackSectionSpacing) {
                        exportDestinationControl
                        if !exportPresentationAllowsPhotos {
                            Text("RAW 旁车文件只能导出到文件夹。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if selectedMediaKinds.contains(.rawPhoto) {
                Text("匹配 RAW 时不改写原文件；从“文件”选择的 RAW 只生成同名 XMP 旁车文件。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.output-mode")
    }

    private func outputModePicker(for kind: TaggedMediaKind) -> some View {
        let items = outputItems(for: kind)
        let availableModes = PhotoTaggerOutputGroupPolicy.availableModes(for: items)
        let title = outputGroups.count > 1 ? outputGroupTitle(kind) : L10n.text("输出方式")
        let selectedMode = selectedOutputMode(for: kind)
        let binding = Binding<PhotoOutputMode>(
            get: { selectedOutputMode(for: kind) },
            set: { setOutputMode($0, for: kind) }
        )
        let menuIdentifier = outputGroups.count > 1
            ? "photos.output-menu.\(kind.rawValue)" : "photos.output-menu"
        let usesMenu = PhotoTaggerOutputPickerPresentationPolicy.usesMenu(
            // Short choices fit the same native segments on iPhone at the
            // standard text size; larger text keeps the readable menu fallback.
            isCompact: horizontalSizeClass == .compact && dynamicTypeSize > .large,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            labels: availableModes.map { outputModeLabel(for: $0, items: items) }
        )
        return VStack(alignment: .leading, spacing: 8) {
            outputModeTitle(title, kind: kind, items: items)

            if PhotoTaggerOutputPickerPresentationPolicy.usesStaticValue(
                availableModeCount: availableModes.count
            ) {
                // The action and help already explain a fixed library update.
                // Omit the redundant value without reserving an empty row.
                if availableModes != [.replace]
                    || PhotoTaggerReplaceOutputLabelPolicy.kind(for: items) != .libraryLocation {
                    Text(kind == .rawPhoto && items.allSatisfy { $0.source == .file }
                        ? L10n.text("同名 XMP 旁车文件")
                        : outputModeLabel(for: availableModes[0], items: items))
                        .foregroundStyle(.secondary)
                }
            } else if usesMenu {
                Menu {
                    Picker(title, selection: binding) {
                        ForEach(availableModes) { mode in
                            Text(outputModeLabel(for: mode, items: items)).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(outputModeLabel(for: selectedMode, items: items))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, ShutterMapDesign.outputControlVerticalPadding)
                }
                .menuStyle(.button)
                .modifier(ShutterMapActionControlStyle(
                    controlSize: ShutterMapDesign.outputControlSize
                ))
                .accessibilityLabel(title)
                .accessibilityValue(outputModeLabel(for: selectedMode, items: items))
                .accessibilityIdentifier(menuIdentifier)
                .disabled(!PhotoTaggerTaskGate.allowsOutputModeChange(
                    isProcessing: isProcessing,
                    hasPendingPhotoSave: !savingResultIDs.isEmpty
                ))
            } else {
                PhotoOutputNativePicker(
                    title: title,
                    modes: availableModes,
                    labels: availableModes.map { outputModeLabel(for: $0, items: items) },
                    identifier: menuIdentifier,
                    selection: binding
                )
                #if os(iOS)
                // UIKit retains its own animator. The SwiftUI Mac picker
                // shares the surrounding layout's selection transaction.
                .transaction { $0.animation = nil }
                #endif
                #if os(macOS)
                .controlSize(ShutterMapDesign.outputControlSize)
                #endif
                .disabled(!PhotoTaggerTaskGate.allowsOutputModeChange(
                    isProcessing: isProcessing,
                    hasPendingPhotoSave: !savingResultIDs.isEmpty
                ))
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .frame(minHeight: ShutterMapDesign.compactControlHeight)
                #endif
            }

        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.output-group.\(kind.rawValue)")
    }

    private func outputModeTitle(
        _ title: String, kind: TaggedMediaKind, items: [PhotoTaggerDefaultOutputItem] = []
    ) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            HStack(spacing: 0) {
                selectionOutputTitle(title)
                    .accessibilityAddTraits(.isHeader)
                ShutterMapInfoButton(
                    accessibilityLabel: L10n.text("了解输出方式"),
                    title: L10n.text("输出方式"),
                    message: outputHelpMessage(for: kind, items: items)
                )
                .accessibilityIdentifier(outputGroups.count > 1
                    ? "photos.output-help.\(kind.rawValue)" : "photos.output-help")
            }
            if outputGroups.first == kind || outputGroups.isEmpty {
                if dynamicTypeSize.isAccessibilitySize {
                    undoPhotoEditsButton.frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    Spacer(minLength: 12)
                    undoPhotoEditsButton
                }
            }
        }
    }

    private var rawCopyOutputLabel: String {
        switch PhotoTaggerCopyOutputLabelPolicy.kind(
            for: defaultOutputItems(
                urls: selectedURLs,
                mediaKinds: mediaKindsByURL,
                origins: originsByURL
            )
        ) {
        case .xmpSidecars:
            return L10n.text("同名 XMP 旁车文件")
        default:
            return outputModeLabel(for: .copy)
        }
    }

    private func outputModeLabel(
        for mode: PhotoOutputMode,
        items: [PhotoTaggerDefaultOutputItem]? = nil
    ) -> String {
        switch mode {
        case .copy:
            switch PhotoTaggerCopyOutputLabelPolicy.kind(
                for: items ?? defaultOutputItems(
                    urls: selectedURLs,
                    mediaKinds: mediaKindsByURL,
                    origins: originsByURL
                )
            ) {
            case .mediaCopies:
                return L10n.text("导出副本")
            case .mediaCopiesWithMatchOnlyMedia:
                return L10n.text("导出副本（部分媒体仅匹配）")
            case .matchOnlyMedia:
                return L10n.text("仅匹配位置（不导出副本）")
            case .xmpSidecars:
                return L10n.text("导出 XMP")
            case .xmpAndMediaCopies:
                return L10n.text("XMP 与媒体副本")
            case .xmpAndMediaCopiesWithMatchOnlyMedia:
                return L10n.text("XMP 与媒体副本（部分仅匹配）")
            case .xmpWithMatchOnlyMedia:
                return L10n.text("导出 XMP（部分媒体仅匹配）")
            }
        case .replace:
            if let items, !items.isEmpty,
               items.allSatisfy({ $0.mediaKind == .rawPhoto }),
               items.contains(where: { $0.source == .file }),
               items.contains(where: { if case .applePhotos = $0.source { return true }; return false }) {
                return L10n.text("XMP 与图库位置更新")
            }
            switch PhotoTaggerReplaceOutputLabelPolicy.kind(
                for: items ?? defaultOutputItems(
                    urls: selectedURLs,
                    mediaKinds: mediaKindsByURL,
                    origins: originsByURL
                )
            ) {
            case .originalFiles:
                return L10n.text("更新原文件")
            case .applePhotos:
                return L10n.text("更新 Apple 照片")
            case .libraryLocation:
                return L10n.text("更新图库位置")
            case .filesAndApplePhotos:
                return "\(L10n.text("更新原文件")) / \(L10n.text("更新 Apple 照片"))"
            }
        }
    }

    private var exportDestinationControl: some View {
        sourceColumnsLayout {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("导出位置")
                    .fixedSize(horizontal: false, vertical: true)
                if !showsPhotosExportDestination, let exportDirectoryURL {
                    Text(exportDirectoryURL.lastPathComponent)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .accessibilityIdentifier("photos.export-directory-name")
                        #if os(macOS)
                        .help(exportDirectoryURL.path)
                        #endif
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                exportDirectoryButton
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .font(ShutterMapDesign.rowTitleFont)
        .frame(minHeight: ShutterMapDesign.compactControlHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.export-destination-row")
    }

    private var exportDirectoryButton: some View {
        Menu {
            Button {
                acceptExportDestination(directory: nil, photos: true)
            } label: {
                Label(L10n.text("Apple 照片"), systemImage: showsPhotosExportDestination ? "checkmark" : "photo.on.rectangle")
            }
            .disabled(!canExportCopiesToPhotos)
            .accessibilityIdentifier("photos.export-to-library")
            Button {
                #if os(macOS)
                _ = chooseExportDirectory(replacingCurrent: true)
                #else
                pendingExportAction = nil
                showingExportDirectoryPicker = true
                #endif
            } label: {
                Label("文件", systemImage: showsPhotosExportDestination ? "folder" : "checkmark")
            }
            .accessibilityIdentifier("photos.export-to-folder")
        } label: {
            // Keep the native menu's presentation source centered on its text.
            // Column alignment belongs outside Menu; a flexible label makes
            // the system animate from the empty half-row instead of the link.
            Text(exportDestinationLabel)
                .fixedSize()
                .frame(minWidth: ShutterMapDesign.infoButtonHitSize,
                       minHeight: ShutterMapDesign.compactControlHeight)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .font(ShutterMapDesign.rowTitleFont)
        .tint(.blue)
        .foregroundStyle(canChangeExportDestination ? Color.blue : Color.secondary)
        .menuIndicator(.hidden)
        .accessibilityLabel(L10n.text("选择导出位置"))
        .accessibilityValue(exportDestinationLabel)
        .accessibilityIdentifier("photos.export-destination")
        .accessibilityHidden(!hasCopyOutput)
        .disabled(!hasCopyOutput || !canChangeExportDestination)
    }

    private var canChangeExportDestination: Bool {
        PhotoTaggerTaskGate.allowsExportDestinationChange(
            isLoadingLibrary: isLoadingLibrary,
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty
        )
    }

    private var showsPhotosExportDestination: Bool {
        exportsToPhotos && (selectedURLs.isEmpty || exportPresentationAllowsPhotos)
    }

    // Once the last copy group is deselected, the destination is only fading
    // out. Keep its label and RAW hint stable until it has left the screen.
    private var exportPresentationAllowsPhotos: Bool {
        hasCopyOutput ? canExportCopiesToPhotos : retainedExportAllowsPhotos
    }

    private var exportDestinationLabel: String {
        L10n.text(showsPhotosExportDestination ? "Apple 照片" : "文件")
    }

    private var canExportCopiesToPhotos: Bool {
        let currentModes = modeByURL
        return PhotoCopyDestinationPolicy.allowsPhotos(copyMediaKinds: selectedURLs.compactMap { url in
            guard currentModes[url] == .copy else { return nil }
            return mediaKindsByURL[url] ?? TaggedMediaKind.infer(from: url)
        })
    }

    #if os(macOS)
    private var suggestedExportDirectory: URL? {
        guard !selectedURLs.isEmpty,
              selectedURLs.allSatisfy({ url in
                  if case .file = originsByURL[url] { return true }
                  return false
              }) else { return nil }
        let directories = Set(selectedURLs.compactMap { url -> URL? in
            guard case .file = originsByURL[url] else { return nil }
            return url.deletingLastPathComponent().standardizedFileURL
        })
        return directories.count == 1 ? directories.first : nil
    }
    #endif

    private func prepareExportDirectory(for action: PhotoExportPendingAction) -> Bool {
        if exportsToPhotos {
            if canExportCopiesToPhotos { return true }
            // Switching a RAW group back to copy can invalidate a previously
            // chosen library destination. Request a folder for those sidecars.
            exportsToPhotos = false
        }
        #if os(macOS)
        return chooseExportDirectory()
        #else
        if exportDirectoryAccess?.canCreateAndRemoveFile() == true {
            return true
        }
        expiredExportDirectoryURL = exportDirectoryAccess?.url ?? expiredExportDirectoryURL
        exportDirectoryAccess = nil
        pendingExportAction = action
        showingExportDirectoryPicker = true
        return false
        #endif
    }

    #if os(iOS)
    private func handleExportDirectorySelection(_ result: Result<[URL], Error>) {
        let action = pendingExportAction
        pendingExportAction = nil
        guard PhotoTaggerTaskGate.allowsExportDestinationChange(
            isLoadingLibrary: isLoadingLibrary,
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty
        ) else {
            expiredExportDirectoryURL = nil
            return
        }
        switch result {
        case .success(let directories):
            guard let directory = directories.first else {
                expiredExportDirectoryURL = nil
                return
            }
            guard let access = PhotoExportDirectoryAccess.writableDirectory(directory) else {
                expiredExportDirectoryURL = nil
                statusMessage = L10n.text("无法写入所选文件夹，请选择其他导出位置。")
                return
            }
            acceptExportDestination(directory: access, photos: false)
            switch action {
            case .match: processPhotos()
            case .retryFailed: processPhotos(retryingFailedOnly: true)
            case nil: break
            }
        case .failure(let error):
            expiredExportDirectoryURL = nil
            let cocoaError = error as NSError
            if !(error is CancellationError)
                && !(cocoaError.domain == NSCocoaErrorDomain
                     && cocoaError.code == NSUserCancelledError) {
                statusMessage = error.localizedDescription
            }
        }
    }
    #endif

    #if os(macOS)
    @discardableResult
    private func chooseExportDirectory(replacingCurrent: Bool = false) -> Bool {
        guard PhotoTaggerTaskGate.allowsExportDestinationChange(
            isLoadingLibrary: isLoadingLibrary,
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty
        ) else { return false }
        if !replacingCurrent, let exportDirectoryAccess {
            if exportDirectoryAccess.canCreateAndRemoveFile() {
                return true
            }
            // The folder may have been removed, unmounted, or had its
            // permission revoked since it was selected. Re-prompt instead of
            // starting a batch whose every output is already known to fail.
            expiredExportDirectoryURL = exportDirectoryAccess.url
            self.exportDirectoryAccess = nil
        }
        if !replacingCurrent,
           let suggestedExportDirectory,
           let access = PhotoExportDirectoryAccess.writableDirectory(suggestedExportDirectory) {
            expiredExportDirectoryURL = nil
            exportDirectoryAccess = access
            return true
        }

        let panel = NSOpenPanel()
        panel.title = L10n.text("选择导出位置")
        panel.message = L10n.text("匹配完成后将直接写入此文件夹，不再使用分享菜单。")
        panel.prompt = L10n.text("选择")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = exportDirectoryURL ?? expiredExportDirectoryURL ?? suggestedExportDirectory

        guard panel.runModal() == .OK, let directory = panel.url else {
            expiredExportDirectoryURL = nil
            return false
        }
        guard let access = PhotoExportDirectoryAccess.writableDirectory(directory) else {
            expiredExportDirectoryURL = nil
            statusMessage = L10n.text("无法写入所选文件夹，请选择其他导出位置。")
            return false
        }
        acceptExportDestination(directory: access, photos: false)
        return true
    }
    #endif

    private func acceptExportDestination(directory: PhotoExportDirectoryAccess?, photos: Bool) {
        guard PhotoTaggerTaskGate.allowsExportDestinationChange(
            isLoadingLibrary: isLoadingLibrary,
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty
        ) else {
            expiredExportDirectoryURL = nil
            return
        }
        let previousDirectoryURL = exportDirectoryURL ?? expiredExportDirectoryURL
        let changed = PhotoTaggerRetryPolicy.exportDestinationDidChange(
            previousExportsToPhotos: exportsToPhotos,
            previousDirectoryURL: previousDirectoryURL,
            newExportsToPhotos: photos,
            newDirectoryURL: directory?.url
        )
        expiredExportDirectoryURL = nil
        // The picker can renew a grant for the same path. Keep it even when
        // there is no destination change and the existing results stay visible.
        exportDirectoryAccess = directory
        guard changed else { return }
        releaseCurrentOutputSession()
        exportsToPhotos = photos
        results = []
        locationRemovalResults = []
        isShowingDetailedResults = false
        replacementOutcomes = [:]
        copyDeliveryOutcomes = nil
        savedResultIDs = []
        savingResultIDs = []
        processedMode = nil
        processedModeByURL = [:]
        statusMessage = nil
    }

    #if os(macOS)
    private func exportExistingResult(resultID: UUID, sourceURL: URL) {
        guard !isProcessing, !isLoadingLibrary, savingResultIDs.isEmpty else { return }
        let selectionToken = mediaSelectionToken
        let outputSessionLease = appOwnedOutputSessionLease
        // A retained success from an earlier retry can belong to a different
        // session than appOwnedOutputSessionLease. Protect its actual directory.
        let sourceLease = PhotoTaggerOutputSessionStore.retainSession(
            sourceURL.deletingLastPathComponent()
        )
        let directoryAccess = exportDirectoryAccess
        let panel = NSSavePanel()
        panel.title = L10n.text("另存导出结果")
        panel.prompt = L10n.text("导出")
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = sourceURL.lastPathComponent
        panel.directoryURL = exportDirectoryURL ?? suggestedExportDirectory
        if let contentType = UTType(filenameExtension: sourceURL.pathExtension) {
            panel.allowedContentTypes = [contentType]
        }

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        guard destinationURL.standardizedFileURL != sourceURL.standardizedFileURL else {
            statusMessage = L10n.text("文件已在所选位置。")
            return
        }
        guard selectionToken == mediaSelectionToken,
              !isProcessing, !isLoadingLibrary, savingResultIDs.isEmpty,
              results.contains(where: { $0.id == resultID }) else { return }
        let destinationAccess = PhotoExportDirectoryAccess(destinationURL)
        savingResultIDs.insert(resultID)
        exportingResultID = resultID
        let task = Task { @MainActor in
            defer {
                withExtendedLifetime(outputSessionLease) {}
                withExtendedLifetime(directoryAccess) {}
                withExtendedLifetime(destinationAccess) {}
                if selectionToken == mediaSelectionToken {
                    savingResultIDs.remove(resultID)
                    photoSaveTasks[resultID] = nil
                    if exportingResultID == resultID { exportingResultID = nil }
                }
            }
            do {
                try await PhotoTaggerResultFileExporter.export(
                    sourceURL: sourceURL, destinationURL: destinationURL,
                    retaining: sourceLease
                )
                guard selectionToken == mediaSelectionToken,
                      results.contains(where: { $0.id == resultID }) else { return }
                statusMessage = L10n.format("已导出至：%@", destinationURL.path)
            } catch {
                guard selectionToken == mediaSelectionToken,
                      results.contains(where: { $0.id == resultID }) else { return }
                statusMessage = L10n.format("导出失败：%@", error.localizedDescription)
            }
        }
        photoSaveTasks[resultID] = task
    }

    private func exportExistingResultButton(
        resultID: UUID,
        sourceURL: URL,
        title: String
    ) -> some View {
        Button { exportExistingResult(resultID: resultID, sourceURL: sourceURL) } label: {
            HStack(spacing: 7) {
                if exportingResultID == resultID {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "square.and.arrow.down")
                }
                Text(L10n.text(title))
            }
        }
        .buttonStyle(.bordered)
        .disabled(isProcessing || isLoadingLibrary || !savingResultIDs.isEmpty)
        .accessibilityValue(exportingResultID == resultID ? L10n.text("正在处理…") : "")
        .accessibilityIdentifier("photos.export-existing-result")
    }
    #endif

    private var libraryLoadingRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(
                    L10n.format(
                        "正在准备 Apple 照片 %lld/%lld…",
                        Int64(libraryLoadCompletedCount),
                        Int64(libraryLoadTotalCount)
                    )
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if libraryLoadTotalCount > 1 {
                ProgressView(
                    value: Double(libraryLoadCompletedCount),
                    total: Double(libraryLoadTotalCount)
                )
            }

            if libraryLoadShowsCloudHint {
                Text(
                    "Apple“照片”正在准备所选项目。仅在 iCloud 的照片可能需要下载；用于更新图库位置的视频不会预先下载原片。连续 2 分钟没有载入进展时会自动取消。"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            photoCancelButton(identifier: "photos.cancel-library-load") {
                cancelLibraryLoad(
                    status: L10n.text("已取消载入 Apple 照片。"),
                    resetPicker: true
                )
            }
        }
    }

    private func photoCancelButton(
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text("取消")
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ShutterMapActionControlStyle(tint: .gray))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier(identifier)
    }

    // Source and destination share the same columns and accessibility stacking.
    private var sourceColumnsLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
    }

    private var sourceSelectionButtons: some View {
        sourceColumnsLayout {
            photoLibraryPicker
            filePickerButton
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photos.source-choices")
    }

    private func sourceSelectionLabel(_ title: String, systemImage: String) -> some View {
        PhotoSourceSelectionLabel(title: title, systemImage: systemImage)
    }

    private var photoLibraryPicker: some View {
        Button {
            preparePhotoLibraryPicker()
        } label: {
            sourceSelectionLabel("Apple 照片", systemImage: "photo.on.rectangle")
        }
        // The entry stays neutral; the stable page host styles the picker.
        .modifier(ShutterMapActionControlStyle(tint: .gray))
        .disabled(isProcessing || isLoadingLibrary || !savingResultIDs.isEmpty)
    }

    private func preparePhotoLibraryPicker() {
        Task {
            var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .notDetermined {
                status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            if status != .authorized && status != .limited {
                statusMessage = L10n.text(
                    "未授予照片图库访问权限；仍可选择并导出副本，但无法读取图库原名或更新原项目。"
                )
            }
            showingPhotoLibraryPicker = true
        }
    }

    private var supportedMediaFileTypes: [UTType] {
        TaggedMediaKind.supportedFileContentTypes
    }

    private var filePickerButton: some View {
        Button {
            showingFileImporter = true
        } label: {
            sourceSelectionLabel("文件", systemImage: "folder")
        }
        .modifier(ShutterMapActionControlStyle(tint: .gray))
        .disabled(isProcessing || isLoadingLibrary || !savingResultIDs.isEmpty)
    }

    private func handleMediaFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let rawURLs):
            let urls = PhotoTaggerFileImportSelectionPolicy.deduplicatedURLs(rawURLs)
            cancelLibraryLoad(status: nil, resetPicker: false)
            clearSelectedMediaState(clearStatus: true)
            selectedURLs = urls
            let importedOrigins: [URL: PhotoInputOrigin] = Dictionary(
                uniqueKeysWithValues: urls.map { ($0, .file) }
            )
            originsByURL = importedOrigins
            displayNamesByURL = Dictionary(
                uniqueKeysWithValues: urls.map { ($0, $0.lastPathComponent) }
            )
            fallbackCaptureDatesByURL = [:]
            let importedKinds = Dictionary(uniqueKeysWithValues: urls.compactMap { url in
                TaggedMediaKind.infer(from: url).map { (url, $0) }
            })
            mediaKindsByURL = importedKinds
            outputMode = defaultOutputMode(
                for: urls,
                mediaKinds: importedKinds,
                origins: importedOrigins
            )
            availabilityIssuesByURL = [:]
            ignoreEmptyLibrarySelectionChange = true
            librarySelection = []
            exportDirectoryAccess = nil
            expiredExportDirectoryURL = nil
            isLoadingLibrary = false
            libraryLoadCompletedCount = 0
            libraryLoadTotalCount = 0
            libraryLoadShowsCloudHint = false
            statusMessage = nil
        case .failure(let error):
            statusMessage = error.localizedDescription
        }
    }

    private func sourceActionLabel(
        _ title: String,
        systemImage: String,
        showsProgress: Bool = false
    ) -> some View {
        Label {
            Text(L10n.text(title))
        } icon: {
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: systemImage)
            }
        }
        .labelStyle(ShutterMapActionLabelStyle())
        .foregroundStyle(.tint)
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var processButton: some View {
        #if os(macOS)
        let tint = hasReplacementOutput ? PhotoOutputMode.replace.actionTint : ShutterMapDesign.enabledSwitchTint
        #else
        let tint = (hasReplacementOutput ? PhotoOutputMode.replace : .copy).actionTint
        #endif
        return Button {
            guard purchase.requireFullAccess(in: purchaseOfferPresentationTarget) else { return }
            processPhotos()
        } label: {
            HStack(spacing: 8) {
                if store.isLoadingHistory {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("正在载入地点…")
                } else if isProcessing && !isClearingLocations && !isUndoingPhotoEdits {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(
                        hasMixedOutput ? L10n.text("正在处理…")
                            : (hasReplacementOutput ? L10n.text("正在更新…") : L10n.text("正在写入…"))
                    )
                } else {
                    #if os(macOS)
                    // Keep both symbols in the same slot while the surrounding
                    // layout moves; replacing a symbol can animate it vertically.
                    ZStack {
                        Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                            .opacity(hasReplacementOutput ? 1 : 0)
                        Image(systemName: "wand.and.stars")
                            .opacity(hasReplacementOutput ? 0 : 1)
                    }
                    #else
                    Image(
                        systemName: hasReplacementOutput
                            ? "arrow.trianglehead.2.clockwise.rotate.90"
                            : "wand.and.stars"
                    )
                    .id(hasReplacementOutput)
                    .transition(.identity)
                    #endif
                    Text(
                        hasMixedOutput ? L10n.text("匹配并处理")
                            : (hasReplacementOutput ? L10n.text("匹配并更新") : L10n.text("匹配并导出"))
                    )
                }
            }
            .contentTransition(.identity)
            .padding(.vertical, PhotoProcessButtonMetrics.nativeHeight(for: dynamicTypeSize) / 2)
            .lineLimit(nil)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ShutterMapActionControlStyle(
            tint: tint,
            isProminent: true
        ))
        .accessibilityIdentifier("photos.process-action")
        .accessibilityHint(
            hasMixedOutput
                ? L10n.text("仅更新所选为更新方式的媒体；其余项目按所选方式导出。RAW 原文件始终不会被修改。")
                : (hasReplacementOutput
                    ? L10n.text("匹配后直接更新所选项目；RAW 仅更新照片图库位置，原文件不变")
                    : L10n.text("匹配拍摄时间与地点；RAW 生成 XMP，其他支持的媒体生成带位置信息的副本"))
        )
        .disabled(
            !PhotoTaggerTaskGate.allowsProcessing(
                hasSelection: !selectedURLs.isEmpty,
                hasPoints: !store.points.isEmpty,
                isLoadingHistory: store.isLoadingHistory,
                isLoadingLibrary: isLoadingLibrary,
                isProcessing: isProcessing,
                hasPendingPhotoSave: !savingResultIDs.isEmpty,
                isImportingGPX: isImportingGPX || gpxCoordinateImport.isChoosing || isImportingExternalGPX
            )
        )
    }

    private func clearTarget(for url: URL) -> PhotoClearTarget {
        PhotoClearTarget(url: url, kind: mediaKindsByURL[url], origin: originsByURL[url],
                         modificationDate: selectedLibraryModificationDatesByURL[url],
                         providerOnly: providerOnlyCopyURLs.contains(url))
    }

    private var clearTargets: Set<PhotoClearTarget> { Set(selectedURLs.lazy.map(clearTarget(for:))) }

    private var editableClearSelectionContainsLibrary: Bool {
        selectedURLs.contains { url in
            guard clearTarget(for: url) == .editable else { return false }
            if case .applePhotos = originsByURL[url] { return true }
            return false
        }
    }

    private var editableClearSelectionContainsFiles: Bool {
        selectedURLs.contains { url in
            guard clearTarget(for: url) == .editable else { return false }
            if case .applePhotos = originsByURL[url] { return false }
            return true
        }
    }

    private func clearConfirmationMessage(for targets: Set<PhotoClearTarget>) -> String {
        let hasEditable = targets.contains(.editable)
        let primaryParagraph: String
        if !hasEditable {
            primaryParagraph = L10n.text("只清除图库位置，RAW 原片保持不变。可点“撤回”恢复图库位置。")
        } else if editableClearSelectionContainsLibrary && editableClearSelectionContainsFiles {
            primaryParagraph = L10n.text("清除会直接修改所选文件，并更新图库中的当前版本（即使选择了“导出副本”）；图库中未修改的原片仍可能保留相关信息。可点“撤回”恢复。")
        } else if editableClearSelectionContainsLibrary {
            primaryParagraph = L10n.text("清除会更新图库中的当前版本（即使选择了“导出副本”）；未修改的原片仍可能保留相关信息。可点“撤回”恢复。")
        } else {
            primaryParagraph = L10n.text("清除会直接修改可清除的原件，即使选择了“导出副本”。可点“撤回”恢复。")
        }
        var paragraphs = [primaryParagraph]
        if targets.contains(.fileRAW) { paragraphs.append(L10n.text("从“文件”选择的 RAW 会跳过。")) }
        if targets.contains(.readOnlyLibrary) { paragraphs.append(L10n.text("无法确认图库原件版本的项目会跳过。")) }
        if hasEditable && targets.contains(.libraryRAW) { paragraphs.append(L10n.text("图库中的 RAW 只能清除图库位置。写入信息请在 XMP 旁车文件中管理。")) }
        return paragraphs.joined(separator: "\n\n")
    }

    private var clearHelpMessage: String {
        let targets = clearTargets
        if targets.isDisjoint(with: [.editable, .libraryRAW]) {
            return [targets.contains(.readOnlyLibrary) ? L10n.text("无法确认所选图库原件的当前版本，暂时不能清除其信息。请重新选择图库原件。") : nil,
                    targets.contains(.fileRAW) ? L10n.text("从“文件”选择的 RAW 不支持清除信息。可在 XMP 旁车文件中管理位置信息和写入信息。") : nil]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
        let confirmation = clearConfirmationMessage(for: targets)
        guard targets.contains(.editable) else { return confirmation }
        return L10n.text("可以单独清除位置信息，也可以清除写入信息（作者、邮箱、网址和版权）。选择“全部清除”会同时移除这两类信息。") + "\n\n" + confirmation
    }

    private var canClearPhotoLocations: Bool {
        PhotoTaggerTaskGate.allowsLocationClearing(
            hasPhotos: !clearTargets.isDisjoint(with: [.editable, .libraryRAW]),
            isLoadingLibrary: isLoadingLibrary,
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty,
            isImportingGPX: isImportingGPX || gpxCoordinateImport.isChoosing
        )
    }

    private var clearPhotoLocationsButton: some View {
        Button { showingLocationClearConfirmation = true } label: {
            PhotoInformationActionLabel(systemImage: "eraser", isBusy: isClearingLocations)
        }
        .modifier(PhotoInformationActionStyle(isAvailable: canClearPhotoLocations))
        .accessibilityIdentifier("photos.clear-location-action")
        .accessibilityLabel(L10n.text("清除信息"))
        .accessibilityHint(L10n.text("选择要清除的信息"))
        .disabled(!canClearPhotoLocations)
        .confirmationDialog("清除信息", isPresented: $showingLocationClearConfirmation,
                            titleVisibility: .visible) {
            Button("清除位置信息", role: .destructive) { clearPhotoInformation(.location) }
                .accessibilityIdentifier("photos.confirm-clear-location")
            if clearTargets.contains(.editable) {
                Button("清除写入信息", role: .destructive) { clearPhotoInformation(.writtenInformation) }
                    .accessibilityIdentifier("photos.confirm-clear-written-information")
                Button("全部清除", role: .destructive) { clearPhotoInformation(.all) }
                    .accessibilityIdentifier("photos.confirm-clear-all-information")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(clearConfirmationMessage(for: clearTargets))
        }
    }

    private var canUndoPhotoEdits: Bool {
        photoUndoHistory.hasChanges && !isProcessing && !isLoadingLibrary
            && savingResultIDs.isEmpty && !isImportingGPX && !gpxCoordinateImport.isChoosing
    }

    private var undoPhotoEditsButton: some View {
        Button { showingPhotoUndoConfirmation = true } label: {
            PhotoInformationActionLabel(systemImage: "arrow.uturn.backward", isBusy: isUndoingPhotoEdits)
        }
        .modifier(PhotoInformationActionStyle(isAvailable: canUndoPhotoEdits))
        .accessibilityIdentifier("photos.undo-action")
        .accessibilityLabel(L10n.text("撤回"))
        .accessibilityValue(L10n.format("可撤回 %lld 步", Int64(photoUndoHistory.operationCount)))
        .accessibilityHint(L10n.text("恢复原件，并删除该步导出的副本。"))
        .disabled(!canUndoPhotoEdits)
        .alert("撤回上一步操作？", isPresented: $showingPhotoUndoConfirmation) {
            Button("撤回", role: .destructive, action: undoPhotoEdits)
                .accessibilityIdentifier("photos.confirm-undo")
            Button("取消", role: .cancel) {}
        } message: {
            Text("恢复原件，并删除该步导出的副本。")
        }
    }

    private func undoPhotoEdits() {
        guard canUndoPhotoEdits, let batch = photoUndoHistory.currentBatch else { return }
        let undoHistory = photoUndoHistory
        focusedMetadataField = nil
        isProcessing = true
        isUndoingPhotoEdits = true
        statusMessage = nil
        let token = UUID()
        photoProcessingToken = token
        photoProcessingTask = Task { @MainActor in
            defer {
                isProcessing = false
                isUndoingPhotoEdits = false
                photoProcessingTask = nil
            }
            let report = await undoHistory.undo()
            let restoredAssetIdentifiers = PhotoLibrarySelectionRefreshPolicy
                .restoredAssetIdentifiers(afterUndo: report)
            // A Photos exchange can commit before its readback fails. Follow
            // the committed identity even while the recovery entry is retained.
            applyLibraryIdentifierChanges(report.libraryIdentifierChanges)
            let batchID = ObjectIdentifier(batch)
            if report.restoredCount > 0 {
                locationRemovalResults = []
                if !clearUndoBatchIDs.contains(batchID) {
                    results = []
                    replacementOutcomes = [:]
                    copyDeliveryOutcomes = nil
                    savedResultIDs = []
                    isShowingDetailedResults = false
                }
            }
            if !batch.hasChanges { clearUndoBatchIDs.remove(batchID) }
            // Only a changed library asset has a new selected version.
            // Undoing exports must retain unrelated provider-only copies.
            var selectionRefreshWarning: String?
            for url in selectedURLs {
                if case .applePhotos(let identifier?, _, _, _) = originsByURL[url],
                   restoredAssetIdentifiers.contains(identifier) {
                    if let warning = await refreshSelectedPhotoAfterLibraryChange(
                        sourceURL: url, assetIdentifier: identifier, processingToken: token) {
                        selectionRefreshWarning = warning
                    }
                }
            }
            let completionMessage = report.errors.first.map {
                L10n.format("已撤回 %lld 个项目。%@", Int64(report.restoredCount), $0)
            } ?? L10n.format("已撤回 %lld 个项目。", Int64(report.restoredCount))
            statusMessage = [completionMessage, selectionRefreshWarning]
                .compactMap { $0 }.joined(separator: "\n")
        }
    }

    @ViewBuilder
    private var locationRemovalSummary: some View {
        if !locationRemovalResults.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.format(
                    "已处理 %lld 项，未处理 %lld 项",
                    Int64(locationRemovalResults.filter(\.succeeded).count),
                    Int64(locationRemovalResults.filter { !$0.succeeded }.count)
                ))
                if locationRemovalResults.count > 1 {
                    Button(isShowingClearDetails ? "收起详情" : "查看详情") {
                        isShowingClearDetails.toggle()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
                if locationRemovalResults.count == 1 || isShowingClearDetails {
                    ForEach(locationRemovalResults) { result in
                        Text("\(result.sourceName)：\(result.message)")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                let outputURLs = locationRemovalResults.compactMap(\.outputURL)
                if !outputURLs.isEmpty {
                    #if os(iOS)
                    PhotoTaggerShareButton(urls: outputURLs, sessionURL: appOwnedOutputSessionURL,
                        directoryURL: exportDirectoryURL) {
                        Label("导出已清除位置的副本", systemImage: "square.and.arrow.up")
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(ShutterMapActionControlStyle())
                    .accessibilityIdentifier("photos.share-cleared-copies")
                    #else
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(outputURLs)
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(ShutterMapActionControlStyle())
                    .accessibilityIdentifier("photos.show-cleared-copies")
                    #endif
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos.location-removal-results")
        }
    }

    @ViewBuilder
    private func resultRow(_ result: TaggedPhotoResult) -> some View {
        switch result.outcome {
        case .failure(let message):
            VStack(alignment: .leading, spacing: 4) {
                ShutterMapStatusLabel(
                    title: result.sourceName,
                    systemImage: "xmark.circle.fill",
                    color: .red,
                    verbatimTitle: true
                )
                .accessibilityValue(L10n.text("未匹配或无法处理"))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let availabilityMessage = availabilityResultMessage(
                    for: result.sourceURL
                ) {
                    Text(availabilityMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

        case .matchedOnly(
            let point,
            let captureDate,
            let difference,
            let mediaKind,
            let outputMessage
        ):
            let resultMode = processedOutputMode(for: result)
            let locationWasUpdated = PhotoTaggerResultPresentationPolicy.hasConfirmedLocationOnlyUpdate(
                result: result,
                mode: resultMode,
                replacementOutcomes: replacementOutcomes
            )
            let outputNotice = availabilityResultMessage(for: result.sourceURL) ?? outputMessage
            VStack(alignment: .leading, spacing: 8) {
                resultStatusLabel(result)
                Text("拍摄 \(captureDate.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote)
                Text(L10n.format(
                    "%.5f, %.5f · 相差 %.0f 分钟",
                    point.latitude,
                    point.longitude,
                    difference / 60
                ))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                if locationWasUpdated {
                    Text(L10n.text("已更新位置；作者、邮箱、网址和版权未写入。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if PhotoTaggerResultPresentationPolicy.shouldShowOutputNotice(
                        outputNotice,
                        replacementOutcome: resultMode == .replace ? replacementOutcomes[result.id] : nil
                    ) {
                        ShutterMapStatusLabel(
                            title: outputNotice,
                            systemImage: "exclamationmark.triangle.fill",
                            color: .orange
                        )
                        .font(.footnote)
                    }

                    if resultMode == .replace {
                        replacementResult(
                            resultID: result.id,
                            fallbackURL: nil,
                            point: point,
                            embeddedGPS: false,
                            mediaKind: mediaKind,
                            outputNotice: outputNotice
                        )
                    }
                }
            }
            .padding(.vertical, 4)

        case .success(
            let outputURL,
            let point,
            let captureDate,
            let difference,
            let embeddedGPS,
            let mediaKind
        ):
            VStack(alignment: .leading, spacing: 8) {
                resultStatusLabel(result)
                if case .failure(let message) = copyDeliveryOutcomes?[result.id] {
                    ShutterMapStatusLabel(
                        title: message, systemImage: "exclamationmark.circle.fill", color: .orange
                    )
                    .font(.footnote)
                }
                Text("拍摄 \(captureDate.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote)
                Text(L10n.format(
                    "%.5f, %.5f · 相差 %.0f 分钟",
                    point.latitude,
                    point.longitude,
                    difference / 60
                ))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)

                if mediaKind == .photo, !embeddedGPS,
                   PhotoTaggerResultPresentationPolicy.shouldShowOutputNotice(
                       L10n.text("此图片无法无损写入文件位置；存入或覆盖 Apple 照片时仍可写入图库位置。"),
                       replacementOutcome: processedOutputMode(for: result) == .replace
                           ? replacementOutcomes[result.id] : nil
                   ) {
                    ShutterMapStatusLabel(
                        title: "此图片无法无损写入文件位置；存入或覆盖 Apple 照片时仍可写入图库位置。",
                        systemImage: "exclamationmark.triangle.fill",
                        color: .orange
                    )
                    .font(.footnote)
                }

                if let availabilityMessage = availabilityResultMessage(
                    for: result.sourceURL
                ) {
                    ShutterMapStatusLabel(
                        title: availabilityMessage,
                        systemImage: "exclamationmark.triangle.fill",
                        color: .orange
                    )
                    .font(.footnote)
                }

                if mediaKind == .rawPhoto, outputURL != nil {
                    ShutterMapStatusLabel(
                        title: processedOutputMode(for: result) == .replace
                            ? L10n.text("RAW 原片未修改；写入信息已保存为 XMP，可单独导出。")
                            : L10n.text("RAW 原文件未修改；已生成同名 XMP 旁车文件。"),
                        systemImage: "checkmark.shield.fill",
                        color: .green
                    )
                    .font(.footnote)
                }

                if processedOutputMode(for: result) == .replace {
                    replacementResult(
                        resultID: result.id,
                        fallbackURL: outputURL,
                        point: point,
                        embeddedGPS: embeddedGPS,
                        mediaKind: mediaKind
                    )
                } else if let outputURL {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            resultActions(
                                resultID: result.id,
                                outputURL: outputURL,
                                point: point,
                                embeddedGPS: embeddedGPS,
                                mediaKind: mediaKind
                            )
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            resultActions(
                                resultID: result.id,
                                outputURL: outputURL,
                                point: point,
                                embeddedGPS: embeddedGPS,
                                mediaKind: mediaKind
                            )
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func resultStatusLabel(_ result: TaggedPhotoResult) -> some View {
        let state = PhotoTaggerResultPresentationPolicy.outputState(
            result: result,
            mode: processedOutputMode(for: result),
            replacementOutcome: replacementOutcomes[result.id],
            copyDeliveryOutcome: copyDeliveryOutcomes?[result.id],
            expectsCopyDelivery: copyDeliveryOutcomes != nil
        )
        switch state {
        case .completed:
            ShutterMapStatusLabel(
                title: result.sourceName,
                systemImage: "checkmark.circle.fill",
                color: .green,
                verbatimTitle: true
            )
            .accessibilityValue(L10n.text("地点已匹配"))
        case .pending where isProcessing:
            ShutterMapStatusLabel(
                title: result.sourceName,
                systemImage: "clock",
                color: .secondary,
                verbatimTitle: true
            )
            .accessibilityValue(L10n.text("正在处理结果…"))
        case .pending, .failed:
            ShutterMapStatusLabel(
                title: result.sourceName,
                systemImage: "exclamationmark.circle.fill",
                color: .orange,
                verbatimTitle: true
            )
            .accessibilityValue(L10n.text("地点已匹配，但输出失败"))
        }
    }

    private func preflightFailureRow(
        _ failure: PhotoLibraryPreflightFailure
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ShutterMapStatusLabel(
                title: failure.sourceName,
                systemImage: "xmark.circle.fill",
                color: .red,
                verbatimTitle: true
            )
            .accessibilityValue(L10n.text("载入失败，未参与匹配"))
            Text(libraryIssueReason(failure.issue))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(L10n.text("缺少足够的图库信息，未参与匹配。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func availabilityResultMessage(for url: URL) -> String? {
        guard let issue = availabilityIssuesByURL[url] else { return nil }
        switch issue {
        case .metadataOnlyVideo:
            return nil
        case .cloudAssetUnavailable:
            return L10n.text(
                "已匹配地点，但原片当前不在本机；完成 iCloud 下载后才能导出媒体副本。"
            )
        case .missingResource:
            return L10n.text(
                "已匹配地点，但 Apple“照片”报告原始资源缺失或损坏；这不是 iCloud 正在同步的状态。"
            )
        case .permissionDenied:
            return L10n.text(
                "已匹配地点，但照片访问权限受限，当前不能导出媒体副本。"
            )
        case .unreadableMedia:
            return L10n.text(
                "已匹配地点，但媒体内容无法读取或可能已损坏，当前不能导出副本。"
            )
        }
    }

    @ViewBuilder
    private func resultActions(
        resultID: UUID,
        outputURL: URL,
        point: LocationPoint,
        embeddedGPS: Bool,
        mediaKind: TaggedMediaKind
    ) -> some View {
        #if os(iOS)
        if mediaKind == .rawPhoto {
            PhotoTaggerShareButton(urls: [outputURL] + (results.first { $0.id == resultID }?.pairedVideoURL.map { [$0] } ?? []), sessionURL: appOwnedOutputSessionURL,
                directoryURL: exportDirectoryURL) {
                Label("导出 XMP", systemImage: "doc.badge.arrow.up")
            }
            .buttonStyle(.bordered)
        } else if embeddedGPS {
            PhotoTaggerShareButton(urls: [outputURL] + (results.first { $0.id == resultID }?.pairedVideoURL.map { [$0] } ?? []), sessionURL: appOwnedOutputSessionURL,
                directoryURL: exportDirectoryURL) {
                Label("导出副本", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
        }
        #endif

        if mediaKind != .rawPhoto {
            saveToPhotosButton(
                resultID: resultID, outputURL: outputURL,
                point: point, mediaKind: mediaKind
            )
        }
    }

    private func saveToPhotosButton(
        resultID: UUID,
        outputURL: URL,
        point: LocationPoint,
        mediaKind: TaggedMediaKind,
        title: String = "存入照片"
    ) -> some View {
        Button {
            saveToPhotos(
                resultID: resultID, url: outputURL,
                mediaKind: mediaKind, point: point
            )
        } label: {
            if savingResultIDs.contains(resultID), exportingResultID != resultID {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在存入…")
                }
            } else {
                Label(
                    savedResultIDs.contains(resultID)
                        ? L10n.text("已存入照片") : L10n.text(title),
                    systemImage: savedResultIDs.contains(resultID) ? "checkmark" : "photo.badge.plus"
                )
            }
        }
        .buttonStyle(.bordered)
        .disabled(isProcessing || savedResultIDs.contains(resultID) || savingResultIDs.contains(resultID))
    }

    @ViewBuilder
    private func replacementResult(
        resultID: UUID,
        fallbackURL: URL?,
        point: LocationPoint,
        embeddedGPS: Bool,
        mediaKind: TaggedMediaKind,
        outputNotice: String? = nil
    ) -> some View {
        switch replacementOutcomes[resultID] {
        case .success(let message):
            ShutterMapStatusLabel(
                title: message,
                systemImage: "checkmark.seal.fill",
                color: .green
            )
                .font(.footnote)
        case .locationOnly(let message):
            VStack(alignment: .leading, spacing: 6) {
                ShutterMapStatusLabel(
                    title: message,
                    systemImage: "checkmark.seal.fill",
                    color: .green
                )
                    .font(.footnote)
                if mediaKind == .rawPhoto, let fallbackURL {
                    #if os(macOS)
                    exportExistingResultButton(
                        resultID: resultID, sourceURL: fallbackURL, title: "另存 XMP…"
                    )
                    #else
                    PhotoTaggerShareButton(urls: [fallbackURL], sessionURL: appOwnedOutputSessionURL,
                        directoryURL: exportDirectoryURL) {
                        Label("导出 XMP", systemImage: "doc.badge.arrow.up")
                    }.buttonStyle(.bordered)
                    #endif
                }
                if embeddedGPS, let fallbackURL {
                    #if os(macOS)
                    exportExistingResultButton(
                        resultID: resultID, sourceURL: fallbackURL,
                        title: "另存含写入信息的副本…"
                    )
                    #else
                    PhotoTaggerShareButton(urls: [fallbackURL], sessionURL: appOwnedOutputSessionURL,
                        directoryURL: exportDirectoryURL) {
                        Label("导出含写入信息的原格式副本", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    #endif
                }
            }
        case .failure(let message):
            VStack(alignment: .leading, spacing: 6) {
                ShutterMapStatusLabel(
                    title: PhotoTaggerResultPresentationPolicy.replacementFailureMessage(
                        message, outputNotice: outputNotice
                    ),
                    systemImage: "exclamationmark.triangle.fill",
                    color: .red
                )
                    .font(.footnote)
                if embeddedGPS, let fallbackURL {
                    #if os(macOS)
                    exportExistingResultButton(
                        resultID: resultID, sourceURL: fallbackURL, title: "改为另存副本…"
                    )
                    #else
                    PhotoTaggerShareButton(urls: [fallbackURL], sessionURL: appOwnedOutputSessionURL,
                        directoryURL: exportDirectoryURL) {
                        Label("改为导出副本", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    #endif
                } else if mediaKind == .rawPhoto, let fallbackURL {
                    #if os(macOS)
                    exportExistingResultButton(
                        resultID: resultID, sourceURL: fallbackURL, title: "另存 XMP…"
                    )
                    #else
                    PhotoTaggerShareButton(urls: [fallbackURL], sessionURL: appOwnedOutputSessionURL,
                        directoryURL: exportDirectoryURL) {
                        Label("导出 XMP", systemImage: "doc.badge.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    #endif
                } else if mediaKind == .photo, let fallbackURL {
                    saveToPhotosButton(
                        resultID: resultID, outputURL: fallbackURL,
                        point: point, mediaKind: mediaKind, title: "改为存入 Apple 照片"
                    )
                }
            }
        case nil:
            if isProcessing {
                HStack {
                    ProgressView()
                    Text("正在更新…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ShutterMapStatusLabel(
                    title: "未返回更新结果，请重试。",
                    systemImage: "exclamationmark.triangle.fill",
                    color: .red
                )
                    .font(.footnote)
            }
        }
    }

    private var metadataHeaderRow: some View {
        HStack(spacing: 0) {
            Text("写入信息")
                .font(ShutterMapDesign.sectionTitleFont)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("photos.metadata-header")
            metadataHelpButton
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func metadataEditor(showsHeader: Bool) -> some View {
        Group {
            if showsHeader {
                HStack(spacing: 0) {
                    Text("写入信息")
                        .font(ShutterMapDesign.sectionTitleFont)
                        .lineLimit(1)
                    metadataHelpButton
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { focusedMetadataField = nil }
                .shutterMapFormSectionHeader()
            }

            metadataEditorRow(
                title: "作者",
                toggleLabel: "写入作者",
                isEnabled: $settings.isAuthorMetadataEnabled
            ) {
                authorMetadataField
            }
            #if os(iOS)
            .id(MetadataEditorField.author)
            #endif

            metadataEditorRow(
                title: "邮箱",
                toggleLabel: "写入邮箱",
                isEnabled: $settings.isEmailMetadataEnabled
            ) {
                emailMetadataField
            }
            #if os(iOS)
            .id(MetadataEditorField.email)
            #endif

            metadataEditorRow(
                title: "网址",
                toggleLabel: "写入网址",
                isEnabled: $settings.isWebsiteMetadataEnabled
            ) {
                websiteMetadataField
            }
            #if os(iOS)
            .id(MetadataEditorField.website)
            #endif

            metadataEditorRow(
                title: "版权",
                toggleLabel: "写入版权",
                isEnabled: $settings.isCopyrightMetadataEnabled
            ) {
                copyrightMetadataField
            }
            #if os(iOS)
            .id(MetadataEditorField.copyright)
            #endif
        }
    }

    @ViewBuilder
    private func metadataEditorRow<Field: View>(
        title: String,
        toggleLabel: String,
        isEnabled: Binding<Bool>,
        @ViewBuilder field: () -> Field
    ) -> some View {
        MetadataEditorRowLayout(
            stacksControls: dynamicTypeSize.isAccessibilitySize
        ) {
            metadataRowLabel(title)
            field()
            metadataToggle(toggleLabel, isOn: isEnabled)
        }
        .shutterMapFormRow()
    }

    private func metadataToggle(
        _ accessibilityLabel: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(L10n.text(accessibilityLabel), isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(ShutterMapDesign.enabledSwitchTint)
            .controlSize(.regular)
            .fixedSize()
            .accessibilityLabel(L10n.text(accessibilityLabel))
    }

    @ViewBuilder
    private var authorMetadataField: some View {
        Group {
            #if os(macOS)
            MacMetadataTextField(
                text: $settings.author,
                placeholder: AppSettings.authorPlaceholder,
                isFocused: focusedMetadataField == .author,
                accessibilityLabel: "作者",
                accessibilityIdentifier: "metadata.author",
                onFocusChange: { updateMetadataFocus(.author, isFocused: $0) },
                onSubmit: { focusedMetadataField = nextMetadataField(after: .author) }
            )
            #else
            TextField(
                "作者",
                text: $settings.author,
                prompt: Text(AppSettings.authorPlaceholder)
            )
            .labelsHidden()
            .focused($focusedMetadataField, equals: .author)
            .accessibilityIdentifier("metadata.author")
            .submitLabel(.next)
            .onSubmit { focusedMetadataField = nextMetadataField(after: .author) }
            #endif
        }
        .lineLimit(1)
        .modifier(MetadataTextFieldChrome(isFocused: focusedMetadataField == .author))
        .multilineTextAlignment(.leading)
        .modifier(MetadataEditorFrame())
        .layoutPriority(1)
    }

    @ViewBuilder
    private var emailMetadataField: some View {
        Group {
            #if os(macOS)
            MacMetadataTextField(
                text: $settings.email,
                placeholder: AppSettings.emailPlaceholder,
                isFocused: focusedMetadataField == .email,
                accessibilityLabel: "邮箱",
                accessibilityIdentifier: "metadata.email",
                onFocusChange: { updateMetadataFocus(.email, isFocused: $0) },
                onSubmit: { focusedMetadataField = nextMetadataField(after: .email) }
            )
            #else
            TextField(
                "邮箱",
                text: $settings.email,
                prompt: Text(AppSettings.emailPlaceholder)
            )
            .labelsHidden()
            .focused($focusedMetadataField, equals: .email)
            .accessibilityIdentifier("metadata.email")
            .submitLabel(.next)
            .onSubmit { focusedMetadataField = nextMetadataField(after: .email) }
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
        }
        .lineLimit(1)
        .modifier(MetadataTextFieldChrome(isFocused: focusedMetadataField == .email))
        .multilineTextAlignment(.leading)
        .modifier(MetadataEditorFrame())
        .layoutPriority(1)
    }

    @ViewBuilder
    private var websiteMetadataField: some View {
        Group {
            #if os(macOS)
            MacMetadataTextField(
                text: $settings.website,
                placeholder: AppSettings.websitePlaceholder,
                isFocused: focusedMetadataField == .website,
                accessibilityLabel: "网址",
                accessibilityIdentifier: "metadata.website",
                onFocusChange: { updateMetadataFocus(.website, isFocused: $0) },
                onSubmit: { focusedMetadataField = nextMetadataField(after: .website) }
            )
            #else
            TextField(
                "网址",
                text: $settings.website,
                prompt: Text(AppSettings.websitePlaceholder)
            )
            .labelsHidden()
            .focused($focusedMetadataField, equals: .website)
            .accessibilityIdentifier("metadata.website")
            .submitLabel(.next)
            .onSubmit { focusedMetadataField = nextMetadataField(after: .website) }
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
        }
        .lineLimit(1)
        .modifier(MetadataTextFieldChrome(isFocused: focusedMetadataField == .website))
        .multilineTextAlignment(.leading)
        .modifier(MetadataEditorFrame())
        .layoutPriority(1)
    }

    @ViewBuilder
    private var copyrightMetadataField: some View {
        HStack(spacing: 6) {
            Text("©")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Group {
                #if os(macOS)
                MacMetadataTextField(
                    text: editableCopyright,
                    placeholder: editableCopyrightPlaceholder,
                    isFocused: focusedMetadataField == .copyright,
                    accessibilityLabel: "版权，自动添加版权符号",
                    accessibilityIdentifier: "metadata.copyright",
                    onFocusChange: { updateMetadataFocus(.copyright, isFocused: $0) },
                    onSubmit: { focusedMetadataField = nil }
                )
                #else
                TextField(
                    "版权",
                    text: editableCopyright,
                    prompt: Text(editableCopyrightPlaceholder)
                )
                .labelsHidden()
                .focused($focusedMetadataField, equals: .copyright)
                .accessibilityIdentifier("metadata.copyright")
                .submitLabel(.done)
                .onSubmit { focusedMetadataField = nil }
                #endif
            }
            .lineLimit(1)
            .modifier(MetadataTextFieldChrome(isFocused: focusedMetadataField == .copyright))
            .multilineTextAlignment(.leading)
        }
        .modifier(MetadataEditorFrame())
        .layoutPriority(1)
    }

    private var metadataHelpButton: some View {
        ShutterMapInfoButton(
            accessibilityLabel: PhotoHelpTopic.metadata.accessibilityLabel,
            title: PhotoHelpTopic.metadata.title,
            message: helpMessage(for: .metadata)
        )
    }

    private func metadataRowLabel(_ title: String) -> some View {
        ZStack(alignment: .leading) {
            // Every field starts in the same column even when localized labels
            // have different lengths. The wider accessibility layout needs no gap.
            if !dynamicTypeSize.isAccessibilitySize {
                ZStack(alignment: .leading) {
                    Text("作者")
                    Text("邮箱")
                    Text("网址")
                    Text("版权")
                }
                .hidden()
                .accessibilityHidden(true)
            }
            Text(L10n.text(title))
        }
        .font(ShutterMapDesign.rowTitleFont)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
    }

    private func updateMetadataFocus(
        _ field: MetadataEditorField,
        isFocused: Bool
    ) {
        if isFocused {
            focusedMetadataField = field
        } else if focusedMetadataField == field {
            focusedMetadataField = nil
        }
    }

    private func nextMetadataField(after field: MetadataEditorField) -> MetadataEditorField? {
        switch field {
        case .author:
            return .email
        case .email:
            return .website
        case .website:
            return .copyright
        case .copyright:
            return nil
        }
    }

    private var defaultCopyrightPreview: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: settings.cameraTimeZoneIdentifier) ?? .autoupdatingCurrent
        return CopyrightNotice.standard(
            year: calendar.component(.year, from: Date()),
            author: settings.isAuthorMetadataEnabled
                ? settings.effectiveAuthor
                : ""
        )
    }

    private var editableCopyrightPlaceholder: String {
        CopyrightNotice.editableText(from: defaultCopyrightPreview)
    }

    private var editableCopyright: Binding<String> {
        Binding(
            get: { CopyrightNotice.editableText(from: settings.copyright) },
            set: { settings.copyright = CopyrightNotice.prefixed($0) }
        )
    }

    private var selectedMediaKinds: Set<TaggedMediaKind> {
        Set(selectedURLs.compactMap { mediaKindsByURL[$0] })
    }

    private var containsFileRAW: Bool {
        selectedURLs.contains { url in
            guard mediaKindsByURL[url] == .rawPhoto else { return false }
            if case .file = originsByURL[url] { return true }
            return false
        }
    }

    private var onlyCopyUnavailableLibraryMedia: Bool {
        !selectedURLs.isEmpty && selectedURLs.allSatisfy { url in
            guard case .applePhotos(
                    _,
                    _,
                    _,
                    let copyUnavailableWithoutReselection
                  ) = originsByURL[url] else { return false }
            return copyUnavailableWithoutReselection
        }
    }

    private var outputGroups: [TaggedMediaKind] {
        let kinds = Set(selectedURLs.map { mediaKindsByURL[$0] ?? TaggedMediaKind.infer(from: $0) ?? .photo })
        let groups: [TaggedMediaKind] = [.photo, .rawPhoto, .video]
        return kinds.isEmpty ? [.photo] : groups.filter { kinds.contains($0) }
    }

    private func outputItems(for kind: TaggedMediaKind) -> [PhotoTaggerDefaultOutputItem] {
        defaultOutputItems(
            urls: selectedURLs.filter { (mediaKindsByURL[$0] ?? TaggedMediaKind.infer(from: $0) ?? .photo) == kind },
            mediaKinds: mediaKindsByURL,
            origins: originsByURL
        )
    }

    private func outputGroupTitle(_ kind: TaggedMediaKind) -> String {
        switch kind {
        case .photo: L10n.text("照片输出")
        case .rawPhoto: L10n.text("RAW 输出")
        case .video: L10n.text("视频输出")
        }
    }

    private func selectedOutputMode(for kind: TaggedMediaKind) -> PhotoOutputMode {
        let items = outputItems(for: kind)
        let available = PhotoTaggerOutputGroupPolicy.availableModes(for: items)
        let requested = outputModesByKind[kind]
            ?? settings.preferredPhotoOutputMode
        return available.contains(requested) ? requested : available[0]
    }

    private var modeByURL: [URL: PhotoOutputMode] {
        var requestedModes: [TaggedMediaKind: PhotoOutputMode] = [:]
        return Dictionary(uniqueKeysWithValues: selectedURLs.map { url in
            let kind = mediaKindsByURL[url] ?? TaggedMediaKind.infer(from: url) ?? .photo
            let requestedMode: PhotoOutputMode
            if let existing = requestedModes[kind] {
                requestedMode = existing
            } else {
                requestedMode = selectedOutputMode(for: kind)
                requestedModes[kind] = requestedMode
            }
            let item = defaultOutputItems(urls: [url], mediaKinds: mediaKindsByURL, origins: originsByURL)[0]
            return (url, PhotoTaggerOutputGroupPolicy.effectiveMode(
                requested: requestedMode, for: item
            ))
        })
    }

    private var hasCopyOutput: Bool {
        selectedURLs.isEmpty ? selectedOutputMode(for: .photo) == .copy : modeByURL.values.contains(.copy)
    }
    private var hasReplacementOutput: Bool {
        selectedURLs.isEmpty ? selectedOutputMode(for: .photo) == .replace : modeByURL.values.contains(.replace)
    }
    private var hasMixedOutput: Bool { hasCopyOutput && hasReplacementOutput }
    private var hasMixedProcessedOutput: Bool { Set(processedModeByURL.values).count > 1 }

    private func outputHelpMessage(for kind: TaggedMediaKind, items: [PhotoTaggerDefaultOutputItem]) -> String {
        if kind == .rawPhoto {
            if PhotoTaggerOutputGroupPolicy.availableModes(for: items) == [.copy] {
                return L10n.text("匹配的位置和已启用的写入信息会保存到同名 XMP 旁车文件。RAW 原文件保持不变。")
            }
            let libraryHelp = L10n.format(
                "“%1$@”会更新图库中的位置，已启用的写入信息另存为 XMP 文件。RAW 原片保持不变。\n\n“%2$@”会将匹配的位置和已启用的写入信息保存到 XMP 旁车文件。",
                outputModeLabel(for: .replace, items: items), outputModeLabel(for: .copy, items: items)
            )
            if items.contains(where: { $0.source == .file }) {
                return libraryHelp + "\n\n" + L10n.text("来自“文件”的 RAW 在这两种方式下都会导出同名 XMP 旁车文件。")
            }
            return libraryHelp
        }
        if PhotoTaggerOutputGroupPolicy.availableModes(for: items) == [.replace] {
            return L10n.text("匹配成功后只更新照片图库中的位置。媒体文件和写入信息保持不变。")
        }
        return L10n.text("1. 更新原件：保存匹配地点和开启的写入信息。\n\n2. 导出副本：另存一份，保留原件。\n\n更新 Apple“照片”时，若写入信息需要新建替换，会在同一次系统操作中新建照片或视频并删除原片。人物标注、回忆归属和编辑历史无法保留。系统提示时需确认删除。仅更新图库位置不会删除原片。")
    }

    private func processedOutputMode(for result: TaggedPhotoResult) -> PhotoOutputMode {
        processedModeByURL[result.sourceURL] ?? processedMode ?? outputMode
    }

    private func setOutputMode(_ mode: PhotoOutputMode, for kind: TaggedMediaKind) {
        guard PhotoTaggerTaskGate.allowsOutputModeChange(
            isProcessing: isProcessing,
            hasPendingPhotoSave: !savingResultIDs.isEmpty
        ), PhotoTaggerOutputGroupPolicy.availableModes(for: outputItems(for: kind)).contains(mode),
        selectedOutputMode(for: kind) != mode else { return }
        // One transaction moves the destination, action and following cards
        // together. Native segmented controls retain their own glass animator.
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.26, extraBounce: 0)) {
            if hasCopyOutput { retainedExportAllowsPhotos = canExportCopiesToPhotos }
            // Freeze the other groups before changing the saved preference.
            outputModesByKind = Dictionary(uniqueKeysWithValues: outputGroups.map {
                ($0, selectedOutputMode(for: $0))
            })
            outputModesByKind[kind] = mode
            settings.preferredPhotoOutputMode = mode
            if outputGroups.count == 1 { outputMode = mode }
            releaseCurrentOutputSession()
            results = []
            locationRemovalResults = []
            isShowingDetailedResults = false
            replacementOutcomes = [:]
            savedResultIDs = []
            savingResultIDs = []
            statusMessage = nil
            processedMode = nil
            processedModeByURL = [:]
        }
    }

    private var selectionSummary: String {
        let photoCount = selectedURLs.filter { mediaKindsByURL[$0] == .photo }.count
        let rawCount = selectedURLs.filter { mediaKindsByURL[$0] == .rawPhoto }.count
        let videoCount = selectedURLs.filter { mediaKindsByURL[$0] == .video }.count
        var parts: [String] = []
        if photoCount > 0 {
            parts.append(L10n.format("%lld 张照片", Int64(photoCount)))
        }
        if rawCount > 0 {
            parts.append(L10n.format("%lld 个 RAW", Int64(rawCount)))
        }
        if videoCount > 0 {
            parts.append(L10n.format("%lld 个视频", Int64(videoCount)))
        }
        return parts.joined(separator: " · ")
    }

    private var successfulOutputSelection: PhotoTaggerShareSelection {
        PhotoTaggerShareSelectionPolicy.selection(
            results: results, mode: processedMode ?? outputMode,
            modeByURL: processedModeByURL
        )
    }

    private var successfulOutputURLs: [URL] { successfulOutputSelection.urls }

    private func loadLibraryItems(_ items: [PhotosPickerItem]) {
        let selectionAction = PhotoLibrarySelectionSessionPolicy.action(
            itemCount: items.count,
            ignoreEmptySelectionChange: ignoreEmptyLibrarySelectionChange
        )
        switch selectionAction {
        case .ignorePickerReset:
            ignoreEmptyLibrarySelectionChange = false
            return
        case .consumeAndResetPicker:
            ignoreEmptyLibrarySelectionChange = false
        case .clearImportedMedia:
            ignoreEmptyLibrarySelectionChange = false
        }

        cancelLibraryLoad(status: nil, resetPicker: false)
        clearSelectedMediaState(clearStatus: true)
        outputMode = settings.preferredPhotoOutputMode
        outputModesByKind = [:]

        guard !items.isEmpty else { return }

        let token = UUID()
        let temporaryFileRegistry = PhotoLibraryTemporaryFileRegistry()
        libraryLoadTemporaryFiles = temporaryFileRegistry
        libraryLoadToken = token
        libraryLoadCompletedCount = 0
        libraryLoadTotalCount = items.count
        libraryLoadShowsCloudHint = false
        libraryLoadDidBeginProviders = false
        isLoadingLibrary = true

        let loadTask = Task { @MainActor in
            var transfers: [LibraryTransferResult] = []
            do {
                let identifiers = items.compactMap(\.itemIdentifier)
                let assetInfos = try await Task.detached(priority: .userInitiated) {
                    try ImportedMediaFile.prepareImportDirectory(
                        for: temporaryFileRegistry
                    )
                    return Self.photoLibraryAssetInfos(for: identifiers)
                }.value
                try Task.checkCancellation()
                guard token == libraryLoadToken else { throw CancellationError() }

                let candidates = items.enumerated().map { index, item in
                    let assetIdentifier = item.itemIdentifier
                    let assetInfo = assetIdentifier.flatMap { assetInfos[$0] }
                    return LibraryTransferCandidate(
                        index: index,
                        item: item,
                        assetIdentifier: assetIdentifier,
                        captureDate: assetInfo?.captureDate,
                        mediaKind: assetInfo?.mediaKind ?? mediaKind(for: item),
                        originalFilename: assetInfo?.originalFilename,
                        temporaryFileRegistry: temporaryFileRegistry
                    )
                }
                let maximumConcurrentLoads = min(4, candidates.count)

                // Provider callbacks stage into independent lease registries,
                // so a request that ignores cancellation cannot occupy or
                // contaminate a later picker batch in another window.
                beginLibraryProviderWait(token: token)
                transfers = try await withThrowingTaskGroup(
                    of: LibraryTransferResult.self,
                    returning: [LibraryTransferResult].self
                ) { group in
                    var completedTransfers: [LibraryTransferResult] = []
                    completedTransfers.reserveCapacity(candidates.count)
                    var nextCandidateIndex = 0
                    for _ in 0..<maximumConcurrentLoads {
                        let candidate = candidates[nextCandidateIndex]
                        group.addTask { try await candidate.load() }
                        nextCandidateIndex += 1
                    }

                    do {
                        while let transfer = try await group.next() {
                            completedTransfers.append(transfer)
                            try Task.checkCancellation()
                            guard token == libraryLoadToken else {
                                throw CancellationError()
                            }
                            libraryLoadCompletedCount = completedTransfers.count
                            renewLibraryLoadTimeout(token: token)

                            if nextCandidateIndex < candidates.count {
                                let candidate = candidates[nextCandidateIndex]
                                group.addTask { try await candidate.load() }
                                nextCandidateIndex += 1
                            }
                        }
                    } catch {
                        group.cancelAll()
                        finishCurrentLibraryLoadWithError(
                            token: token,
                            registry: temporaryFileRegistry,
                            error: error
                        )
                        throw error
                    }
                    return completedTransfers
                }
                try Task.checkCancellation()
                guard token == libraryLoadToken else { throw CancellationError() }

                var urls: [URL] = []
                var origins: [URL: PhotoInputOrigin] = [:]
                var displayNames: [URL: String] = [:]
                var fallbackDates: [URL: Date] = [:]
                var modificationDates: [URL: Date] = [:]
                var mediaKinds: [URL: TaggedMediaKind] = [:]
                var availabilityIssues: [URL: PhotoLibraryTransferIssue] = [:]
                var preflightFailures: [PhotoLibraryPreflightFailure] = []
                var participatingIssueCounts: [PhotoLibraryTransferIssue: Int] = [:]
                var excludedIssueCounts: [PhotoLibraryTransferIssue: Int] = [:]

                for transfer in transfers.sorted(by: { $0.index < $1.index }) {
                    guard let imported = transfer.imported,
                          let mediaKind = transfer.mediaKind else {
                        if let imported = transfer.imported {
                            temporaryFileRegistry.remove([imported.url])
                        }
                        let issue = transfer.availabilityIssue ?? .unreadableMedia
                        excludedIssueCounts[issue, default: 0] += 1
                        let trimmedName = transfer.originalFilename?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let sourceName = trimmedName.flatMap { name in
                            name.isEmpty
                                ? nil
                                : URL(fileURLWithPath: name).lastPathComponent
                        } ?? L10n.format(
                            "Apple 照片项目 %lld",
                            Int64(transfer.index + 1)
                        )
                        preflightFailures.append(PhotoLibraryPreflightFailure(
                            id: transfer.index,
                            sourceName: sourceName,
                            issue: issue
                        ))
                        continue
                    }
                    urls.append(imported.url)
                    origins[imported.url] = .applePhotos(
                        assetIdentifier: transfer.assetIdentifier,
                        captureDate: transfer.captureDate,
                        mediaKind: mediaKind,
                        copyUnavailableWithoutReselection:
                            transfer.copyUnavailableWithoutReselection
                    )
                    displayNames[imported.url] = transfer.originalFilename
                        ?? imported.sourceName
                    fallbackDates[imported.url] = transfer.captureDate
                    if let identifier = transfer.assetIdentifier {
                        modificationDates[imported.url] = assetInfos[identifier]?.modificationDate
                    }
                    mediaKinds[imported.url] = mediaKind
                    if let issue = transfer.availabilityIssue {
                        availabilityIssues[imported.url] = issue
                        participatingIssueCounts[issue, default: 0] += 1
                    }
                }

                selectedURLs = urls
                originsByURL = origins
                displayNamesByURL = displayNames
                fallbackCaptureDatesByURL = fallbackDates
                selectedLibraryModificationDatesByURL = modificationDates
                providerOnlyCopyURLs = Set(urls.filter { url in
                    PhotoLibrarySelectionRefreshPolicy.allowsProviderOnlyCopy(
                        hasLibraryVersion: modificationDates[url] != nil,
                        hasReadableProviderFile: FileManager.default.fileExists(atPath: url.path),
                        mediaKind: mediaKinds[url] ?? .photo)
                })
                mediaKindsByURL = mediaKinds
                availabilityIssuesByURL = availabilityIssues
                libraryPreflightFailures = preflightFailures
                // Keep the batch directory registered as active for as long as
                // the selected-media state owns its files. This prevents a
                // second window's stale sweep from deleting a live selection.
                selectedLibraryTemporaryFiles = temporaryFileRegistry
                if libraryLoadTemporaryFiles === temporaryFileRegistry {
                    libraryLoadTemporaryFiles = nil
                }
                outputMode = defaultOutputMode(
                    for: urls,
                    mediaKinds: mediaKinds,
                    origins: origins
                )
                if selectionAction == .consumeAndResetPicker {
                    // Keep the providers alive until all transfers finish, then
                    // reset so a later picker session contains only new items.
                    ignoreEmptyLibrarySelectionChange = true
                    librarySelection = []
                }
                finishLibraryLoad(
                    token: token,
                    selectedCount: items.count,
                    loadedCount: urls.count,
                    participatingIssueCounts: participatingIssueCounts,
                    excludedIssueCounts: excludedIssueCounts
                )
            } catch {
                removeImportedTransfers(registry: temporaryFileRegistry)
                guard token == libraryLoadToken else { return }
                finishLibraryLoadWithError(
                    token: token,
                    error: normalizedLibraryLoadError(error)
                )
            }
        }
        libraryLoadTask = loadTask
        // Bound metadata preparation separately; the provider no-progress
        // allowance starts again when the actual media requests begin.
        renewLibraryLoadTimeout(token: token)
    }

    private func beginLibraryProviderWait(token: UUID) {
        guard token == libraryLoadToken, isLoadingLibrary else { return }
        libraryLoadDidBeginProviders = true
        scheduleLibraryLoadTimeout(token: token)
        libraryLoadHintTask?.cancel()
        libraryLoadHintTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                try Task.checkCancellation()
                guard token == libraryLoadToken, isLoadingLibrary else { return }
                libraryLoadShowsCloudHint = true
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func renewLibraryLoadTimeout(token: UUID) {
        scheduleLibraryLoadTimeout(token: token)
    }

    private func scheduleLibraryLoadTimeout(token: UUID) {
        libraryLoadTimeoutTask?.cancel()
        libraryLoadTimeoutTask = Task { @MainActor in
            do {
                try await Task.sleep(
                    nanoseconds: PhotoLibraryLoadTimeoutPolicy.noProgressTimeoutNanoseconds
                )
                try Task.checkCancellation()
                guard token == libraryLoadToken, isLoadingLibrary else { return }
                let timeoutStatus = libraryLoadDidBeginProviders
                    ? L10n.text(
                        "载入 Apple 照片超时，已取消。请在“照片”中确认原片可用后重试。"
                    )
                    : L10n.text(
                        "准备 Apple 照片超时，已取消；尚未开始读取所选项目。请重新选择后重试。"
                    )
                cancelLibraryLoad(
                    status: timeoutStatus,
                    resetPicker: true
                )
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func finishLibraryLoad(
        token: UUID,
        selectedCount: Int,
        loadedCount: Int,
        participatingIssueCounts: [PhotoLibraryTransferIssue: Int],
        excludedIssueCounts: [PhotoLibraryTransferIssue: Int]
    ) {
        guard token == libraryLoadToken else { return }
        isLoadingLibrary = false
        libraryLoadShowsCloudHint = false
        libraryLoadDidBeginProviders = false
        libraryLoadCompletedCount = loadedCount
        libraryLoadTask = nil
        libraryLoadTimeoutTask?.cancel()
        libraryLoadTimeoutTask = nil
        libraryLoadHintTask?.cancel()
        libraryLoadHintTask = nil

        let authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let hasLibraryAccess = authorizationStatus == .authorized
            || authorizationStatus == .limited
        let accessNotice = L10n.text(
            "未授予照片图库访问权限；仍可选择并导出副本，但无法读取图库原名或更新原项目。"
        )
        var details: [String] = []
        if loadedCount != selectedCount {
            details.append(L10n.format(
                "已载入 %lld/%lld 个项目。",
                Int64(loadedCount),
                Int64(selectedCount)
            ))
        }
        details.append(contentsOf: libraryIssueNotices(
            counts: participatingIssueCounts,
            participatesInMatching: true
        ))
        details.append(contentsOf: libraryIssueNotices(
            counts: excludedIssueCounts,
            participatesInMatching: false
        ))
        if !hasLibraryAccess { details.append(accessNotice) }

        if loadedCount == 0, details.isEmpty {
            statusMessage = L10n.text(
                "未能取得可读取的媒体。请检查“照片”权限或媒体格式。"
            )
        } else {
            statusMessage = details.isEmpty ? nil : details.joined(separator: " ")
        }
    }

    private func finishLibraryLoadWithError(token: UUID, error: Error) {
        guard token == libraryLoadToken else { return }
        // Invalidate the failed run before resetting the picker. Late provider
        // callbacks can then only clean their own lease and cannot publish into
        // a retry that selects the same assets.
        libraryLoadToken = UUID()
        isLoadingLibrary = false
        libraryLoadShowsCloudHint = false
        libraryLoadDidBeginProviders = false
        libraryLoadCompletedCount = 0
        libraryLoadTotalCount = 0
        libraryLoadTask = nil
        libraryLoadTimeoutTask?.cancel()
        libraryLoadTimeoutTask = nil
        libraryLoadHintTask?.cancel()
        libraryLoadHintTask = nil
        if !librarySelection.isEmpty {
            ignoreEmptyLibrarySelectionChange = true
            librarySelection = []
        }
        statusMessage = L10n.format(
            "载入 Apple 照片失败：%@",
            error.localizedDescription
        )
    }

    private func finishCurrentLibraryLoadWithError(
        token: UUID,
        registry: PhotoLibraryTemporaryFileRegistry,
        error: Error
    ) {
        removeImportedTransfers(registry: registry)
        guard token == libraryLoadToken else { return }
        finishLibraryLoadWithError(
            token: token,
            error: normalizedLibraryLoadError(error)
        )
    }

    private func normalizedLibraryLoadError(_ error: Error) -> Error {
        error is CancellationError
            ? PhotoLibraryLoadFailure.providerCancelled
            : error
    }

    private func libraryIssueNotices(
        counts: [PhotoLibraryTransferIssue: Int],
        participatesInMatching: Bool
    ) -> [String] {
        let orderedIssues: [PhotoLibraryTransferIssue] = [
            .metadataOnlyVideo,
            .cloudAssetUnavailable,
            .missingResource,
            .permissionDenied,
            .unreadableMedia
        ]
        return orderedIssues.compactMap { issue in
            guard let count = counts[issue], count > 0 else { return nil }
            // This expected video path is already explained beside Output.
            // Keep actual loading failures in the status below the action.
            if issue == .metadataOnlyVideo, participatesInMatching { return nil }
            let suffix = participatesInMatching
                ? L10n.text("已保留图库信息用于匹配，但当前不能导出媒体副本。")
                : L10n.text("缺少足够的图库信息，未参与匹配。")
            return L10n.format(
                "%lld 个项目：%@。%@",
                Int64(count),
                libraryIssueReason(issue),
                suffix
            )
        }
    }

    private func libraryIssueReason(_ issue: PhotoLibraryTransferIssue) -> String {
        switch issue {
        case .metadataOnlyVideo:
            return L10n.text("视频原片未载入")
        case .cloudAssetUnavailable:
            return L10n.text("原片尚未在本机可用，可能需要从 iCloud 下载")
        case .missingResource:
            return L10n.text(
                "Apple“照片”报告原始资源缺失或损坏（不表示正在 iCloud 同步）"
            )
        case .permissionDenied:
            return L10n.text("照片访问权限受限")
        case .unreadableMedia:
            return L10n.text("媒体内容无法读取或格式已损坏")
        }
    }

    private func cancelLibraryLoad(status: String?, resetPicker: Bool) {
        libraryLoadTask?.cancel()
        libraryLoadTimeoutTask?.cancel()
        libraryLoadHintTask?.cancel()
        libraryLoadTask = nil
        libraryLoadTimeoutTask = nil
        libraryLoadHintTask = nil
        libraryLoadToken = UUID()
        isLoadingLibrary = false
        libraryLoadCompletedCount = 0
        libraryLoadTotalCount = 0
        libraryLoadShowsCloudHint = false
        libraryLoadDidBeginProviders = false
        // Do not wait for every Photos provider to acknowledge cancellation
        // before removing files that have already completed.
        libraryLoadTemporaryFiles?.cancelAndRemoveAll()
        libraryLoadTemporaryFiles = nil
        if resetPicker, !librarySelection.isEmpty {
            ignoreEmptyLibrarySelectionChange = true
            librarySelection = []
        }
        if let status { statusMessage = status }
    }

    private func removeImportedTransfers(
        registry: PhotoLibraryTemporaryFileRegistry
    ) {
        registry.cancelAndRemoveAll()
        if libraryLoadTemporaryFiles === registry {
            libraryLoadTemporaryFiles = nil
        }
    }

    private func defaultOutputMode(
        for urls: [URL],
        mediaKinds: [URL: TaggedMediaKind],
        origins: [URL: PhotoInputOrigin]
    ) -> PhotoOutputMode {
        PhotoTaggerDefaultOutputModePolicy.mode(
            for: defaultOutputItems(
                urls: urls,
                mediaKinds: mediaKinds,
                origins: origins
            ),
            preferred: settings.preferredPhotoOutputMode
        )
    }

    private func defaultOutputItems(
        urls: [URL],
        mediaKinds: [URL: TaggedMediaKind],
        origins: [URL: PhotoInputOrigin]
    ) -> [PhotoTaggerDefaultOutputItem] {
        urls.map { url in
            let source: PhotoTaggerDefaultOutputSource
            switch origins[url] ?? .file {
            case .file:
                source = .file
            case .applePhotos(_, _, _, let copyUnavailableWithoutReselection):
                source = .applePhotos(
                    copyUnavailableWithoutReselection: copyUnavailableWithoutReselection
                )
            }
            return PhotoTaggerDefaultOutputItem(
                mediaKind: mediaKinds[url] ?? TaggedMediaKind.infer(from: url),
                source: source
            )
        }
    }

    private func clearPhotoInformation(_ scope: PhotoMetadataClearScope) {
        let targets = Dictionary(uniqueKeysWithValues: selectedURLs.map { ($0, clearTarget(for: $0)) })
        guard canClearPhotoLocations, targets.values.contains(where: { $0.skipMessage(for: scope) == nil }),
              purchase.requireFullAccess(in: purchaseOfferPresentationTarget) else { return }
        let urls = selectedURLs
        let origins = originsByURL
        let kinds = mediaKindsByURL
        let names = displayNamesByURL
        let libraryVersions = selectedLibraryModificationDatesByURL
        let destination = PhotoTaggerOutputDestinationPolicy.destination(
            userSelectedDirectory: nil,
            temporaryDirectory: FileManager.default.temporaryDirectory,
            sessionID: UUID()
        )
        guard let lease = PhotoTaggerOutputSessionStore.retainSession(destination.directoryURL, createIfNeeded: true) else {
            statusMessage = L10n.text("无法准备临时文件，请重试。")
            return
        }
        // Clearing stages edits separately so exported copies stay available even after a failed or cancelled edit.
        focusedMetadataField = nil
        locationRemovalResults = []
        isShowingClearDetails = false
        statusMessage = nil
        isProcessing = true
        isClearingLocations = true
        let token = UUID()
        photoProcessingToken = token
        let undoBatch = PhotoEditUndoBatch()
        let undoHistory = photoUndoHistory
        photoProcessingTask = Task { @MainActor in
            defer {
                undoHistory.register(undoBatch)
                if undoBatch.hasChanges, undoHistory === photoUndoHistory {
                    clearUndoBatchIDs.insert(ObjectIdentifier(undoBatch))
                }
                PhotoTaggerOutputSessionStore.removeSession(destination.directoryURL)
                withExtendedLifetime(lease) {}
                if token == photoProcessingToken {
                    if Task.isCancelled || replacementNotice.wasDeclined(batch: token) {
                        locationRemovalResults = PhotoLocationRemovalPresentation.completingStoppedBatch(
                            locationRemovalResults, urls: urls, names: names)
                    }
                    isProcessing = false
                    isClearingLocations = false
                    photoProcessingTask = nil
                }
            }
            for url in urls {
                guard !Task.isCancelled, token == photoProcessingToken else { break }
                let name = names[url] ?? url.lastPathComponent
                if let notice = targets[url]?.skipMessage(for: scope) {
                    locationRemovalResults.append(.init(sourceURL: url, sourceName: name, message: notice, succeeded: false))
                    continue
                }
                var presentation: PhotoLocationRemovalPresentation
                if case .applePhotos(let identifier, _, _, _) = origins[url] {
                    guard let identifier else {
                        locationRemovalResults.append(.init(sourceURL: url, sourceName: name,
                            message: L10n.text("无法读取照片标识，请重新选择照片"), succeeded: false))
                        continue
                    }
                    let outcome = await PhotoLibrarySaver.clearInformation(
                        assetIdentifier: identifier, scope: scope,
                        expectedModificationDate: libraryVersions[url], undoBatch: undoBatch,
                        beforeReplacement: {
                            guard token == photoProcessingToken else { throw CancellationError() }
                            try await replacementNotice.confirm(batch: token, purpose: .clearing)
                        }
                    )
                    switch outcome {
                    case .success(let summary):
                        presentation = .init(sourceURL: url, sourceName: name, message: summary.message, succeeded: true)
                    case .failure(let error):
                        presentation = .init(sourceURL: url, sourceName: name, message: error, succeeded: false)
                    }
                } else {
                    let cleared = await PhotoMetadataService.shared.clearLocations(
                        urls: [url], scope: scope, sourceNames: [url: name], outputNames: [url: name],
                        knownMediaKinds: kinds, fileReplacementURLs: [url],
                        outputDirectory: destination.directoryURL
                    )
                    guard let result = cleared.first else { break }
                    switch result.outcome {
                    case .success(let outputURL, _):
                        do {
                            try Task.checkCancellation()
                            guard token == photoProcessingToken else { throw CancellationError() }
                            if result.clearSummary?.effectiveScope != nil {
                                try await PhotoMetadataService.shared.replaceOriginalFile(
                                    at: url, with: outputURL,
                                    expectedFingerprint: result.sourceFingerprint, undoBatch: undoBatch
                                )
                            }
                            presentation = .init(sourceURL: url, sourceName: name,
                                message: result.clearSummary?.message ?? L10n.text("已清除所选信息"), succeeded: true)
                        } catch {
                            presentation = .init(sourceURL: url, sourceName: name,
                                                 message: error.localizedDescription, succeeded: false)
                        }
                    case .failure(let error):
                        presentation = .init(sourceURL: url, sourceName: name, message: error, succeeded: false)
                    }
                }
                guard token == photoProcessingToken else { break }
                locationRemovalResults.append(presentation)
                if replacementNotice.wasDeclined(batch: token) { break }
                let changedIdentifiers = undoBatch.replacementIdentifiers
                applyLibraryIdentifierChanges(changedIdentifiers)
                if case .applePhotos(let identifier?, _, _, _) = origins[url],
                   presentation.succeeded || changedIdentifiers[identifier] != nil {
                    if let warning = await refreshSelectedPhotoAfterLibraryChange(
                        sourceURL: url, assetIdentifier: changedIdentifiers[identifier] ?? identifier, processingToken: token
                    ) { statusMessage = warning }
                }
            }
        }
    }

    @MainActor
    private func prepareLibraryVideoCopy(
        at url: URL, assetIdentifier: String, processingToken: UUID
    ) async throws {
        try Task.checkCancellation()
        guard processingToken == photoProcessingToken else { throw CancellationError() }
        // A completed download is owned by this selection and can be reused
        // for another export. Failed/cancelled transfers never publish here.
        if FileManager.default.fileExists(atPath: url.path) { return }
        videoLoadingURL = url
        videoLoadingProgress = 0
        defer {
            if processingToken == photoProcessingToken { videoLoadingURL = nil }
        }
        try await PhotoLibraryVideoCopyLoader.load(assetIdentifier: assetIdentifier, to: url) { fraction in
            Task { @MainActor in
                guard processingToken == photoProcessingToken, videoLoadingURL == url else { return }
                videoLoadingProgress = max(videoLoadingProgress, fraction)
            }
        }
        try Task.checkCancellation()
    }

    private func processPhotos(retryingFailedOnly: Bool = false) {
        guard purchase.requireFullAccess(in: purchaseOfferPresentationTarget),
              PhotoTaggerTaskGate.allowsProcessing(
                  hasSelection: !selectedURLs.isEmpty,
                  hasPoints: !store.points.isEmpty,
                  isLoadingHistory: store.isLoadingHistory,
                  isLoadingLibrary: isLoadingLibrary,
                  isProcessing: isProcessing,
                  hasPendingPhotoSave: !savingResultIDs.isEmpty,
                  isImportingGPX: isImportingGPX || gpxCoordinateImport.isChoosing || isImportingExternalGPX
              ) else { return }
        let retryURLs = retryableResultURLs
        let urls = retryingFailedOnly ? selectedURLs.filter { retryURLs.contains($0) } : selectedURLs
        guard !urls.isEmpty else { return }
        let runModeByURL = PhotoTaggerRetryPolicy.runModesByURL(
            urls: urls,
            retryingFailedOnly: retryingFailedOnly,
            liveModeByURL: self.modeByURL,
            previousModeByURL: processedModeByURL,
            previousFallbackMode: processedMode
        )
        let runHasCopyOutput = runModeByURL.values.contains(.copy)
        if runHasCopyOutput, !prepareExportDirectory(for: retryingFailedOnly ? .retryFailed : .match) { return }
        let savesCopiesToPhotos = runHasCopyOutput && exportsToPhotos
        let previousResults = retryingFailedOnly ? results : []
        let previousReplacementOutcomes = retryingFailedOnly ? replacementOutcomes : [:]
        let previousModes = retryingFailedOnly ? processedModeByURL : [:]
        var previousCopyOutcomes = retryingFailedOnly ? (copyDeliveryOutcomes ?? [:]) : [:]
        if retryingFailedOnly, copyDeliveryOutcomes == nil {
            for result in results where processedOutputMode(for: result) == .copy {
                if PhotoTaggerResultPresentationPolicy.outputState(
                    result: result, mode: .copy, replacementOutcome: nil,
                    copyDeliveryOutcome: nil, expectsCopyDelivery: false
                ) == .completed { previousCopyOutcomes[result.id] = .saved }
            }
        }
        let tracksCopyDelivery = savesCopiesToPhotos || (retryingFailedOnly && copyDeliveryOutcomes != nil)
        focusedMetadataField = nil
        libraryReplacementProgress = nil
        isProcessing = true
        // A new run replaces the previous result set. Join any Photos saves
        // before releasing the old app-owned output files.
        if retryingFailedOnly {
            if let url = appOwnedOutputSessionURL, let lease = appOwnedOutputSessionLease {
                retainedRetrySessions.append((url, lease))
            }
            appOwnedOutputSessionURL = nil
            appOwnedOutputSessionLease = nil
        } else {
            releaseCurrentOutputSession()
        }
        results = previousResults
        locationRemovalResults = []
        isShowingDetailedResults = false
        replacementOutcomes = previousReplacementOutcomes
        copyDeliveryOutcomes = tracksCopyDelivery ? previousCopyOutcomes : nil
        statusMessage = nil
        if !retryingFailedOnly { savedResultIDs = [] }
        releaseSupersededLibraryCaches()
        let points = store.points
        let profile = MetadataProfile(settings: settings)
        let modeByURL = runModeByURL
        let hasReplacementOutput = modeByURL.values.contains(.replace)
        let hasCopyOutput = modeByURL.values.contains(.copy)
        let mode: PhotoOutputMode = hasReplacementOutput && !hasCopyOutput ? .replace : .copy
        let origins = originsByURL
        let availabilityIssues = availabilityIssuesByURL
        let fileReplacementURLs = Set(urls.filter { url in
            guard modeByURL[url] == .replace else { return false }
            if case .file = origins[url] ?? .file { return true }
            return false
        })
        let sourceNames = displayNamesByURL
        let outputNames = Dictionary(uniqueKeysWithValues: urls.compactMap { url -> (URL, String)? in
            guard case .applePhotos = origins[url],
                  let originalName = sourceNames[url] else { return nil }
            return (url, originalName)
        })
        let fallbackCaptureDates = fallbackCaptureDatesByURL
        let selectedLibraryModificationDates = selectedLibraryModificationDatesByURL
        let providerOnlyCopyURLs = self.providerOnlyCopyURLs
        let mediaKinds = mediaKindsByURL
        let preferFallbackCaptureDates = Set(urls.filter { url in
            guard fallbackCaptureDates[url] != nil,
                  case .applePhotos = origins[url] else { return false }
            return true
        })
        let exportDirectory = hasCopyOutput && !savesCopiesToPhotos ? exportDirectoryURL : nil
        let outputDestination = PhotoTaggerOutputDestinationPolicy.destination(
            userSelectedDirectory: hasReplacementOutput ? nil : exportDirectory,
            temporaryDirectory: FileManager.default.temporaryDirectory,
            sessionID: UUID()
        )
        if outputDestination.isAppOwnedSession {
            guard let lease = PhotoTaggerOutputSessionStore.retainSession(
                outputDestination.directoryURL, createIfNeeded: true
            ) else {
                isProcessing = false
                statusMessage = L10n.text("无法准备临时文件，请重试。")
                return
            }
            appOwnedOutputSessionLease = lease
            appOwnedOutputSessionURL = outputDestination.directoryURL
        } else {
            appOwnedOutputSessionURL = nil
            appOwnedOutputSessionLease = nil
        }
        let outputDirectoriesByURL = PhotoTaggerOutputGroupPolicy.outputDirectoriesByURL(
            modeByURL: modeByURL,
            copyDirectory: exportDirectory ?? outputDestination.directoryURL,
            replacementDirectory: outputDestination.directoryURL
        )
        let locationOnlyMediaURLs = Set(urls.filter { url in
            guard modeByURL[url] == .replace,
                  case .applePhotos(
                    _,
                    _,
                    _,
                    let copyUnavailableWithoutReselection
                  ) = origins[url] else { return false }
            if !profile.hasEnabledWrittenInformation { return true }
            guard mediaKinds[url] != .rawPhoto else { return false }
            return PhotoLibraryOutputAvailabilityPolicy.requiresLocationOnlyUpdate(
                mediaKind: mediaKinds[url],
                copyUnavailableWithoutReselection:
                    copyUnavailableWithoutReselection
            )
        })
        processedMode = mode
        processedModeByURL = previousModes.merging(modeByURL) { _, new in new }
        let token = UUID()
        photoProcessingToken = token
        let outputSessionLease = appOwnedOutputSessionLease
        let undoBatch = PhotoEditUndoBatch()
        let undoHistory = photoUndoHistory
        resultsUndoBatch = undoBatch
        photoProcessingTask = Task { @MainActor in
            defer {
                withExtendedLifetime(outputSessionLease) {}
                undoHistory.register(undoBatch)
                if token == photoProcessingToken { releaseUnusedRetryOutputSessions() }
            }
            var outcomesForRun: [UUID: PhotoReplacementOutcome] = previousReplacementOutcomes
            var copyOutcomesForRun: [UUID: PhotoCopyDeliveryOutcome]? = tracksCopyDelivery ? previousCopyOutcomes : nil
            var completedFileCopyCount = 0
            var selectionRefreshWarning: String?
            defer {
                if token == photoProcessingToken {
                    libraryReplacementProgress = nil
                    isProcessing = false
                    videoLoadingURL = nil
                    photoProcessingTask = nil
                }
            }

            do {
                let output = await PhotoMetadataService.shared.process(
                    urls: urls,
                    points: points,
                    profile: profile,
                    sourceNames: sourceNames,
                    outputNames: outputNames,
                    fallbackCaptureDates: fallbackCaptureDates,
                    knownMediaKinds: mediaKinds,
                    preferFallbackCaptureDates: preferFallbackCaptureDates,
                    locationOnlyMediaURLs: locationOnlyMediaURLs,
                    fileReplacementURLs: fileReplacementURLs,
                    outputDirectory: outputDestination.directoryURL,
                    outputDirectoriesByURL: outputDirectoriesByURL,
                    exportedCopySourceURLs: savesCopiesToPhotos ? []
                        : Set(urls.filter { modeByURL[$0] == .copy }),
                    libraryCopySources: Dictionary(uniqueKeysWithValues: urls.compactMap { url in
                        guard modeByURL[url] == .copy,
                              !providerOnlyCopyURLs.contains(url),
                              case .applePhotos(let identifier?, _, _, _) = origins[url] else { return nil }
                        return (url, PhotoLibraryCopySource(identifier: identifier,
                            modificationDate: selectedLibraryModificationDates[url]))
                    }),
                    undoBatch: undoBatch,
                    prepareSource: { url in
                        guard modeByURL[url] == .copy,
                              availabilityIssues[url] == .metadataOnlyVideo,
                              case .applePhotos(let identifier?, _, .video, _) = origins[url]
                        else { return }
                        try await prepareLibraryVideoCopy(at: url, assetIdentifier: identifier,
                                                          processingToken: token)
                    }
                )
                if token == photoProcessingToken {
                    // A cancelled later download must not hide copies that
                    // the service has already finished and recorded for undo.
                    results = PhotoTaggerRetryPolicy.merging(previous: previousResults, output: output)
                    if !savesCopiesToPhotos {
                        completedFileCopyCount = output.filter { result in
                            guard modeByURL[result.sourceURL] == .copy,
                                  case .success(let url?, _, _, _, _, _) = result.outcome else { return false }
                            return FileManager.default.fileExists(atPath: url.path)
                        }.count
                    }
                }
                if tracksCopyDelivery && !savesCopiesToPhotos {
                    for result in output where modeByURL[result.sourceURL] == .copy {
                        if case .success(let url?, _, _, _, _, _) = result.outcome,
                           FileManager.default.fileExists(atPath: url.path) {
                            copyOutcomesForRun?[result.id] = .saved
                        }
                    }
                    copyDeliveryOutcomes = copyOutcomesForRun
                }
                try Task.checkCancellation()
                guard token == photoProcessingToken else { throw CancellationError() }

                if savesCopiesToPhotos {
                    results = PhotoTaggerRetryPolicy.merging(previous: previousResults, output: output)
                    for result in output {
                        guard modeByURL[result.sourceURL] == .copy,
                              case .success(let outputURL?, let point, _, _, _, let kind) = result.outcome
                        else { continue }
                        try Task.checkCancellation()
                        guard token == photoProcessingToken else { throw CancellationError() }
                        let outcome: PhotoCopyDeliveryOutcome
                        do {
                            try await PhotoLibrarySaver.save(outputURL, mediaKind: kind, point: point, undoBatch: undoBatch, pairedVideoURL: result.pairedVideoURL)
                            outcome = .saved
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            outcome = .failure(L10n.format("存入照片失败：%@", error.localizedDescription))
                        }
                        // A completed PhotoKit import cannot be cancelled.
                        // Record it before checking cancellation to prevent a
                        // committed copy being offered as an unsaved result.
                        copyOutcomesForRun?[result.id] = outcome
                        guard token == photoProcessingToken else { throw CancellationError() }
                        copyDeliveryOutcomes?[result.id] = outcome
                        if outcome == .saved { savedResultIDs.insert(result.id) }
                        try Task.checkCancellation()
                    }
                }

                if hasReplacementOutput {
                    // Make the rows available before the first irreversible
                    // replacement. A cancellation after an atomic commit can
                    // then retain and display that committed outcome.
                    results = PhotoTaggerRetryPolicy.merging(previous: previousResults, output: output)
                    var libraryReplacements: [PhotoLibraryReplacement] = []

                    for result in output {
                        guard modeByURL[result.sourceURL] == .replace else { continue }
                        try Task.checkCancellation()
                        guard token == photoProcessingToken else {
                            throw CancellationError()
                        }
                        let outputURL: URL?
                        let point: LocationPoint
                        let embeddedGPS: Bool
                        let mediaKind: TaggedMediaKind
                        let outputFailureMessage: String?
                        switch result.outcome {
                        case .success(
                            let successfulURL,
                            let matchedPoint,
                            _,
                            _,
                            let didEmbedGPS,
                            let matchedKind
                        ):
                            outputURL = successfulURL
                            point = matchedPoint
                            embeddedGPS = didEmbedGPS
                            mediaKind = matchedKind
                            outputFailureMessage = nil
                        case .matchedOnly(
                            let matchedPoint,
                            _,
                            _,
                            let matchedKind,
                            let message
                        ):
                            outputURL = nil
                            point = matchedPoint
                            embeddedGPS = false
                            mediaKind = matchedKind
                            outputFailureMessage = message
                        case .failure:
                            continue
                        }

                        switch origins[result.sourceURL] ?? .file {
                        case .file:
                            guard embeddedGPS, let outputURL else {
                                let message: String
                                if let outputFailureMessage {
                                    message = outputFailureMessage
                                } else {
                                    switch mediaKind {
                                    case .photo:
                                        message = L10n.text("未更新：此图片无法在不重编码的情况下写入位置")
                                    case .rawPhoto:
                                        message = L10n.text("RAW 原文件不会被修改，请改为导出 XMP")
                                    case .video:
                                        message = L10n.text("未更新：无法在不转码的情况下写入视频位置")
                                    }
                                }
                                outcomesForRun[result.id] = .failure(message)
                                continue
                            }
                            do {
                                try Task.checkCancellation()
                                try await PhotoMetadataService.shared.replaceOriginalFile(
                                    at: result.sourceURL,
                                    with: outputURL,
                                    expectedFingerprint: result.sourceFingerprint, undoBatch: undoBatch
                                )
                                let committedOutcome = PhotoReplacementOutcome.success(
                                    L10n.text("已覆盖原文件")
                                )
                                // The file replacement is already committed;
                                // its undo snapshot is retained. Record it before
                                // observing cancellation or a superseded run.
                                outcomesForRun[result.id] = committedOutcome
                                let runIsCurrent = token == photoProcessingToken
                                if PhotoTaggerCommittedReplacementPolicy
                                    .shouldPublishOutcome(runIsCurrent: runIsCurrent) {
                                    replacementOutcomes[result.id] = committedOutcome
                                }
                                guard PhotoTaggerCommittedReplacementPolicy
                                    .shouldContinueAfterCommit(
                                        taskIsCancelled: Task.isCancelled,
                                        runIsCurrent: runIsCurrent
                                    ) else {
                                    throw CancellationError()
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                outcomesForRun[result.id] = .failure(
                                    L10n.format("覆盖失败：%@", error.localizedDescription)
                                )
                            }

                        case .applePhotos(let assetIdentifier, _, _, _):
                            guard let assetIdentifier else {
                                outcomesForRun[result.id] = .failure(
                                    L10n.text("无法读取 Apple 照片标识，请导出副本")
                                )
                                continue
                            }
                            libraryReplacements.append(PhotoLibraryReplacement(
                                resultID: result.id,
                                assetIdentifier: assetIdentifier,
                                taggedURL: outputURL,
                                point: point,
                                mediaKind: mediaKind,
                                expectedModificationDate:
                                    selectedLibraryModificationDates[result.sourceURL],
                                metadataProfile: profile
                            ))
                        }
                    }

                    try Task.checkCancellation()
                    guard token == photoProcessingToken else { throw CancellationError() }
                    let libraryOutcomes = await PhotoLibrarySaver.replaceCurrentVersions(
                        libraryReplacements, undoBatch: undoBatch,
                        beforeReplacement: {
                            guard token == photoProcessingToken else { throw CancellationError() }
                            try await replacementNotice.confirm(batch: token)
                        },
                        progress: { progress in
                            guard token == photoProcessingToken else { return }
                            if Task.isCancelled, case .preparing = progress { return }
                            libraryReplacementProgress = progress
                        }
                    )
                    if token == photoProcessingToken { libraryReplacementProgress = nil }
                    outcomesForRun.merge(libraryOutcomes) { _, new in new }
                    let runIsCurrent = token == photoProcessingToken
                    if PhotoTaggerCommittedReplacementPolicy
                        .shouldPublishOutcome(runIsCurrent: runIsCurrent) {
                        replacementOutcomes.merge(libraryOutcomes) { _, new in new }
                        let changedIdentifiers = undoBatch.replacementIdentifiers
                        applyLibraryIdentifierChanges(changedIdentifiers)
                        let committedPhotos = output.compactMap { result -> (URL, String)? in
                            guard case .applePhotos(let identifier?, _, _, _) = origins[result.sourceURL]
                            else { return nil }
                            let currentIdentifier = changedIdentifiers[identifier] ?? identifier
                            if currentIdentifier != identifier { return (result.sourceURL, currentIdentifier) }
                            switch libraryOutcomes[result.id] {
                            case .success, .locationOnly:
                                return (result.sourceURL, currentIdentifier)
                            case .failure, nil:
                                return nil
                            }
                        }
                        // Invalidate every committed photo before the first
                        // await: cancellation cannot leave a new asset paired
                        // with an old cache whose timestamp happens to match.
                        for (url, identifier) in committedPhotos {
                            _ = refreshSelectedLibraryVersion(sourceURL: url, assetIdentifier: identifier,
                                processingToken: token)
                        }
                        for (url, identifier) in committedPhotos {
                            if let warning = await refreshSelectedPhotoAfterLibraryChange(
                                sourceURL: url, assetIdentifier: identifier, processingToken: token
                            ) {
                                selectionRefreshWarning = warning
                            }
                        }
                    }
                    guard PhotoTaggerCommittedReplacementPolicy
                        .shouldContinueAfterCommit(
                            taskIsCancelled: Task.isCancelled,
                            runIsCurrent: runIsCurrent
                        ) else {
                            throw CancellationError()
                        }
                }

                // The large result card owns the completion counts. Keep the
                // processing card free of a second, repetitive count summary;
                // it only retains the actionable export destination.
                let completionNote: String?
                let summary = PhotoTaggerResultSummaryPolicy.summary(
                    results: output,
                    mode: mode,
                    modeByURL: modeByURL,
                    replacementOutcomes: outcomesForRun,
                    copyDeliveryOutcomes: copyOutcomesForRun
                )
                if savesCopiesToPhotos,
                   copyOutcomesForRun?.values.contains(.saved) == true {
                    completionNote = L10n.text("副本已存入照片，原件不变。")
                } else if hasCopyOutput,
                   summary.completedOutputCount > 0,
                   let exportDirectory {
                    #if os(macOS)
                    let directoryName = exportDirectory.path
                    #else
                    let directoryName = exportDirectory.lastPathComponent
                    #endif
                    completionNote = L10n.format(
                        "导出位置：%@",
                        directoryName
                    )
                } else {
                    completionNote = nil
                }

                try Task.checkCancellation()
                guard token == photoProcessingToken else { throw CancellationError() }
                results = PhotoTaggerRetryPolicy.merging(previous: previousResults, output: output)
                replacementOutcomes = outcomesForRun
                copyDeliveryOutcomes = copyOutcomesForRun
                statusMessage = selectionRefreshWarning ?? completionNote
            } catch is CancellationError {
                guard token == photoProcessingToken else { return }
                let committedCount = outcomesForRun.values.filter {
                    switch $0 {
                    case .success, .locationOnly: true
                    case .failure: false
                    }
                }.count
                let savedCount = copyOutcomesForRun?.values.filter { $0 == .saved }.count ?? 0
                let stoppedMessage: String
                if savedCount + completedFileCopyCount > 0 {
                    stoppedMessage = L10n.format("处理已停止；已完成的 %lld 个输出或更新仍然有效。", Int64(savedCount + completedFileCopyCount + committedCount))
                } else if committedCount > 0 {
                    stoppedMessage = L10n.format(
                        "处理已停止；已完成的 %lld 个更新仍然有效。",
                        Int64(committedCount)
                    )
                } else {
                    stoppedMessage = L10n.text("已停止处理，可重试。")
                }
                statusMessage = [stoppedMessage, selectionRefreshWarning]
                    .compactMap { $0 }.joined(separator: "\n")
                return
            } catch {
                guard token == photoProcessingToken, !Task.isCancelled else { return }
                statusMessage = L10n.format("处理失败：%@", error.localizedDescription)
            }
        }
    }

    private func applyLibraryIdentifierChanges(_ changes: [String: String]) {
        guard !changes.isEmpty else { return }
        for url in selectedURLs {
            guard case .applePhotos(let identifier?, let date, let kind, let unavailable) = originsByURL[url],
                  let replacement = changes[identifier] else { continue }
            originsByURL[url] = .applePhotos(assetIdentifier: replacement, captureDate: date,
                mediaKind: kind, copyUnavailableWithoutReselection: unavailable)
            selectedLibraryModificationDatesByURL[url] = nil
        }
    }

    private func canRefreshSelectedPhoto(sourceURL: URL, assetIdentifier: String) -> Bool {
        guard selectedURLs.contains(sourceURL), let kind = mediaKindsByURL[sourceURL],
              case .applePhotos(let identifier?, _, _, let unavailable) = originsByURL[sourceURL],
              identifier == assetIdentifier,
              selectedLibraryTemporaryFiles?.registeredURLs.contains(sourceURL) == true,
              PhotoLibrarySelectionRefreshPolicy.needsPhotoBytes(mediaKind: kind,
                hasCachedFile: FileManager.default.fileExists(atPath: sourceURL.path),
                copyUnavailable: unavailable) else { return false }
        return true
    }

    /// Synchronize metadata-only selections before awaiting any cache download.
    /// Video cache bytes belong to the previous version and cannot be reused.
    private func refreshSelectedLibraryVersion(sourceURL: URL, assetIdentifier: String,
                                               processingToken: UUID) -> String? {
        guard processingToken == photoProcessingToken, selectedURLs.contains(sourceURL),
              case .applePhotos(let identifier?, let date, let kind, let unavailable) = originsByURL[sourceURL],
              identifier == assetIdentifier else { return nil }
        selectedLibraryModificationDatesByURL[sourceURL] = nil
        providerOnlyCopyURLs.remove(sourceURL)
        if let registry = selectedLibraryTemporaryFiles,
           PhotoLibrarySelectionRefreshPolicy.invalidateVideoCache(mediaKind: kind,
               sourceURL: sourceURL, registry: registry) {
            availabilityIssuesByURL[sourceURL] = .metadataOnlyVideo
        }
        do {
            let version = try PhotoLibrarySaver.currentSelectionVersion(assetIdentifier: assetIdentifier)
            fallbackCaptureDatesByURL[sourceURL] = version.captureDate ?? date
            originsByURL[sourceURL] = .applePhotos(assetIdentifier: identifier,
                captureDate: version.captureDate ?? date, mediaKind: kind,
                copyUnavailableWithoutReselection: unavailable)
            if !canRefreshSelectedPhoto(sourceURL: sourceURL, assetIdentifier: assetIdentifier) {
                selectedLibraryModificationDatesByURL[sourceURL] = version.modificationDate
            }
            return nil
        } catch {
            return L10n.text("图库操作已完成，但无法刷新所选照片。请重新选择后再更新。")
        }
    }

    /// A successful library write is already final. Refresh failure does not
    /// turn it into a failed write; it only prevents another stale replacement.
    private func refreshSelectedPhotoAfterLibraryChange(
        sourceURL: URL,
        assetIdentifier: String,
        processingToken: UUID
    ) async -> String? {
        if let warning = refreshSelectedLibraryVersion(sourceURL: sourceURL,
            assetIdentifier: assetIdentifier, processingToken: processingToken) { return warning }
        guard processingToken == photoProcessingToken,
              canRefreshSelectedPhoto(sourceURL: sourceURL, assetIdentifier: assetIdentifier),
              let registry = selectedLibraryTemporaryFiles else { return nil }
        let selectionToken = mediaSelectionToken
        let sourceName = displayNamesByURL[sourceURL] ?? sourceURL.lastPathComponent
        selectedLibraryModificationDatesByURL[sourceURL] = nil
        func pendingRefreshWarning() -> String? {
            guard processingToken == photoProcessingToken,
                  selectionToken == mediaSelectionToken,
                  selectedLibraryTemporaryFiles === registry,
                  canRefreshSelectedPhoto(sourceURL: sourceURL, assetIdentifier: assetIdentifier),
                  selectedLibraryModificationDatesByURL[sourceURL] == nil else { return nil }
            return L10n.text("图库操作已完成，但无法刷新所选照片。请重新选择后再更新。")
        }
        do {
            let snapshot = try await PhotoLibrarySaver.copyCurrentPhotoSnapshot(
                assetIdentifier: assetIdentifier,
                sourceName: sourceName,
                copyFile: { try registry.copyFileIntoBatch(from: $0, originalName: $1) },
                removeFile: { registry.remove([$0]) }
            )
            guard !Task.isCancelled, processingToken == photoProcessingToken,
                  selectionToken == mediaSelectionToken,
                  selectedLibraryTemporaryFiles === registry,
                  let index = selectedURLs.firstIndex(of: sourceURL),
                  canRefreshSelectedPhoto(sourceURL: sourceURL, assetIdentifier: assetIdentifier)
            else {
                registry.remove([snapshot.url])
                return pendingRefreshWarning()
            }
            // Publish bytes, their actual-format URL, capture time and version
            // together, with no await/cancellation boundary between assignments.
            selectedURLs[index] = snapshot.url
            originsByURL[snapshot.url] = .applePhotos(
                assetIdentifier: assetIdentifier, captureDate: snapshot.captureDate,
                mediaKind: .photo, copyUnavailableWithoutReselection: false
            )
            displayNamesByURL[snapshot.url] = sourceName
            fallbackCaptureDatesByURL[snapshot.url] = snapshot.captureDate
            selectedLibraryModificationDatesByURL[snapshot.url] = snapshot.modificationDate
            mediaKindsByURL[snapshot.url] = .photo
            originsByURL[sourceURL] = nil
            displayNamesByURL[sourceURL] = nil
            fallbackCaptureDatesByURL[sourceURL] = nil
            selectedLibraryModificationDatesByURL[sourceURL] = nil
            mediaKindsByURL[sourceURL] = nil
            availabilityIssuesByURL[sourceURL] = nil
            providerOnlyCopyURLs.remove(sourceURL)
            // Current result rows still reference the old URL. The selection
            // registry owns both until those rows are replaced or dismissed.
            supersededLibraryCacheURLs.insert(sourceURL)
            return nil
        } catch {
            return pendingRefreshWarning()
        }
    }

    private func releaseSupersededLibraryCaches() {
        selectedLibraryTemporaryFiles?.remove(supersededLibraryCacheURLs)
        supersededLibraryCacheURLs = []
    }

    private func saveToPhotos(
        resultID: UUID,
        url: URL,
        mediaKind: TaggedMediaKind,
        point: LocationPoint
    ) {
        guard !isProcessing, purchase.requireFullAccess(in: purchaseOfferPresentationTarget),
              !savedResultIDs.contains(resultID),
              !savingResultIDs.contains(resultID) else { return }
        savingResultIDs.insert(resultID)
        let selectionToken = mediaSelectionToken
        let outputSessionLease = appOwnedOutputSessionLease
        let undoBatch = resultsUndoBatch ?? PhotoEditUndoBatch()
        let undoHistory = photoUndoHistory
        resultsUndoBatch = undoBatch
        let pairedVideoURL = results.first { $0.id == resultID }?.pairedVideoURL
        let task = Task { @MainActor in
            defer {
                undoHistory.register(undoBatch)
                withExtendedLifetime(outputSessionLease) {}
                savingResultIDs.remove(resultID)
                photoSaveTasks[resultID] = nil
            }
            do {
                try await PhotoLibrarySaver.save(url, mediaKind: mediaKind, point: point, undoBatch: undoBatch, pairedVideoURL: pairedVideoURL)
                guard selectionToken == mediaSelectionToken,
                      results.contains(where: { $0.id == resultID }) else { return }
                savedResultIDs.insert(resultID)
                if copyDeliveryOutcomes != nil {
                    copyDeliveryOutcomes?[resultID] = .saved
                }
            } catch is CancellationError {
                return
            } catch {
                guard selectionToken == mediaSelectionToken,
                      results.contains(where: { $0.id == resultID }) else { return }
                statusMessage = error.localizedDescription
            }
        }
        photoSaveTasks[resultID] = task
    }

    private func clearSelectedMediaState(clearStatus: Bool) {
        libraryReplacementProgress = nil
        photoUndoHistory = PhotoEditUndoHistory()
        clearUndoBatchIDs = []
        resultsUndoBatch = nil
        mediaSelectionToken = UUID()
        releaseCurrentOutputSession()
        selectedLibraryTemporaryFiles?.cancelAndRemoveAll()
        selectedLibraryTemporaryFiles = nil
        supersededLibraryCacheURLs = []
        removeTemporaryLibraryFiles(selectedURLs, origins: originsByURL)
        selectedURLs = []
        originsByURL = [:]
        displayNamesByURL = [:]
        fallbackCaptureDatesByURL = [:]
        selectedLibraryModificationDatesByURL = [:]
        providerOnlyCopyURLs = []
        mediaKindsByURL = [:]
        availabilityIssuesByURL = [:]
        libraryPreflightFailures = []
        exportDirectoryAccess = nil
        expiredExportDirectoryURL = nil
        exportsToPhotos = true
        outputMode = settings.preferredPhotoOutputMode
        outputModesByKind = [:]
        processedMode = nil
        processedModeByURL = [:]
        results = []
        locationRemovalResults = []
        isShowingDetailedResults = false
        replacementOutcomes = [:]
        copyDeliveryOutcomes = nil
        savedResultIDs = []
        if clearStatus { statusMessage = nil }
    }

    private func releaseUnusedRetryOutputSessions() {
        guard !retainedRetrySessions.isEmpty else { return }
        let outputURLs = results.flatMap { result -> [URL] in
            guard case .success(let outputURL, _, _, _, _, _) = result.outcome else { return [] }
            return [outputURL, result.pairedVideoURL].compactMap { $0 }
        }
        let undoURLs = photoUndoHistory.batches.flatMap(\.retainedFileURLs)
        retainedRetrySessions = PhotoTaggerOutputSessionStore.retainingReferencedSessions(
            retainedRetrySessions, referencedBy: selectedURLs + outputURLs + undoURLs)
    }

    private func releaseCurrentOutputSession() {
        let session = appOwnedOutputSessionURL
        let outputSessionLease = appOwnedOutputSessionLease
        let retainedSessions = retainedRetrySessions
        retainedRetrySessions = []
        let tasks = Array(photoSaveTasks.values)
        for task in tasks { task.cancel() }
        appOwnedOutputSessionURL = nil
        appOwnedOutputSessionLease = nil
        photoSaveTasks = [:]
        savingResultIDs = []
        exportingResultID = nil
        guard session != nil || !retainedSessions.isEmpty else { return }
        Task {
            defer {
                withExtendedLifetime(outputSessionLease) {}
                withExtendedLifetime(retainedSessions) {}
            }
            await PhotoTaggerOutputSessionStore.cancelTasksAndRemoveSession(
                session, waitingFor: tasks
            )
            for (url, _) in retainedSessions {
                await PhotoTaggerOutputSessionStore.cancelTasksAndRemoveSession(url, waitingFor: [])
            }
        }
    }

    private func removeTemporaryLibraryFiles(
        _ urls: [URL],
        origins: [URL: PhotoInputOrigin]
    ) {
        for url in urls {
            guard case .applePhotos = origins[url] else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private nonisolated static func photoLibraryAssetInfos(
        for assetIdentifiers: [String]
    ) -> [String: PhotoLibraryAssetInfo] {
        guard !assetIdentifiers.isEmpty else { return [:] }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [:] }

        let assets = PHAsset.fetchAssets(
            withLocalIdentifiers: assetIdentifiers,
            options: nil
        )
        var infos: [String: PhotoLibraryAssetInfo] = [:]
        infos.reserveCapacity(assets.count)
        assets.enumerateObjects { asset, _, _ in
            if let info = photoLibraryAssetInfo(for: asset) {
                infos[asset.localIdentifier] = info
            }
        }
        return infos
    }

    private nonisolated static func photoLibraryAssetInfo(
        for asset: PHAsset
    ) -> PhotoLibraryAssetInfo? {
        let resources = PHAssetResource.assetResources(for: asset)
        let resourceDescriptors = resources.map { resource in
            PhotoLibraryResourceDescriptor(
                originalFilename: resource.originalFilename,
                uniformTypeIdentifier: resource.uniformTypeIdentifier,
                assetResourceType: resource.type,
                role: photoLibraryResourceRole(for: resource.type)
            )
        }
        let mediaKind: TaggedMediaKind
        switch asset.mediaType {
        case .image:
            mediaKind = resourceDescriptors.contains(where: { resource in
                PhotoLibraryResourceFilenamePolicy.preferredFilename(
                    mediaKind: .rawPhoto,
                    resources: [resource]
                ) != nil
            }) ? .rawPhoto : .photo
        case .video:
            mediaKind = .video
        default: return nil
        }
        let originalFilename = PhotoLibraryResourceFilenamePolicy.preferredFilename(
            mediaKind: mediaKind,
            resources: resourceDescriptors
        )
        return PhotoLibraryAssetInfo(
            captureDate: asset.creationDate,
            modificationDate: asset.modificationDate,
            mediaKind: mediaKind,
            originalFilename: originalFilename
        )
    }

    private func mediaKind(for item: PhotosPickerItem) -> TaggedMediaKind? {
        PhotoLibraryContentTypePolicy.mediaKind(for: item.supportedContentTypes)
    }

    private nonisolated static func photoLibraryResourceRole(
        for type: PHAssetResourceType
    ) -> PhotoLibraryResourceRole {
        switch type {
        case .photo, .alternatePhoto, .fullSizePhoto, .adjustmentBasePhoto, .photoProxy:
            return .photo
        case .video, .fullSizeVideo, .pairedVideo, .fullSizePairedVideo,
             .adjustmentBasePairedVideo, .adjustmentBaseVideo:
            return .video
        default:
            return .other
        }
    }

    private func helpMessage(for topic: PhotoHelpTopic) -> String {
        switch topic {
        case .matching:
            return L10n.text("从已有记录或导入的 GPX 中，查找最接近拍摄时间的地点。")
        case .metadata:
            return L10n.text("开启后写入对应信息，关闭则不写入。")
        }
    }

    private func importGPX(
        _ request: GPXCoordinateImportRequest,
        coordinateSystem: CoordinateReferenceSystem
    ) {
        cancelGPXImport(clearMessage: false)
        let url = request.url
        let importContext = store.pointImportContext
        let token = UUID()
        gpxImportToken = token
        isImportingGPX = true
        gpxImportMessage = L10n.text("正在导入…")
        gpxImportTask = Task { @MainActor in
            defer { withExtendedLifetime(request) {} }
            do {
                let points = try await Task.detached(priority: .userInitiated) {
                    try GPXImporter.points(from: url, coordinateSystem: coordinateSystem)
                }.value
                try Task.checkCancellation()
                guard token == gpxImportToken else { throw CancellationError() }
                let importedPoints = try store.importNewPoints(points, context: importContext)
                let count = importedPoints.count
                gpxImportMessage = count == 0
                    ? L10n.text("没有可导入的新地点。")
                    : L10n.format(
                        "已导入 %lld 个地点，可直接匹配照片、视频与 RAW。",
                        Int64(count)
                    )
                if count > 0 {
                    cloud.noteLocalMutation(importedPoints)
                    _ = dailyGPX.noteLocationMutations(
                        importedPoints,
                        exportImmediately: true
                    )
                }
                guard token == gpxImportToken else { return }
                isImportingGPX = false
                gpxImportTask = nil
                if count > 0 {
                    // Local import is complete and matching can start now.
                    // Cloud/GPX maintenance continues independently so a slow
                    // CloudKit request does not keep the import UI locked.
                    Task { @MainActor in
                        _ = await cloud.refreshGPXIfDue()
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard token == gpxImportToken else { return }
                isImportingGPX = false
                gpxImportTask = nil
                gpxImportMessage = error.localizedDescription
            }
        }
    }

    private func cancelGPXImport(clearMessage: Bool) {
        gpxImportTask?.cancel()
        gpxImportTask = nil
        gpxImportToken = UUID()
        isImportingGPX = false
        if clearMessage { gpxImportMessage = nil }
    }
}

/// Reflows the same field and switch when their actual minimum widths no
/// longer fit. Keeping one set of subviews preserves editing focus on resize.
private struct MetadataEditorRowLayout: Layout {
    let stacksControls: Bool

    private struct Metrics {
        let width: CGFloat
        let label: CGSize
        let field: CGSize
        let toggle: CGSize
        let isStacked: Bool

        var headerHeight: CGFloat { max(label.height, toggle.height) }
        var height: CGFloat {
            isStacked ? headerHeight + 10 + field.height + 16
                : max(headerHeight, field.height)
        }
    }

    private func metrics(width proposedWidth: CGFloat?, subviews: Subviews) -> Metrics {
        let label = subviews[0].sizeThatFits(.unspecified)
        let toggle = subviews[2].sizeThatFits(.unspecified)
        let field = subviews[1].sizeThatFits(.unspecified)
        let minimumField = subviews[1].sizeThatFits(ProposedViewSize(width: 0, height: nil))
        // The former HStack included a zero-minimum spacer and three 12pt gaps.
        let width = proposedWidth.flatMap { $0.isFinite ? max(0, $0) : nil }
            ?? label.width + field.width + toggle.width + 36
        let stacked = stacksControls
            || width < label.width + minimumField.width + toggle.width + 36
        let measuredLabel = stacked
            ? subviews[0].sizeThatFits(ProposedViewSize(
                width: max(0, width - toggle.width - 8), height: nil))
            : label
        let measuredField = subviews[1].sizeThatFits(ProposedViewSize(
            width: stacked ? width : max(0, width - label.width - toggle.width - 36),
            height: nil))
        return Metrics(width: width, label: measuredLabel, field: measuredField,
                       toggle: toggle, isStacked: stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let measured = metrics(width: proposal.width, subviews: subviews)
        return CGSize(width: measured.width, height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let measured = metrics(width: bounds.width, subviews: subviews)
        let top = bounds.minY + (measured.isStacked ? 8 : 0)
        let headerHeight = measured.isStacked ? measured.headerHeight : measured.height
        let fieldX = measured.isStacked ? 0
            : bounds.width - measured.toggle.width - 12 - measured.field.width
        let fieldY = measured.isStacked ? top + headerHeight + 10
            : top + (headerHeight - measured.field.height) / 2
        let placements: [(CGFloat, CGFloat, CGSize)] = [
            (0, top + (headerHeight - measured.label.height) / 2, measured.label),
            (fieldX, fieldY, measured.field),
            (bounds.width - measured.toggle.width,
             top + (headerHeight - measured.toggle.height) / 2, measured.toggle)
        ]
        for (index, placement) in placements.enumerated() {
            let (leading, y, size) = placement
            // SwiftUI mirrors Layout placements in RTL. Keep these positions
            // in the layout's logical leading-to-trailing coordinate space.
            let x = bounds.minX + leading
            subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height))
        }
    }
}

private struct MetadataTextFieldChrome: ViewModifier {
    let isFocused: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .textFieldStyle(.plain)
            .controlSize(.regular)
            .padding(.vertical, 5)
            .frame(minWidth: 120, maxWidth: .infinity, minHeight: 30)
            .contentShape(Rectangle())
        #else
        content
            .textFieldStyle(.plain)
        #endif
    }
}

/// Keeps editable metadata close to the trailing controls without changing
/// text alignment when focus moves. The field grows only within this stable
/// right-side lane, so the caret remains predictable and long values use the
/// platform's native single-line scrolling.
private struct MetadataEditorFrame: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if dynamicTypeSize.isAccessibilitySize {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            compactFrame(content)
        }
        #else
        compactFrame(content)
        #endif
    }

    private func compactFrame(_ content: Content) -> some View {
        content.frame(
            minWidth: 120,
            idealWidth: 220,
            maxWidth: 260,
            alignment: .leading
        )
    }
}

#if os(macOS)
final class FirstMouseMetadataTextField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
struct MacMetadataTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isFocused: Bool
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> FirstMouseMetadataTextField {
        let textField = FirstMouseMetadataTextField()
        textField.delegate = context.coordinator
        textField.isBezeled = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .preferredFont(forTextStyle: .body)
        textField.textColor = .labelColor
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.isScrollable = true
        textField.cell?.wraps = false
        textField.stringValue = text
        textField.placeholderString = placeholder
        textField.alignment = .left
        textField.setAccessibilityLabel(L10n.text(accessibilityLabel))
        textField.setAccessibilityIdentifier(accessibilityIdentifier)
        return textField
    }

    func updateNSView(
        _ textField: FirstMouseMetadataTextField,
        context: Context
    ) {
        context.coordinator.parent = self
        let editor = textField.currentEditor()
        let hasMarkedText = (editor as? NSTextView)?.hasMarkedText() == true
        if textField.stringValue != text,
           editor == nil || (!context.coordinator.hasPendingLocalEdit && !hasMarkedText) {
            textField.stringValue = text
        }
        textField.placeholderString = placeholder
        textField.setAccessibilityLabel(L10n.text(accessibilityLabel))
        textField.alignment = .left
        textField.currentEditor()?.alignment = .left
        if isFocused, editor == nil {
            DispatchQueue.main.async { [weak textField] in
                guard let textField,
                      textField.currentEditor() == nil,
                      context.coordinator.parent.isFocused else { return }
                _ = textField.window?.makeFirstResponder(textField)
            }
        } else if !isFocused, editor != nil {
            DispatchQueue.main.async { [weak textField] in
                guard let textField,
                      let currentEditor = textField.currentEditor(),
                      !context.coordinator.parent.isFocused,
                      let window = textField.window,
                      window.firstResponder === currentEditor || window.firstResponder === textField else {
                    return
                }
                window.makeFirstResponder(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MacMetadataTextField
        var hasPendingLocalEdit = false

        init(parent: MacMetadataTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            hasPendingLocalEdit = false
            parent.onFocusChange(true)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let textField = notification.object as? NSTextField else { return }
            hasPendingLocalEdit = true
            parent.text = textField.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if hasPendingLocalEdit, let textField = notification.object as? NSTextField {
                parent.text = textField.stringValue
            }
            hasPendingLocalEdit = false
            parent.onFocusChange(false)
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else {
                return false
            }
            if hasPendingLocalEdit, let textField = control as? NSTextField {
                parent.text = textField.stringValue
            }
            hasPendingLocalEdit = false
            parent.onSubmit()
            return true
        }
    }
}
#endif

private enum PhotoHelpTopic: String, Identifiable {
    case matching
    case metadata

    var id: String { rawValue }

    var title: String {
        switch self {
        case .matching: L10n.text("地点匹配")
        case .metadata: L10n.text("写入信息")
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .matching: L10n.text("了解地点匹配")
        case .metadata: L10n.text("了解写入信息")
        }
    }
}


/// Both icons reserve identical space, including while an operation is running.
private struct PhotoInformationActionLabel: View {
    let systemImage: String
    let isBusy: Bool
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 28
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 20

    var body: some View {
        Group {
            if isBusy { ProgressView().controlSize(.small) }
            else { Image(systemName: systemImage).font(.body) }
        }
        .frame(width: width, height: height)
    }
}

/// Both actions share native capsule metrics; unavailable undo uses a quiet fill.
private struct PhotoInformationActionStyle: ViewModifier {
    var isAvailable = true

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if !isAvailable {
                content.buttonStyle(UnavailablePhotoInformationActionStyle())
            } else if #available(iOS 26.0, macOS 26.0, *) {
                content.buttonStyle(.glass)
            } else {
                content.buttonStyle(.bordered).tint(.gray)
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .foregroundStyle(.primary)
        .frame(minHeight: ShutterMapDesign.infoButtonHitSize)
    }
}

/// A flat disabled surface keeps the icon legible without glass or shadows.
private struct UnavailablePhotoInformationActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            #if os(macOS)
            .padding(.vertical, 4)
            #else
            .padding(.vertical, 7)
            #endif
            .background(.quaternary.opacity(0.6), in: Capsule())
    }
}
