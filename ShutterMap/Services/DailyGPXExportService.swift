import Foundation
import Combine
import CryptoKit

/// Exact payload counts cover older files without identifiers as well. An
/// identified millisecond record can also be covered by the precise version of
/// that same record. Never spend one destination record twice.
private struct GPXCleanupInventory {
    private var counts: [String: Int] = [:]
    private var byID: [UUID: (point: LocationPoint, payload: String)] = [:]

    init(_ existing: [LocationPoint]) {
        var seen: Set<UUID> = []
        for point in existing {
            let payload = GPXExporter.pointPayload(point)
            counts[payload, default: 0] += 1
            byID[point.id] = seen.insert(point.id).inserted ? (point, payload) : nil
        }
    }

    func missing(from expected: [LocationPoint], legacyArchive: Bool) -> [LocationPoint] {
        var used: [String: Int] = [:]
        var usedIDs: Set<UUID> = []
        // Reserve identified exact matches first. Otherwise an old point can
        // consume the identical millisecond payload of a different identifier.
        let remaining = expected.compactMap { point -> (LocationPoint, String)? in
            let payload = GPXExporter.pointPayload(point)
            if byID[point.id]?.payload == payload, usedIDs.insert(point.id).inserted {
                used[payload, default: 0] += 1
                return nil
            }
            return (point, payload)
        }
        let unmatched = remaining.filter { _, payload in
            guard used[payload, default: 0] < counts[payload, default: 0] else { return true }
            used[payload, default: 0] += 1
            return false
        }
        guard legacyArchive else { return unmatched.map { $0.0 } }
        return unmatched.compactMap { point, payload in
            guard !usedIDs.contains(point.id), let precise = byID[point.id],
                  GPXExporter.pointPayload(precise.point, millisecondPrecision: true) == payload,
                  used[precise.payload, default: 0] < counts[precise.payload, default: 0] else { return point }
            used[precise.payload, default: 0] += 1
            usedIDs.insert(point.id)
            return nil
        }
    }
}

private actor GPXMutationInspectionResult {
    private var points: [LocationPoint]?

    func store(_ points: [LocationPoint]) {
        guard self.points == nil else { return }
        self.points = points
    }

    func load() -> [LocationPoint]? {
        points
    }
}

/// NSFileCoordinator.cancel() is explicitly callable from any thread.
/// A per-inspection token never cancels a later export's coordinator.
final class GPXFileInspectionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var coordinator: NSFileCoordinator?
    private var cancelled = false

    func install(_ coordinator: NSFileCoordinator) throws {
        lock.lock()
        let stopped = cancelled
        if !stopped { self.coordinator = coordinator }
        lock.unlock()
        if stopped { throw CancellationError() }
    }

    func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        try Task.checkCancellation()
    }

    func clear() {
        lock.lock()
        coordinator = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = coordinator
        lock.unlock()
        active?.cancel()
    }
}

/// GPX file coordination is advisory to a CloudKit snapshot. A stalled Drive
/// provider must not hold the CloudKit lease or prevent the local token commit.
@MainActor
enum GPXInspectionDeadline {
    static func inspect(
        fallback: [LocationPoint],
        timeout: TimeInterval = 5,
        operation: @escaping @Sendable () async throws -> [LocationPoint]
    ) async throws -> [LocationPoint] {
        try Task.checkCancellation()
        let result = GPXMutationInspectionResult()
        let request = Task {
            do {
                try Task.checkCancellation()
                await result.store(try await operation())
            } catch {
                await result.store(fallback)
            }
        }
        defer { request.cancel() }
        let clock = ContinuousClock()
        let delay = timeout.isFinite ? min(max(timeout, 0.001), 30) : 5
        let deadline = clock.now.advanced(by: .seconds(delay))
        while true {
            try Task.checkCancellation()
            if let points = await result.load() { return points }
            if clock.now >= deadline { return fallback }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// A timed-out FileProvider call may keep running. Retain its single worker
/// slot until it really exits; retries fail promptly instead of accumulating
/// blocked tasks or allowing a late writer to overlap the next writer.
final class GPXFileWorkLane: @unchecked Sendable {
    private let lock = NSLock()
    private var occupied = false
    var isBusy: Bool { lock.withLock { occupied } }
    func acquire() -> Bool {
        lock.withLock {
            guard !occupied else { return false }
            occupied = true
            return true
        }
    }
    func release() { lock.withLock { occupied = false } }

    @MainActor
    func run<Value: Sendable>(
        until deadline: ContinuousClock.Instant,
        cancellation: GPXFileInspectionCancellation,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw GPXFileWaitError.timedOut }
        guard acquire() else { throw GPXFileWaitError.busy }
        let result = GPXFileWorkResult<Value>()
        let request = Task.detached {
            let completed: Result<Value, Error>
            do {
                try cancellation.checkCancellation()
                let value = try await operation()
                try cancellation.checkCancellation()
                completed = .success(value)
            } catch { completed = .failure(error) }
            self.release()
            result.store(completed)
        }
        return try await withTaskCancellationHandler {
            defer { request.cancel() }
            do {
                while true {
                    try Task.checkCancellation()
                    if let completed = result.load() { return try completed.get() }
                    guard ContinuousClock.now < deadline else { throw GPXFileWaitError.timedOut }
                    try await Task.sleep(for: .milliseconds(25))
                }
            } catch {
                cancellation.cancel()
                throw error
            }
        } onCancel: {
            cancellation.cancel()
            request.cancel()
        }
    }
}

private final class GPXFileWorkResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    func store(_ value: Result<Value, Error>) { lock.withLock { result = value } }
    func load() -> Result<Value, Error>? { lock.withLock { result } }
}

enum GPXFileWaitError: LocalizedError {
    case timedOut, busy
    var errorDescription: String? {
        switch self {
        case .timedOut: L10n.text("GPX 文件等待超时，未完成的更新已保留，请稍后重试。")
        case .busy: L10n.text("文件服务仍在结束上次操作，请稍后重试。")
        }
    }
}

/// A completed layout belongs to one destination, not just one filename
/// grouping. In particular, a cloud layout cannot certify stale local files.
struct GPXReconciliationTarget: Codable, Equatable, Sendable {
    let grouping: String
    let storageMode: String
    let accountScope: String?
    let storage: String
    let directoryPath: String
    let ubiquityIdentityTokenData: Data?

    func matchesConfiguration(
        grouping: GPXFileGrouping,
        storageMode: LocationStorageMode,
        accountScope: String?
    ) -> Bool {
        self.grouping == grouping.rawValue
            && self.storageMode == storageMode.rawValue
            && self.accountScope == accountScope
    }
}

@MainActor
final class DailyGPXExportService: ObservableObject {
    nonisolated static let coordinatedWriteOptions:
        NSFileCoordinator.WritingOptions = .forMerging
    nonisolated static let iCloudContainerIdentifier =
        AppIdentity.iCloudContainerID
    nonisolated static let immediateMutationExportCoalescingDelay:
        TimeInterval = 0.15

    private struct BackgroundExportJob: Sendable {
        let day: Date
        let coveredDays: Set<Date>
        let points: [LocationPoint]
        let cutoffDate: Date
        let name: String
        let url: URL
        let storage: Storage
        let grouping: GPXFileGrouping
        let currentFilenameByID: [UUID: String]
        let supersededPoints: [GPXSupersededPoint]
    }

    private struct CoordinatedWriteResult: Sendable {
        let pointCount: Int
        let writtenAt: Date?
    }

    private struct BackgroundExportSuccess: Sendable {
        let job: BackgroundExportJob
        let result: CoordinatedWriteResult
    }

    private struct BackgroundExportFailure: Sendable {
        let day: Date
        let message: String
    }

    fileprivate struct BackgroundDestination: Equatable, Sendable {
        let url: URL
        let storage: Storage
        let ubiquityIdentityTokenData: Data?
    }

    private struct BackgroundDestinationRequest: Sendable {
        let usesICloud: Bool
        let hasCloudDocumentsEntitlement: Bool
        let lastSuccessfulStorageRawValue: String?
        let localDirectoryOverride: URL?
    }

    fileprivate struct CleanupConfiguration: Equatable, Sendable {
        let grouping: GPXFileGrouping
        let storageMode: LocationStorageMode
        let accountScope: String?
        let timeZoneIdentifier: String
    }

    /// The settings window that presented these files keeps its own confirmation snapshot.
    struct CleanupPlan: Sendable {
        fileprivate let configuration: CleanupConfiguration
        fileprivate let destination: BackgroundDestination
        fileprivate let candidateDigests: [String: Data]
        var filenames: [String] { candidateDigests.keys.sorted() }
        var grouping: GPXFileGrouping { configuration.grouping }
    }

    private var cleanupConfiguration: CleanupConfiguration {
        .init(grouping: settings.gpxFileGrouping,
              storageMode: settings.locationStorageMode,
              accountScope: store.activeCloudAccountScope,
              timeZoneIdentifier: Calendar.autoupdatingCurrent.timeZone.identifier)
    }

    private var cleanupDestinationRequest: BackgroundDestinationRequest {
        .init(usesICloud: settings.locationStorageMode.usesICloud,
              hasCloudDocumentsEntitlement: ICloudCapability.hasCloudDocumentsEntitlement,
              lastSuccessfulStorageRawValue: defaults.string(forKey: Self.lastSuccessfulStorageKey),
              localDirectoryOverride: localDirectoryOverride)
    }

    private enum BackgroundDestinationValidation: Sendable {
        case matches
        case changed
        case unavailable(String)

        var isUnavailable: Bool {
            if case .unavailable = self { return true }
            return false
        }
    }

    private struct BackgroundExportOutcome: Sendable {
        let successes: [BackgroundExportSuccess]
        let failures: [BackgroundExportFailure]
    }

    private struct BackgroundExportSnapshot: Sendable {
        let mutationRevision: UInt64
        let grouping: GPXFileGrouping
        let storageMode: LocationStorageMode
        let timeZoneIdentifier: String
        let reconciliationTarget: GPXReconciliationTarget
        let historyWasLoading: Bool
        let historyGeneration: UInt64
        let now: Date
        let advancesSchedule: Bool
        let jobs: [BackgroundExportJob]
        let journalScope: String?
        let journalEntries: [PendingGPXMutation]
    }

    private struct BackgroundExportPassResult {
        let attempted: Bool
        let succeeded: Bool
        let needsImmediateFollowUp: Bool
    }

    /// Serializes every background GPX writer without occupying MainActor.
    /// `NSFileCoordinator` may wait for iCloud Drive, so its whole critical
    /// section belongs on this actor rather than in a SwiftUI/location callback.
    private actor BackgroundFileExecutor {
        func resolveAndPrepareDestination(
            for request: BackgroundDestinationRequest
        ) throws -> BackgroundDestination {
            try DailyGPXExportService.backgroundDestinationDirectory(
                for: request,
                preparesDirectory: true
            )
        }

        func validateDestination(
            _ expected: BackgroundDestination,
            request: BackgroundDestinationRequest
        ) -> BackgroundDestinationValidation {
            let current: BackgroundDestination
            do {
                current = try DailyGPXExportService
                    .backgroundDestinationDirectory(
                    for: request,
                    preparesDirectory: false
                )
            } catch {
                return .unavailable(error.localizedDescription)
            }
            return DailyGPXExportService.backgroundDestinationStillMatches(
                expectedURL: expected.url,
                expectedStorage: expected.storage,
                expectedIdentityTokenData:
                    expected.ubiquityIdentityTokenData,
                currentURL: current.url,
                currentStorage: current.storage,
                currentIdentityTokenData:
                    current.ubiquityIdentityTokenData
            )
                ? .matches
                : .changed
        }

        func remoteMutationsMissingFromExistingGPX(
            _ points: [LocationPoint],
            request: BackgroundDestinationRequest,
            grouping: GPXFileGrouping,
            calendar: Calendar,
            cancellation: GPXFileInspectionCancellation
        ) throws -> [LocationPoint] {
            try Task.checkCancellation()
            let destination = try resolveAndPrepareDestination(for: request)
            try Task.checkCancellation()
            return DailyGPXExportService
                .remoteMutationsMissingFromExistingGPX(
                    points,
                    directory: destination.url,
                    grouping: grouping,
                    calendar: calendar,
                    cancellation: cancellation
                )
        }

        func export(_ jobs: [BackgroundExportJob], cancellation: GPXFileInspectionCancellation) -> BackgroundExportOutcome {
            DailyGPXExportService.performBackgroundExports(jobs, cancellation: cancellation)
        }

        func missingGPXDays(
            tracks: [DayTrack],
            directory: URL,
            grouping: GPXFileGrouping
        ) throws -> Set<Date> {
            let filenames = Set(
                try FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ).map(\.lastPathComponent)
            )
            return DailyGPXPlan.missingGPXDays(
                tracks: tracks,
                existingFilenames: filenames,
                grouping: grouping
            )
        }

        func verifyCleanupCoverage(
            tracks: [DayTrack],
            destination: BackgroundDestination,
            request: BackgroundDestinationRequest,
            grouping: GPXFileGrouping,
            candidateFilenames: Set<String>,
            cancellation: GPXFileInspectionCancellation
        ) throws -> [String: Data]? {
            let before = try DailyGPXExportService.backgroundDestinationDirectory(
                for: request, preparesDirectory: false
            )
            guard before == destination else { return nil }
            // Ordinary exports use the database and reconcile nearby fixes.
            // Cleanup must additionally preserve exact records that exist only
            // in old layouts before it can certify those files for deletion.
            try DailyGPXExportService.completeCleanupLayout(
                tracks: tracks,
                directory: destination.url,
                grouping: grouping,
                candidateFilenames: candidateFilenames,
                cancellation: cancellation,
                validateDestination: {
                    let live = try DailyGPXExportService.backgroundDestinationDirectory(
                        for: request, preparesDirectory: false
                    )
                    guard live == destination else {
                        throw GeneratedGPXCleanupError.fileListChanged
                    }
                }
            )
            let digests = try DailyGPXExportService.cleanupCoverageDigests(
                tracks: tracks,
                directory: destination.url,
                grouping: grouping,
                candidateFilenames: candidateFilenames,
                cancellation: cancellation
            )
            let after = try DailyGPXExportService.backgroundDestinationDirectory(
                for: request, preparesDirectory: false
            )
            return after == destination ? digests : nil
        }
    }

    nonisolated static func mergedGPXRequiresWrite(
        existingPoints: [LocationPoint]?,
        mergedPoints: [LocationPoint]
    ) -> Bool {
        guard let existingPoints else { return true }
        // The merged plan also repairs coarse/invalid legacy rows. They must
        // not disappear from the comparison merely because export filters them.
        guard existingPoints.allSatisfy(\.canBeWrittenToGPX) else { return true }
        return GPXExporter.semanticPointPayloads(existingPoints)
            != GPXExporter.semanticPointPayloads(mergedPoints)
    }

    /// Resolve a persisted revision against one coordinated snapshot. A legacy
    /// millisecond record can stand in for the precise record only if it is
    /// unambiguous. Two distinguishable records must never consume one proof.
    nonisolated static func onDiskRevisions(_ revisions: [GPXSupersededPoint],
                                            existing: [LocationPoint]) throws -> [GPXSupersededPoint] {
        let available = Set(GPXExporter.semanticPointPayloads(existing))
        var exactByMatchedPayload: [String: String] = [:]
        return try revisions.map { revision in
            var matched = revision.payload
            if let legacy = revision.legacyPayload, available.contains(legacy) {
                guard !available.contains(revision.payload) else { throw ExportError.supersededPointConflict }
                matched = legacy
            }
            if let previous = exactByMatchedPayload[matched], previous != revision.payload {
                throw ExportError.supersededPointConflict
            }
            exactByMatchedPayload[matched] = revision.payload
            return GPXSupersededPoint(id: revision.id, payload: matched)
        }
    }

    /// A partially committed remote batch may replay the same supersession.
    /// Collapse only an identical UUID and old payload; distinct identities
    /// with equal payloads remain ambiguous and fail closed in the GPX plan.
    nonisolated static func uniqueSupersededPoints(
        _ points: [GPXSupersededPoint]
    ) -> [GPXSupersededPoint] {
        var unique: [GPXSupersededPoint] = []
        var seen: Set<GPXSupersededPoint> = []
        for point in points {
            if seen.insert(point).inserted {
                unique.append(point)
            }
        }
        return unique
    }

    /// A background writer may only acknowledge the dirty markers it actually
    /// observed. A later mutation can compact into the same persisted timestamp
    /// bucket, so the in-memory revision -- not marker equality -- is decisive.
    nonisolated static func backgroundExportMayClearPendingMutations(
        snapshotRevision: UInt64,
        currentRevision: UInt64,
        configurationMatches: Bool
    ) -> Bool {
        configurationMatches && snapshotRevision == currentRevision
    }

    nonisolated static func backgroundDestinationStillMatches(
        expectedURL: URL,
        expectedStorage: Storage,
        expectedIdentityTokenData: Data?,
        currentURL: URL,
        currentStorage: Storage,
        currentIdentityTokenData: Data?
    ) -> Bool {
        expectedStorage == currentStorage
            && expectedURL.standardizedFileURL
                == currentURL.standardizedFileURL
            && expectedIdentityTokenData == currentIdentityTokenData
    }

    nonisolated static func backgroundExportNeedsImmediateFollowUp(
        hadWriteFailure: Bool,
        destinationUnavailable: Bool,
        mayClearPendingMutations: Bool,
        hasPendingMutations: Bool
    ) -> Bool {
        !hadWriteFailure
            && !destinationUnavailable
            && !mayClearPendingMutations
            && hasPendingMutations
    }

    nonisolated static func postSyncRefreshIsRequired(
        hasFullAccess: Bool,
        automaticScheduleIsEnabled: Bool,
        hasPendingMutations: Bool,
        retryAfter: Date?,
        cadenceIsDue: Bool,
        now: Date
    ) -> Bool {
        guard hasFullAccess, automaticScheduleIsEnabled else { return false }
        if let retryAfter, retryAfter > now { return false }
        // A CloudKit merge can add a durable dirty marker immediately after a
        // scheduled export advanced the cadence clock. The marker must win in
        // that case; otherwise the remote point waits a full 2/4-hour interval.
        return hasPendingMutations || cadenceIsDue
    }

    enum Storage: String, Equatable, Sendable {
        case iCloudDrive
        case localDocuments

        var label: String {
            switch self {
            case .iCloudDrive: "iCloud Drive"
            case .localDocuments: L10n.text("本机")
            }
        }
    }

    enum Status: Equatable {
        case idle
        case exporting
        case success(date: Date, pointCount: Int, storage: Storage)
        case upToDate
        case unavailable(String)

        var label: String {
            switch self {
            case .idle:
                L10n.text("等待更新")
            case .exporting:
                L10n.text("正在更新 GPX…")
            case .success(let date, _, let storage):
                "\(date.formatted(date: .omitted, time: .shortened)) · \(storage.label)"
            case .upToDate:
                L10n.text("没有待更新的 GPX 文件")
            case .unavailable(let message):
                message
            }
        }
    }

    static let shared = DailyGPXExportService()

    @Published private(set) var status: Status
    @Published private(set) var lastExportURL: URL?

    private let settings: AppSettings
    private let store: TrackStore
    private let fileManager = FileManager.default
    private let defaults: UserDefaults
    private let localDirectoryOverride: URL?
    private let hasFullAccess: @MainActor () -> Bool
    private let lowPowerRecordingState: (@MainActor () -> (isRecording: Bool, startedAt: Date?))?
    private static let lastSuccessfulUpdateKey = "lastSuccessfulGPXUpdateDate"
    private static let lastSuccessfulFileWriteKey =
        "lastSuccessfulGPXFileWriteDate"
    private static let lastCompletedRefreshKey = "lastCompletedGPXRefreshDate"
    private static let retryAfterKey = "nextGPXExportRetryDate"
    private static let lastSuccessfulLocationCaptureKey =
        "lastSuccessfulScheduledLocationCaptureDate"
    private static let locationCaptureRetryAfterKey =
        "nextScheduledLocationCaptureRetryDate"
    private static let locationCaptureRetryPendingKey =
        "scheduledLocationCaptureRetryPending"
    private static let pendingMutationTimestampsKey = "pendingGPXMutationTimestamps"
    private static let explicitMutationExportOwnersKey = "pendingExplicitGPXExportOwners.v1"
    private static let lastSuccessfulStorageKey = "lastSuccessfulGPXStorage"
    private static let lastSuccessfulPointCountKey = "lastSuccessfulGPXPointCount"
    private static let reconciledTargetKey = "reconciledGPXTarget.v2"
    private var isExporting = false
    private var storageModeTransitionPending = false
    private var storageModeTransitionOwnsWriteLane = false
    private var activeBackgroundWriteCancellation: GPXFileInspectionCancellation?
    private var activeBackgroundWriteHistoryGeneration: UInt64?
    private var pendingMutationRevision: UInt64 = 0
    private var immediateMutationExportTask: Task<Void, Never>?
    private var immediateMutationExportIgnoresRetryAfter = false
    private let backgroundFileExecutor = BackgroundFileExecutor()
    private let backgroundInspectionExecutor = BackgroundFileExecutor()
    private let backgroundWriteLane: GPXFileWorkLane
    private let backgroundInspectionLane = GPXFileWorkLane()
    private var storageContextObservation: AnyCancellable?

    /// An explicit directory confines this instance's file work to that directory,
    /// including cloud-mode exports, background inspection, and cleanup. The
    /// default instance continues to resolve its normal iCloud/local destination.
    init(
        defaults: UserDefaults = .standard,
        backgroundWriteLane: GPXFileWorkLane = GPXFileWorkLane(),
        settings: AppSettings? = nil,
        store: TrackStore? = nil,
        localDirectoryOverride: URL? = nil,
        lowPowerRecordingState: (@MainActor () -> (isRecording: Bool, startedAt: Date?))? = nil,
        hasFullAccess: @escaping @MainActor () -> Bool = { PurchaseManager.shared.hasFullAccess }
    ) {
        self.defaults = defaults
        self.backgroundWriteLane = backgroundWriteLane
        self.settings = settings ?? .shared
        self.store = store ?? .shared
        self.localDirectoryOverride = localDirectoryOverride
        self.hasFullAccess = hasFullAccess
        self.lowPowerRecordingState = lowPowerRecordingState
        // Older versions shared the file retry clock with failed GPS captures.
        // Preserve that GPS deadline before a successful file pass clears it.
        if defaults.object(forKey: Self.locationCaptureRetryAfterKey) == nil,
           defaults.bool(forKey: Self.locationCaptureRetryPendingKey),
           let retry = defaults.object(forKey: Self.retryAfterKey) as? Date {
            defaults.set(retry, forKey: Self.locationCaptureRetryAfterKey)
        }
        status = Self.restoredStatus(from: defaults)
        let initialMode = self.store.storageMode
        var observedContext = (
            initialMode, initialMode.usesICloud ? self.store.activeCloudAccountScope : nil
        )
        storageContextObservation = self.store.$points.sink { [weak self] _ in
            guard let self else { return }
            let mode = self.store.storageMode
            let context = (mode, mode.usesICloud ? self.store.activeCloudAccountScope : nil)
            let historyChanged = self.activeBackgroundWriteHistoryGeneration.map {
                $0 != self.store.locationCaptureHistoryGeneration
            } ?? false
            guard context != observedContext || historyChanged else { return }
            observedContext = context
            // Compare an active writer's generation, not the last points
            // publication: a local transition clears its obsolete raw cloud
            // scope after publishing, before a later local writer may start.
            self.activeBackgroundWriteCancellation?.cancel()
        }
    }

    private var reconciledTarget: GPXReconciliationTarget? {
        guard let data = defaults.data(forKey: Self.reconciledTargetKey) else {
            return nil
        }
        return try? JSONDecoder().decode(GPXReconciliationTarget.self, from: data)
    }

    private func recordReconciledTarget(_ target: GPXReconciliationTarget) {
        guard let data = try? JSONEncoder().encode(target) else { return }
        defaults.set(data, forKey: Self.reconciledTargetKey)
    }

    private func reconciliationTarget(
        for destination: BackgroundDestination,
        grouping: GPXFileGrouping,
        storageMode: LocationStorageMode
    ) -> GPXReconciliationTarget {
        GPXReconciliationTarget(
            grouping: grouping.rawValue,
            storageMode: storageMode.rawValue,
            accountScope: store.activeCloudAccountScope,
            storage: destination.storage.rawValue,
            directoryPath: destination.url.standardizedFileURL.path,
            ubiquityIdentityTokenData: destination.ubiquityIdentityTokenData
        )
    }

    private var reconciledConfigurationIsCurrent: Bool {
        reconciledTarget?.matchesConfiguration(
            grouping: settings.gpxFileGrouping,
            storageMode: settings.locationStorageMode,
            accountScope: store.activeCloudAccountScope
        ) == true
    }

    /// Hold the file lane while CloudSyncService commits a storage-mode change.
    /// A timed-out detached FileProvider writer keeps the lane occupied until
    /// it actually exits, so the new mode cannot become visible first.
    func beginStorageModeTransition() async -> Bool {
        guard !storageModeTransitionPending else { return false }
        storageModeTransitionPending = true
        activeBackgroundWriteCancellation?.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))

        while !Task.isCancelled, ContinuousClock.now < deadline {
            if !storageModeTransitionOwnsWriteLane,
               backgroundWriteLane.acquire() {
                storageModeTransitionOwnsWriteLane = true
            }
            if storageModeTransitionOwnsWriteLane, !isExporting {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        if storageModeTransitionOwnsWriteLane {
            backgroundWriteLane.release()
            storageModeTransitionOwnsWriteLane = false
        }
        storageModeTransitionPending = false
        return false
    }

    func endStorageModeTransition() {
        guard storageModeTransitionPending,
              storageModeTransitionOwnsWriteLane else { return }
        storageModeTransitionPending = false
        storageModeTransitionOwnsWriteLane = false
        backgroundWriteLane.release()

        guard !pendingMutationTimestamps.isEmpty
                || !reconciledConfigurationIsCurrent else { return }
        let priorTask = immediateMutationExportTask
        Task { @MainActor [weak self] in
            await priorTask?.value
            guard let self, !self.storageModeTransitionPending else { return }
            _ = await self.exportPendingDatesAndCurrentDayInBackground(
                advancesSchedule: false
            )
        }
    }

    private static func restoredStatus(from defaults: UserDefaults) -> Status {
        if defaults.object(forKey: retryAfterKey) as? Date != nil
            || defaults.object(forKey: locationCaptureRetryAfterKey) as? Date != nil {
            return .unavailable(
                L10n.text("上次更新未完成，将在系统允许时重试")
            )
        }
        return restoredSuccessfulStatus(from: defaults) ?? .idle
    }

    private static func restoredSuccessfulStatus(
        from defaults: UserDefaults
    ) -> Status? {
        // `lastSuccessfulUpdateKey` predates the separate file-write clock.
        // Keep it only as a migration fallback: scheduled refresh completion
        // and a GPX file content change are deliberately different events.
        guard let date =
                defaults.object(forKey: lastSuccessfulFileWriteKey) as? Date
                ?? defaults.object(forKey: lastSuccessfulUpdateKey) as? Date,
              let storageRawValue = defaults.string(
                forKey: lastSuccessfulStorageKey
              ),
              let storage = Storage(rawValue: storageRawValue) else {
            return nil
        }
        return .success(
            date: date,
            pointCount: max(
                defaults.integer(forKey: lastSuccessfulPointCountKey),
                0
            ),
            storage: storage
        )
    }

    private var explicitMutationExportScope: String {
        store.storageMode == .localOnly ? "local" : store.activeCloudAccountScope ?? "staging"
    }

    private var explicitMutationExportOwners: [String: String] {
        get {
            defaults.dictionary(forKey: Self.explicitMutationExportOwnersKey)
                as? [String: String] ?? [:]
        }
        set {
            guard newValue != explicitMutationExportOwners else { return }
            objectWillChange.send()
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.explicitMutationExportOwnersKey)
            } else {
                defaults.set(newValue, forKey: Self.explicitMutationExportOwnersKey)
            }
        }
    }

    private var stagedExplicitMutationBelongsToCurrentHistory: Bool {
        guard let value = explicitMutationExportOwners["staging"],
              let id = UUID(uuidString: value) else { return false }
        return store.points.contains { $0.id == id }
    }

    private var hasPendingExplicitMutationExport: Bool {
        (explicitMutationExportOwners[explicitMutationExportScope] != nil
            || stagedExplicitMutationBelongsToCurrentHistory) && hasPendingGPXMutations
    }

    /// An explicit continuous-session export remains authorized after its
    /// location stream stops. Keep only its account and a staging identity;
    /// ordinary imported/cloud mutations do not enable an automatic schedule.
    private func retainExplicitMutationExport() {
        guard hasPendingGPXMutations,
              let point = store.latestPoint(notAfter: Date()) else { return }
        var owners = explicitMutationExportOwners
        guard owners[explicitMutationExportScope] == nil else { return }
        owners[explicitMutationExportScope] = point.id.uuidString
        explicitMutationExportOwners = owners
    }

    private func finishExplicitMutationExportIfComplete() {
        guard !explicitMutationExportOwners.isEmpty,
              !hasPendingGPXMutations else { return }
        let includesStaging = stagedExplicitMutationBelongsToCurrentHistory
        var owners = explicitMutationExportOwners
        owners.removeValue(forKey: explicitMutationExportScope)
        if includesStaging { owners.removeValue(forKey: "staging") }
        explicitMutationExportOwners = owners
    }

    var nextScheduledExportDate: Date? {
        nextScheduledExportDate(now: Date())
    }

    func nextScheduledExportDate(now: Date) -> Date? {
        guard hasFullAccess() else { return nil }
        let stationaryAnchor = stationaryCarryForwardAnchor(through: now)
        let lowPowerCarryForwardEnabled = lowPowerInactivityRefreshEnabled
            && stationaryAnchor != nil
        let explicitExportIsPending = hasPendingExplicitMutationExport
        guard settings.automaticGPXExportEnabled
                || lowPowerCarryForwardEnabled || explicitExportIsPending else { return nil }
        #if os(iOS)
        let captureDate = nextScheduledLocationCaptureDate(now: now)
        #else
        // macOS refreshes files but has no scheduled Core Location capture.
        let captureDate: Date? = nil
        #endif
        if let retryAfter {
            return [max(retryAfter, now), captureDate].compactMap { $0 }.min()
        }
        let timedDate = DailyGPXPlan.nextScheduledRefreshDate(
            automaticExportEnabled: settings.automaticGPXExportEnabled,
            lastSuccessfulExport: lastSuccessfulUpdateDate,
            lastCompletedRefresh: lastCompletedRefreshDate,
            retryAfter: nil,
            hasPointsToExport: hasExportablePoints(through: now),
            now: now,
            intervalSeconds: settings.gpxUpdateIntervalSeconds
        )
        let inactivityDate = DailyGPXPlan.nextInactivityRefreshDate(
            isEnabled: lowPowerCarryForwardEnabled,
            lastSavedLocation: stationaryAnchor?.timestamp,
            now: now,
            intervalSeconds: settings.lowPowerStationaryUpdateIntervalSeconds,
            notBefore: lowPowerCarryForwardStartDate
        )
        return [timedDate, captureDate, inactivityDate, explicitExportIsPending ? now : nil]
            .compactMap { $0 }.min()
    }

    /// The next real scheduled location sample, excluding GPX/iCloud-only
    /// retries and the all-day stationary carry-forward cadence.
    var nextScheduledLocationCaptureDate: Date? {
        nextScheduledLocationCaptureDate(now: Date())
    }

    func nextScheduledLocationCaptureDate(now: Date) -> Date? {
        guard hasFullAccess(),
              settings.automaticGPXExportEnabled else { return nil }
        if let locationCaptureRetryAfter {
            return max(locationCaptureRetryAfter, now)
        }
        if let lastCapture = defaults.object(
            forKey: Self.lastSuccessfulLocationCaptureKey
        ) as? Date {
            return DailyGPXPlan.nextUpdateDate(
                lastSuccessfulUpdate: lastCapture,
                now: now,
                intervalSeconds: settings.gpxUpdateIntervalSeconds
            )
        }
        // Until the first capture on this version, retain the previous cadence.
        // A file-only failure must never prevent that capture from becoming due.
        return DailyGPXPlan.nextScheduledRefreshDate(
            automaticExportEnabled: true,
            lastSuccessfulExport: lastSuccessfulUpdateDate,
            lastCompletedRefresh: lastCompletedRefreshDate,
            retryAfter: nil,
            hasPointsToExport: hasExportablePoints(through: now),
            now: now,
            intervalSeconds: settings.gpxUpdateIntervalSeconds
        )
    }

    @discardableResult
    func refreshIfDue(now: Date = Date()) -> Bool {
        guard hasFullAccess(),
              updateIsDue(now: now) else { return false }
        return exportPendingDatesAndCurrentDay(now: now)
    }

    func updateIsDue(
        now: Date = Date(),
        ignoringRetryAfter: Bool = false
    ) -> Bool {
        guard hasFullAccess() else { return false }
        let stationaryAnchor = stationaryCarryForwardAnchor(through: now)
        let lowPowerCarryForwardEnabled = lowPowerInactivityRefreshEnabled
            && stationaryAnchor != nil
        let explicitExportIsPending = hasPendingExplicitMutationExport
        guard settings.automaticGPXExportEnabled
                || lowPowerCarryForwardEnabled || explicitExportIsPending else { return false }
        if let retryAfter, !ignoringRetryAfter {
            guard retryAfter <= now else { return false }
            if locationCaptureRetryIsPending { return true }
        }
        if explicitExportIsPending { return true }
        if automaticRefreshSchedule.isEnabled && hasPendingGPXMutations {
            return true
        }
        let timedLocationIsDue = DailyGPXPlan.scheduledRefreshIsDue(
            automaticExportEnabled: settings.automaticGPXExportEnabled,
            lastSuccessfulExport: lastSuccessfulUpdateDate,
            lastCompletedRefresh: lastCompletedRefreshDate,
            retryAfter: nil,
            hasPointsToExport: hasExportablePoints(through: now),
            now: now,
            intervalSeconds: settings.gpxUpdateIntervalSeconds
        )
        let inactivityRefreshIsDue = DailyGPXPlan.inactivityRefreshIsDue(
            isEnabled: lowPowerCarryForwardEnabled,
            lastSavedLocation: stationaryAnchor?.timestamp,
            now: now,
            intervalSeconds: settings.lowPowerStationaryUpdateIntervalSeconds,
            notBefore: lowPowerCarryForwardStartDate
        )
        return timedLocationIsDue || inactivityRefreshIsDue
    }

    func postSyncRefreshIsDue(now: Date = Date()) -> Bool {
        Self.postSyncRefreshIsRequired(
            hasFullAccess: hasFullAccess(),
            automaticScheduleIsEnabled: automaticRefreshSchedule.isEnabled
                || hasPendingExplicitMutationExport,
            hasPendingMutations: hasPendingGPXMutations,
            retryAfter: retryAfter,
            cadenceIsDue: updateIsDue(now: now),
            now: now
        )
    }

    /// A successful background pass clears every marker in the snapshot it
    /// actually wrote. If a marker is still present afterwards, a location or
    /// Cloud merge arrived outside that snapshot and needs a follow-up pass.
    var hasPendingGPXMutations: Bool {
        do {
            _ = try restorePendingGPXJournal()
            return pendingMutationTimestamps.contains { $0 <= Date() }
        } catch {
            // A database read failure must not turn an unexported point into
            // an apparent clean state for the background scheduler.
            return true
        }
    }

    @discardableResult
    private func restorePendingGPXJournal(now: Date = Date()) throws
        -> (scope: String, entries: [PendingGPXMutation])? {
        guard let journal = try store.pendingGPXMutationJournal() else { return nil }
        let currentByID = Dictionary(
            uniqueKeysWithValues: store.points.map { ($0.id, $0) }
        )
        let canResolveMissingIdentities = store.hasCompleteHistoryForGPX
            && !store.isRemoteMergeInProgress
        let stationaryRetractions: Set<Int64> = canResolveMissingIdentities
            ? Set(journal.entries.filter { entry in
                guard let id = entry.supersededID,
                      currentByID[id] == nil,
                      entry.timestamp <= now,
                      let payload = entry.supersededPayload,
                      Self.isStationaryGPXPayload(payload),
                      let observation = store.latestObservedPoint(notAfter: entry.timestamp),
                      observation.timestamp <= now else { return false }
                // Only a retained real observation can disprove an inferred
                // copy. Compare the serialized copy so GPX rounding alone does
                // not make an otherwise identical anchor look contradictory.
                if observation.timestamp == entry.timestamp { return true }
                let expectedCopy = LocationPoint(
                    timestamp: entry.timestamp,
                    latitude: observation.latitude, longitude: observation.longitude,
                    altitude: observation.measuredAltitude,
                    horizontalAccuracy: observation.measuredHorizontalAccuracy,
                    source: .stationaryInterval)
                return GPXExporter.semanticPointPayloads([expectedCopy]).first
                    != GPXExporter.journalPayloads(payload, at: entry.timestamp).exact
            }.map(\.sequence)) : []
        if canResolveMissingIdentities {
            let retainedArchiveSequences = Set(journal.entries
                .filter { entry in
                    guard let id = entry.supersededID else { return false }
                    return currentByID[id] == nil && !stationaryRetractions.contains(entry.sequence)
                }.map(\.sequence))
            if !retainedArchiveSequences.isEmpty {
                // The replacement was subsequently deleted. GPX intentionally
                // retains deleted location history, so the supersession no
                // longer has a current point to export and must not linger.
                try store.acknowledgeGPXMutationJournal(
                    scope: journal.scope,
                    sequences: retainedArchiveSequences
                )
            }
        }
        let readyEntries = journal.entries.filter { entry in
            guard entry.timestamp <= now else { return false }
            if let supersededID = entry.supersededID {
                // A corrected point dated in the future must reach its export
                // cutoff before removing its previous GPX representation.
                if let current = currentByID[supersededID] {
                    guard current.timestamp <= now else { return false }
                } else {
                    guard stationaryRetractions.contains(entry.sequence) else { return false }
                }
            }
            return true
        }
        let restored = pendingMutationTimestamps.union(
            readyEntries.map(\.timestamp)
        )
        if restored != pendingMutationTimestamps {
            setPendingMutationTimestamps(restored)
        }
        return (journal.scope, readyEntries)
    }

    /// Journal fingerprints are produced by GPXExporter, rather than imported
    /// XML. Match the complete source element to keep ordinary deletions on
    /// their existing archive-preservation path.
    nonisolated private static func isStationaryGPXPayload(_ payload: String) -> Bool {
        payload.contains("<shuttermap:source>stationaryInterval</shuttermap:source>")
    }

    func timedLocationUpdateIsDue(
        now: Date = Date(),
        ignoringRetryAfter: Bool = false
    ) -> Bool {
        guard let nextDate = nextScheduledLocationCaptureDate(now: now) else {
            return false
        }
        if ignoringRetryAfter, locationCaptureRetryAfter != nil { return true }
        return nextDate <= now
    }

    struct ScheduledRefreshPlan {
        let capturesLocation: Bool
        let refreshesFiles: Bool
        var isDue: Bool { capturesLocation || refreshesFiles }
    }

    /// The scheduler and its entry point use the same decision. A due GPS
    /// capture may run while a failed file write still observes its backoff.
    func scheduledRefreshPlan(
        now: Date = Date(),
        canCaptureLocation: Bool,
        ignoringRetryAfter: Bool = false
    ) -> ScheduledRefreshPlan {
        let capturesLocation = canCaptureLocation && timedLocationUpdateIsDue(
            now: now, ignoringRetryAfter: ignoringRetryAfter
        )
        let fileRetryIsDeferred = !ignoringRetryAfter
            && retryAfter.map { $0 > now } == true
        return ScheduledRefreshPlan(
            capturesLocation: capturesLocation,
            refreshesFiles: updateIsDue(
                now: now, ignoringRetryAfter: ignoringRetryAfter
            ) || (capturesLocation && !fileRetryIsDeferred)
        )
    }

    /// Copies the newest durable location at each elapsed interval. No GPS or
    /// CLLocationManager request occurs here; the source remains distinguishable
    /// from a measured fix in storage and CloudKit. If iOS runs the app late,
    /// every ordinary missed interval is restored instead of being collapsed
    /// into one point at the eventual wake time.
    enum StationaryCarryForwardResult {
        case notDue
        case saved(LocationPoint)
        case failed
    }

    func appendStationaryCarryForwardIfDue(now: Date = Date()) -> LocationPoint? {
        if case .saved(let point) = attemptStationaryCarryForwardIfDue(now: now) { return point }
        return nil
    }

    /// A failed SQLite write is different from an interval that is not due.
    /// Keep its retry deadline and error visible instead of letting a later
    /// successful export of unchanged history complete the scheduled pass.
    func attemptStationaryCarryForwardIfDue(now: Date = Date()) -> StationaryCarryForwardResult {
        guard hasFullAccess() else { return .notDue }
        let candidates = StationaryCarryForwardPolicy.points(
            from: stationaryCarryForwardAnchor(through: now),
            through: now,
            intervalSeconds: settings.lowPowerStationaryUpdateIntervalSeconds,
            isEnabled: lowPowerInactivityRefreshEnabled,
            notBefore: lowPowerCarryForwardStartDate
        )
        guard !candidates.isEmpty else { return .notDue }

        let appended = store.appendStationaryIntervals(candidates)
        guard let newest = appended.last else {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(store.persistenceError
                ?? L10n.text("无法确认新位置已保存，请稍后重试。"))
            return .failed
        }
        _ = noteLocationMutations(appended, exportImmediately: false)
        return .saved(newest)
    }

    /// Future imported/synced history stays in the store, but cannot anchor
    /// current inactivity scheduling or suppress an otherwise due stationary point.
    func stationaryCarryForwardAnchor(through date: Date) -> LocationPoint? {
        guard let latest = store.latestPoint(notAfter: date),
              latest.canBeWrittenToGPX,
              latest.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters else {
            return nil
        }
        // An unusable newest observation cannot justify recurring stationary
        // refreshes, nor may an older precise point stand in for its location.
        return latest
    }

    func recordScheduledRefreshCompleted(at date: Date = Date()) {
        defaults.set(date, forKey: Self.lastCompletedRefreshKey)
        retryAfter = nil
        if locationCaptureRetryAfter == nil,
           currentDayPoints(through: date).isEmpty {
            status = Self.restoredSuccessfulStatus(from: defaults) ?? .idle
        }
    }

    func recordScheduledRefreshFailed(at date: Date = Date()) {
        let candidate = date.addingTimeInterval(15 * 60)
        retryAfter = max(retryAfter ?? candidate, candidate)
    }

    func recordScheduledLocationCaptureFailed(at date: Date = Date()) {
        locationCaptureRetryIsPending = true
        let candidate = date.addingTimeInterval(15 * 60)
        locationCaptureRetryAfter = max(locationCaptureRetryAfter ?? candidate, candidate)
        recordScheduledRefreshFailed(at: date)
        status = .unavailable(
            L10n.text("未取得新位置，将在系统允许时重试")
        )
    }

    func recordScheduledLocationCaptureSucceeded(at date: Date = Date()) {
        defaults.set(date, forKey: Self.lastSuccessfulLocationCaptureKey)
        locationCaptureRetryAfter = nil
        locationCaptureRetryIsPending = false
    }

    /// A manual update finishes after writing the captured location to GPX.
    /// Complete history writes before requesting independent synchronization.
    /// Incomplete replicas request the prerequisite pull first. Neither path
    /// awaits a cloud upload, and file failures retain the durable location.
    @discardableResult
    func performManualUpdate(
        didCaptureCurrentLocation: Bool,
        captureFailureMessage: String? = nil,
        export: () async -> Bool,
        requestSync: () -> Void
    ) async -> Bool {
        guard didCaptureCurrentLocation else {
            let reason = captureFailureMessage?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            status = .unavailable(
                reason.flatMap { $0.isEmpty ? nil : $0 }
                    ?? L10n.text("未取得新位置，请稍后重试")
            )
            return false
        }
        return await updateGPXFromSavedLocations(export: export, requestSync: requestSync)
    }

    @discardableResult
    func updateGPXFromSavedLocations(requestSync: () -> Void) async -> Bool {
        await updateGPXFromSavedLocations(
            export: { await self.exportManualUpdateInBackground(includesNewCapture: false) },
            requestSync: requestSync
        )
    }

    private func updateGPXFromSavedLocations(
        export: () async -> Bool,
        requestSync: () -> Void
    ) async -> Bool {
        // A cloud replica needs its first history pull before a safe GPX
        // write. Start that preparation before waiting for the export lane;
        // otherwise manual updates can only trigger the pull after failing.
        let needsHistoryPreparation = !store.hasCompleteHistoryForGPX
        if needsHistoryPreparation { requestSync() }
        let exported = await export()
        if !needsHistoryPreparation { requestSync() }
        return exported
    }

    /// Persists the affected days before attempting a write, so a terminated
    /// process or temporarily unavailable iCloud container cannot make a new
    /// location disappear from the next GPX refresh.
    @discardableResult
    func noteLocationMutations(
        _ points: [LocationPoint],
        exportImmediately: Bool
    ) -> Bool {
        let points = points.filter(\.canBeWrittenToGPX)
        guard !points.isEmpty else { return false }
        setPendingMutationTimestamps(
            pendingMutationTimestamps.union(points.map(\.timestamp))
        )

        guard exportImmediately,
              automaticRefreshSchedule.isEnabled,
              hasFullAccess() else { return false }
        return scheduleImmediateMutationExport()
    }

    /// Coalesces bursts of Core Location callbacks, then performs all iCloud
    /// coordination, GPX parsing, and writes away from MainActor. The dirty
    /// marker above is already durable before this method returns.
    @discardableResult
    func scheduleImmediateMutationExport(
        requiringAutomaticSchedule: Bool = true,
        ignoringRetryAfter: Bool = false
    ) -> Bool {
        guard !storageModeTransitionPending else { return false }
        guard hasFullAccess(),
              !requiringAutomaticSchedule
                || automaticRefreshSchedule.isEnabled else { return false }
        if !requiringAutomaticSchedule { retainExplicitMutationExport() }
        let now = Date()
        if !ignoringRetryAfter, let retryAfter, retryAfter > now {
            return false
        }
        // A fresh explicit session may join an already queued automatic write.
        // Retain its single retry credit until that queued pass can actually run.
        immediateMutationExportIgnoresRetryAfter =
            immediateMutationExportIgnoresRetryAfter || ignoringRetryAfter
        if immediateMutationExportTask != nil {
            return true
        }

        immediateMutationExportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.immediateMutationExportTask = nil
                self.immediateMutationExportIgnoresRetryAfter = false
                #if os(iOS)
                BackgroundScheduler.shared.scheduleNext()
                #endif
            }

            do {
                try await Task.sleep(
                    nanoseconds: UInt64(
                        Self.immediateMutationExportCoalescingDelay
                            * 1_000_000_000
                    )
                )
            } catch {
                return
            }

            var needsFollowUp = true
            while needsFollowUp, !Task.isCancelled {
                // Another manual/scheduled writer may own an older snapshot.
                // Keep this request queued until it releases the shared writer.
                do {
                    while self.isExporting, !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                } catch {
                    return
                }
                guard !Task.isCancelled, !self.storageModeTransitionPending,
                      self.hasFullAccess() else { return }
                let ignoresRetryAfter = self.immediateMutationExportIgnoresRetryAfter
                self.immediateMutationExportIgnoresRetryAfter = false
                if !ignoresRetryAfter, let retryAfter = self.retryAfter, retryAfter > Date() {
                    return
                }
                let result = await self.performBackgroundExportPass(
                    now: Date(),
                    advancesSchedule: true,
                    reconcilesMissingFiles: false
                )
                // A successful explicit pass may have an older snapshot than
                // points saved while it was writing. Drain those points under
                // the same explicit request; a real failure earns no new credit.
                if ignoresRetryAfter, result.succeeded, result.needsImmediateFollowUp {
                    self.immediateMutationExportIgnoresRetryAfter = true
                }
                needsFollowUp = result.needsImmediateFollowUp
                    || self.immediateMutationExportIgnoresRetryAfter
                guard needsFollowUp else { break }
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(
                            Self.immediateMutationExportCoalescingDelay
                                * 1_000_000_000
                        )
                    )
                } catch {
                    break
                }
            }
        }
        return true
    }

    private var automaticRefreshSchedule: GPXAutomaticRefreshSchedule {
        let lowPowerRecordingEnabled = lowPowerInactivityRefreshEnabled
        return DailyGPXPlan.automaticRefreshSchedule(
            timedLocationEnabled: settings.automaticGPXExportEnabled,
            timedLocationIntervalSeconds: settings.gpxUpdateIntervalSeconds,
            lowPowerRecordingEnabled: lowPowerRecordingEnabled,
            stationaryUpdateIntervalSeconds:
                settings.lowPowerStationaryUpdateIntervalSeconds
        )
    }

    private var lowPowerInactivityRefreshEnabled: Bool {
        if let lowPowerRecordingState { return lowPowerRecordingState().isRecording }
        #if os(iOS)
        return LocationRecorder.shared.isRecording
        #else
        return false
        #endif
    }

    private var lowPowerCarryForwardStartDate: Date? {
        if let lowPowerRecordingState { return lowPowerRecordingState().startedAt }
        #if os(iOS)
        return LocationRecorder.shared.lowPowerMonitoringStartDate
        #else
        return nil
        #endif
    }

    func hasCurrentDayPoints(through date: Date = Date()) -> Bool {
        !currentDayPoints(through: date).isEmpty
    }

    func hasExportablePoints(through date: Date = Date()) -> Bool {
        if hasCurrentDayPoints(through: date) { return true }
        if pendingDays.contains(where: { day in
            !points(onDayContaining: day, through: date).isEmpty
        }) {
            return true
        }
        // Scheduling getters are read by SwiftUI and BackgroundScheduler on
        // MainActor. Never enumerate iCloud Drive here. A grouping change is
        // a durable in-memory reason to run; actual missing-file discovery is
        // performed only by the serial background file actor.
        return !reconciledConfigurationIsCurrent
            && !store.isLoadingHistory
            && !store.dayTracks.isEmpty
    }

    /// Reconciles only remote points that a complete CloudKit snapshot added
    /// to the local replica but that are absent from an already-existing GPX.
    /// A missing target file is intentionally ignored here and remains handled
    /// by `missingGPXDays`, avoiding an unnecessary rewrite of full history.
    @discardableResult
    func noteRemoteMutationsMissingFromExistingGPX(
        _ points: [LocationPoint],
        exportImmediately: Bool
    ) -> Bool {
        guard !points.isEmpty else { return false }

        let grouping = settings.gpxFileGrouping
        let calendar = Calendar.autoupdatingCurrent
        let directory: URL
        do {
            directory = try destinationDirectory().url
        } catch {
            return false
        }

        let targetFilenames = Set(points.map { point in
            DailyGPXPlan.filename(
                for: point.timestamp,
                grouping: grouping,
                calendar: calendar
            )
        })
        var inspections: [String: DailyGPXPlan.ExistingGPXFileInspection] = [:]
        for filename in targetFilenames {
            let url = directory.appendingPathComponent(filename)
            guard fileManager.fileExists(atPath: url.path) else {
                inspections[filename] = .missing
                continue
            }

            do {
                let existingPoints = try coordinatedGPXPoints(at: url)
                guard !existingPoints.isEmpty,
                      existingPoints.allSatisfy({ existingPoint in
                          DailyGPXPlan.filename(
                              for: existingPoint.timestamp,
                              grouping: grouping,
                              calendar: calendar
                          ) == filename
                      }) else {
                    inspections[filename] = .invalid
                    continue
                }
                inspections[filename] = .valid(existingPoints)
            } catch {
                inspections[filename] = .invalid
            }
        }

        let missingPoints = DailyGPXPlan.remoteMutationsMissingFromExistingGPX(
            points,
            inspectionsByFilename: inspections,
            grouping: grouping,
            calendar: calendar
        )
        guard !missingPoints.isEmpty else { return false }
        return noteLocationMutations(
            missingPoints,
            exportImmediately: exportImmediately
        )
    }

    /// Performs the potentially slow iCloud Drive coordination away from the
    /// MainActor. Cancellation stops the CloudKit transaction from advancing
    /// its change token, while the detached read may finish harmlessly in the
    /// background.
    func remoteMutationsMissingFromExistingGPXInBackground(
        _ points: [LocationPoint]
    ) async throws -> [LocationPoint] {
        guard !points.isEmpty else { return [] }
        let grouping = settings.gpxFileGrouping
        let calendar = Calendar.autoupdatingCurrent
        let storageMode = settings.locationStorageMode
        let destinationRequest = BackgroundDestinationRequest(
            usesICloud: storageMode.usesICloud,
            hasCloudDocumentsEntitlement:
                ICloudCapability.hasCloudDocumentsEntitlement,
            lastSuccessfulStorageRawValue: defaults.string(
                forKey: Self.lastSuccessfulStorageKey
            ),
            localDirectoryOverride: localDirectoryOverride
        )

        let executor = backgroundInspectionExecutor
        let cancellation = GPXFileInspectionCancellation()
        do {
            return try await backgroundInspectionLane.run(
                until: ContinuousClock.now.advanced(by: .seconds(5)), cancellation: cancellation
            ) {
                try await executor.remoteMutationsMissingFromExistingGPX(
                    points, request: destinationRequest,
                    grouping: grouping, calendar: calendar, cancellation: cancellation
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Inspection is advisory: retain all dirty points and release the
            // CloudKit lease even while Drive is unavailable.
            return points
        }
    }

    nonisolated private static func remoteMutationsMissingFromExistingGPX(
        _ points: [LocationPoint],
        directory: URL,
        grouping: GPXFileGrouping,
        calendar: Calendar,
        cancellation: GPXFileInspectionCancellation
    ) -> [LocationPoint] {
        let fileManager = FileManager.default
        let targetFilenames = Set(points.map { point in
            DailyGPXPlan.filename(
                for: point.timestamp,
                grouping: grouping,
                calendar: calendar
            )
        })
        var inspections: [String: DailyGPXPlan.ExistingGPXFileInspection] = [:]
        for filename in targetFilenames {
            if Task.isCancelled { return points }
            let url = directory.appendingPathComponent(filename)
            guard fileManager.fileExists(atPath: url.path) else {
                inspections[filename] = .missing
                continue
            }
            do {
                let existingPoints = try coordinatedGPXPointsForInspection(at: url, cancellation: cancellation)
                guard !existingPoints.isEmpty,
                      existingPoints.allSatisfy({ existingPoint in
                          DailyGPXPlan.filename(
                              for: existingPoint.timestamp,
                              grouping: grouping,
                              calendar: calendar
                          ) == filename
                      }) else {
                    inspections[filename] = .invalid
                    continue
                }
                inspections[filename] = .valid(existingPoints)
            } catch {
                inspections[filename] = .invalid
            }
        }
        return DailyGPXPlan.remoteMutationsMissingFromExistingGPX(
            points,
            inspectionsByFilename: inspections,
            grouping: grouping,
            calendar: calendar
        )
    }

    nonisolated private static func coordinatedGPXPointsForInspection(
        at url: URL,
        cancellation: GPXFileInspectionCancellation
    ) throws -> [LocationPoint] {
        try GPXImporter.points(from: coordinatedGPXDataForInspection(
            at: url, cancellation: cancellation
        ))
    }

    nonisolated private static func coordinatedGPXDataForInspection(
        at url: URL,
        cancellation: GPXFileInspectionCancellation
    ) throws -> Data {
        try Task.checkCancellation()
        let coordinator = NSFileCoordinator()
        try cancellation.install(coordinator)
        defer { cancellation.clear() }
        try Task.checkCancellation()
        var coordinationError: NSError?
        var readError: Error?
        var result: Data?
        coordinator.coordinate(
            readingItemAt: url,
            options: .withoutChanges,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                result = try Data(contentsOf: coordinatedURL)
            } catch {
                readError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw ExportError.coordinationDidNotRun }
        return result
    }

    nonisolated private static func selectedLayoutContains(
        points: [LocationPoint],
        directory: URL,
        grouping: GPXFileGrouping,
        cancellation: GPXFileInspectionCancellation,
        cachedPayloadCounts: inout [String: GPXCleanupInventory],
        legacyArchive: Bool = false,
        coordinatedReads: Bool = true,
        coordinatedURLs: [String: URL] = [:]
    ) throws -> Bool {
        var pointsByFilename: [String: [LocationPoint]] = [:]
        for point in points {
            let filename = DailyGPXPlan.filename(
                for: point.timestamp, grouping: grouping
            )
            pointsByFilename[filename, default: []].append(point)
        }

        let fileManager = FileManager.default
        for (filename, expected) in pointsByFilename {
            try cancellation.checkCancellation()
            let url: URL
            if coordinatedReads {
                url = directory.appendingPathComponent(filename)
            } else {
                guard let coordinatedURL = coordinatedURLs[filename] else {
                    throw GeneratedGPXCleanupError.fileListChanged
                }
                url = coordinatedURL
            }
            guard fileManager.fileExists(atPath: url.path) else { return false }
            // Parsing errors fail closed. Cleanup must never infer that an
            // unreadable or malformed selected-layout file is complete.
            let payloadCounts: GPXCleanupInventory
            if let cached = cachedPayloadCounts[filename] {
                payloadCounts = cached
            } else {
                let data: Data
                if coordinatedReads {
                    data = try coordinatedGPXDataForInspection(
                        at: url, cancellation: cancellation
                    )
                } else {
                    // The multi-intent accessor already holds this file's
                    // read lease. A nested coordinator would be unsafe.
                    data = try Data(contentsOf: url)
                }
                let document = try GPXImporter.document(from: data, preservingPointIdentifiers: true)
                let existing = document.points
                try cancellation.checkCancellation()
                guard document.isGeneratedArchive(named: filename),
                      existing.allSatisfy(\.canBeWrittenToGPX) else { return false }
                payloadCounts = GPXCleanupInventory(existing)
                // Old daily files often all map to one selected monthly or
                // single file. Reuse its parsed inventory but cap retained
                // memory to one target file at a time.
                cachedPayloadCounts = [filename: payloadCounts]
            }
            guard payloadCounts.missing(from: expected, legacyArchive: legacyArchive).isEmpty else { return false }
        }
        return true
    }

    /// A filename or an old reconciliation marker cannot certify the current
    /// destination. Read the actual selected-layout files on the bounded file
    /// lane before offering old-format files for cleanup.
    nonisolated static func selectedLayoutCoversHistory(
        tracks: [DayTrack],
        directory: URL,
        grouping: GPXFileGrouping,
        cancellation: GPXFileInspectionCancellation
    ) throws -> Bool {
        var cache: [String: GPXCleanupInventory] = [:]
        return try selectedLayoutContains(
            points: tracks.flatMap { $0.points.filter(\.canBeWrittenToGPX) },
            directory: directory,
            grouping: grouping,
            cancellation: cancellation,
            cachedPayloadCounts: &cache
        )
    }

    /// Add missing serialized records without proximity deduplication. The old
    /// files remain untouched, and the normal coverage/digest checks still run
    /// after conversion and again inside the eventual deletion callback.
    nonisolated static func completeCleanupLayout(
        tracks: [DayTrack],
        directory: URL,
        grouping: GPXFileGrouping,
        candidateFilenames: Set<String>,
        cancellation: GPXFileInspectionCancellation,
        validateDestination: () throws -> Void = { }
    ) throws {
        // Reuse one selected file's inventory across overlapping old exports.
        // In particular, daily -> single must not reparse the whole history
        // for every already-covered day, including on a timed-out retry.
        var cache: [String: GPXCleanupInventory] = [:]
        func copyMissingRecords(_ points: [LocationPoint], fromStore: Bool = false) throws {
            guard points.allSatisfy(\.canBeWrittenToGPX) else {
                throw GeneratedGPXCleanupError.recordsNotConvertible
            }
            let byFilename = Dictionary(grouping: points) {
                DailyGPXPlan.filename(for: $0.timestamp, grouping: grouping)
            }
            for filename in byFilename.keys.sorted() {
                try cancellation.checkCancellation()
                let expected = byFilename[filename] ?? []
                if try selectedLayoutContains(
                    points: expected, directory: directory, grouping: grouping,
                    cancellation: cancellation, cachedPayloadCounts: &cache, legacyArchive: !fromStore
                ) {
                    continue
                }
                let url = directory.appendingPathComponent(filename)
                let coordinator = NSFileCoordinator()
                try cancellation.install(coordinator)
                defer { cancellation.clear() }
                var coordinationError: NSError?
                var writeError: Error?
                coordinator.coordinate(
                    writingItemAt: url, options: coordinatedWriteOptions,
                    error: &coordinationError
                ) { coordinatedURL in
                    do {
                        try cancellation.checkCancellation()
                        try validateDestination()
                        let document = FileManager.default.fileExists(atPath: coordinatedURL.path)
                            ? try GPXImporter.document(
                                from: Data(contentsOf: coordinatedURL),
                                preservingPointIdentifiers: true
                            ) : nil
                        if let document, !document.isGeneratedArchive(named: filename) {
                            throw ExportError.unrecognizedArchive(filename)
                        }
                        let existing = document?.points ?? []
                        guard existing.allSatisfy(\.canBeWrittenToGPX) else {
                            throw GeneratedGPXCleanupError.recordsNotConvertible
                        }
                        var identifiers = Set(existing.map(\.id))
                        var merged = existing
                        var missing = GPXCleanupInventory(existing).missing(from: expected, legacyArchive: !fromStore)
                        if fromStore {
                            // A selected file may itself predate precise timestamps.
                            // Upgrade its matching record in place before adding history.
                            let slots = Dictionary(grouping: existing.indices, by: { existing[$0].id })
                            missing.removeAll { point in
                                guard let indices = slots[point.id], indices.count == 1, let i = indices.first,
                                      GPXExporter.pointPayload(merged[i]) == GPXExporter.pointPayload(
                                          point, millisecondPrecision: true
                                      ) else { return false }
                                merged[i] = point
                                return true
                            }
                        }
                        for point in missing {
                            try cancellation.checkCancellation()
                            // Different legacy payloads can share a UUID. Keep
                            // both records with distinct file identities so a
                            // later ordinary merge cannot collapse them by ID.
                            let id = identifiers.contains(point.id) ? UUID() : point.id
                            identifiers.insert(id)
                            merged.append(LocationPoint(
                                id: id, timestamp: point.timestamp,
                                latitude: point.latitude, longitude: point.longitude,
                                altitude: point.measuredAltitude,
                                horizontalAccuracy: point.measuredHorizontalAccuracy,
                                source: point.source, needsUpload: false
                            ))
                        }
                        guard merged != existing else { return }
                        let data = Data(GPXExporter.string(
                            points: merged, name: filename,
                            preservingPointIdentifiers: true
                        ).utf8)
                        try validateDestination()
                        try cancellation.checkCancellation()
                        try data.write(to: coordinatedURL, options: .atomic)
                        cache = [filename: GPXCleanupInventory(merged)]
                    } catch {
                        writeError = error
                    }
                }
                if let coordinationError { throw coordinationError }
                if let writeError { throw writeError }
            }
        }

        try copyMissingRecords(tracks.flatMap { $0.points.filter(\.canBeWrittenToGPX) }, fromStore: true)
        // Process one old file at a time. Shared records are copied only up to
        // the largest multiplicity in any source, rather than summed across
        // overlapping daily/weekly/monthly exports or repeated attempts.
        for filename in candidateFilenames.sorted() {
            try cancellation.checkCancellation()
            guard let oldGrouping = DailyGPXPlan.grouping(forGeneratedGPXFilename: filename),
                  oldGrouping != grouping else {
                throw GeneratedGPXCleanupError.fileListChanged
            }
            let data = try coordinatedGPXDataForInspection(
                at: directory.appendingPathComponent(filename), cancellation: cancellation
            )
            let points = try managedArchivePoints(from: data, named: filename, preservingPointIdentifiers: true)
            try copyMissingRecords(points)
        }
    }

    /// Each old-format file can contain a point no longer present in the
    /// database. Require its complete serialized point set in the selected
    /// layout as well. The raw-byte digest guards the later delete callback.
    /// Legacy points that cannot be represented or exactly matched leave the
    /// old file in place rather than risking loss of their only copy.
    nonisolated static func cleanupCoverageDigests(
        tracks: [DayTrack],
        directory: URL,
        grouping: GPXFileGrouping,
        candidateFilenames: Set<String>,
        cancellation: GPXFileInspectionCancellation
    ) throws -> [String: Data]? {
        var cache: [String: GPXCleanupInventory] = [:]
        guard try selectedLayoutContains(
            points: tracks.flatMap { $0.points.filter(\.canBeWrittenToGPX) },
            directory: directory,
            grouping: grouping,
            cancellation: cancellation,
            cachedPayloadCounts: &cache
        ) else { return nil }

        let fileManager = FileManager.default
        var digests: [String: Data] = [:]
        for filename in candidateFilenames.sorted() {
            try cancellation.checkCancellation()
            guard let candidateGrouping = DailyGPXPlan.grouping(forGeneratedGPXFilename: filename),
                  candidateGrouping != grouping else { return nil }
            let url = directory.appendingPathComponent(filename)
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            let data = try coordinatedGPXDataForInspection(at: url, cancellation: cancellation)
            let oldPoints = try managedArchivePoints(from: data, named: filename)
            // `currentLayoutFileContains` ignores non-exportable points. An
            // old coarse fix still has value if this is its only copy.
            guard oldPoints.allSatisfy(\.canBeWrittenToGPX),
                  try selectedLayoutContains(
                      points: oldPoints, directory: directory,
                      grouping: grouping, cancellation: cancellation,
                      cachedPayloadCounts: &cache, legacyArchive: true
                  ) else { return nil }
            digests[filename] = Data(SHA256.hash(data: data))
        }
        return digests
    }

    /// A manual capture may finish while another export, merge or storage
    /// transition owns the shared state. Wait for a safe snapshot instead of
    /// silently discarding the user's newly persisted observation.
    @discardableResult
    func exportManualUpdateInBackground(
        now: Date = Date(),
        availabilityTimeout: TimeInterval = 10,
        includesNewCapture: Bool = true
    ) async -> Bool {
        let accountScope = store.activeCloudAccountScope
        let storageMode = store.storageMode
        let configuredStorageMode = settings.locationStorageMode
        let capturedPointID = includesNewCapture ? store.latestPoint(notAfter: now)?.id : nil
        func contextIsCurrent() -> Bool {
            store.storageMode == storageMode
                && settings.locationStorageMode == configuredStorageMode
                && (accountScope == nil || store.activeCloudAccountScope == accountScope)
        }
        func contextChanged() -> Bool {
            status = .unavailable(L10n.text("地点账户或保存方式已变化，请重新手动更新 GPX。"))
            return false
        }
        func exportUnavailable(_ reason: String) -> Bool {
            status = .unavailable(includesNewCapture ? L10n.format("当前位置已保存。%@", reason) : reason)
            return false
        }
        let timeout = availabilityTimeout.isFinite
            ? min(max(0, availabilityTimeout), 10) : 10
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        do {
            try Task.checkCancellation()
            while let reason = manualExportUnavailableReason {
                guard contextIsCurrent() else { return contextChanged() }
                guard ContinuousClock.now < deadline else {
                    return exportUnavailable(reason)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            guard contextIsCurrent(),
                  capturedPointID.map({ id in store.points.contains { $0.id == id } }) ?? true else {
                return contextChanged()
            }
            let succeeded = await exportPendingDatesAndCurrentDayInBackground(
                now: now, reportsUnchangedSavedLocations: !includesNewCapture
            )
            if !succeeded, case .unavailable = status {
                return false
            }
            if !succeeded {
                let reason = !includesNewCapture && !hasSavedGPXPoint(through: now)
                    ? L10n.text("暂无可导出的地点")
                    : L10n.text("GPX 尚未更新，请稍后重试。")
                return exportUnavailable(reason)
            }
            return succeeded
        } catch {
            return exportUnavailable(L10n.text("GPX 更新已取消。"))
        }
    }

    private func hasSavedGPXPoint(through date: Date) -> Bool {
        store.points.contains { $0.timestamp <= date && $0.canBeWrittenToGPX }
    }

    private var manualExportUnavailableReason: String? {
        if storageModeTransitionPending {
            return L10n.text("正在切换地点保存方式，请稍后重试。")
        }
        if store.isRemoteMergeInProgress {
            return L10n.text("正在合并地点记录，请稍后重试。")
        }
        if !store.hasCompleteHistoryForGPX {
            return settings.locationStorageMode.usesICloud
                ? L10n.text("iCloud 历史地点尚未下载完成，请稍后重试。")
                : L10n.text("地点记录尚未载入完成，请稍后重试。")
        }
        if isExporting || backgroundWriteLane.isBusy {
            return L10n.text("GPX 文件仍被占用，请稍后重试。")
        }
        return nil
    }

    /// Background equivalent of the scheduled GPX flush. Callers can start a
    /// CloudKit refresh before awaiting this method: file enumeration, parsing,
    /// coordination, and writing all execute on the serial file actor.
    @discardableResult
    func exportPendingDatesAndCurrentDayInBackground(
        now: Date = Date(),
        advancesSchedule: Bool = true,
        reportsUnchangedSavedLocations: Bool = false
    ) async -> Bool {
        let result = await performBackgroundExportPass(
            now: now,
            advancesSchedule: advancesSchedule,
            reconcilesMissingFiles: true,
            reportsUnchangedSavedLocations: reportsUnchangedSavedLocations
        )
        if result.needsImmediateFollowUp {
            _ = scheduleImmediateMutationExport()
        }
        return result.succeeded
    }

    private func performBackgroundExportPass(
        now: Date,
        advancesSchedule: Bool,
        reconcilesMissingFiles: Bool,
        reportsUnchangedSavedLocations: Bool = false
    ) async -> BackgroundExportPassResult {
        guard !isExporting, !storageModeTransitionPending else {
            return BackgroundExportPassResult(
                attempted: false,
                succeeded: false,
                needsImmediateFollowUp: false
            )
        }

        // The cloud-only replica has no complete on-disk point set until its
        // first full pull finishes. Also keep a detached SQLite merge from
        // publishing a journal row before its in-memory point snapshot.
        guard store.hasCompleteHistoryForGPX,
              !store.isRemoteMergeInProgress else {
            return BackgroundExportPassResult(
                attempted: false,
                succeeded: false,
                needsImmediateFollowUp: false
            )
        }
        let pendingJournal: (scope: String, entries: [PendingGPXMutation])?
        do {
            pendingJournal = try restorePendingGPXJournal(now: now)
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return BackgroundExportPassResult(
                attempted: false,
                succeeded: false,
                needsImmediateFollowUp: false
            )
        }

        isExporting = true
        let previousSuccessfulStatus = Self.restoredSuccessfulStatus(
            from: defaults
        )
        let cancellation = GPXFileInspectionCancellation()
        activeBackgroundWriteCancellation = cancellation
        let historyGeneration = store.locationCaptureHistoryGeneration
        activeBackgroundWriteHistoryGeneration = historyGeneration
        status = .exporting
        defer {
            cancellation.cancel()
            if activeBackgroundWriteCancellation === cancellation {
                activeBackgroundWriteCancellation = nil
                activeBackgroundWriteHistoryGeneration = nil
            }
            isExporting = false
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        let executor = backgroundFileExecutor

        do {
            let grouping = settings.gpxFileGrouping
            let storageMode = settings.locationStorageMode
            let timeZoneIdentifier = Calendar.autoupdatingCurrent
                .timeZone.identifier
            let destinationRequest = BackgroundDestinationRequest(
                usesICloud: storageMode.usesICloud,
                hasCloudDocumentsEntitlement:
                    ICloudCapability.hasCloudDocumentsEntitlement,
                lastSuccessfulStorageRawValue: defaults.string(
                    forKey: Self.lastSuccessfulStorageKey
                ),
                localDirectoryOverride: localDirectoryOverride
            )
            let destinationDirectory = try await backgroundWriteLane.run(until: deadline, cancellation: cancellation) {
                try await executor.resolveAndPrepareDestination(for: destinationRequest)
            }
            let directoryURL = destinationDirectory.url.standardizedFileURL
            let tracks = store.dayTracks
            let currentFilenameByID = Dictionary(
                uniqueKeysWithValues: store.points
                    .filter { $0.canBeWrittenToGPX && $0.timestamp <= now }
                    .map { point in
                        (point.id, DailyGPXPlan.filename(
                            for: point.timestamp,
                            grouping: grouping
                        ))
                    }
            )
            let historyIsLoading = store.isLoadingHistory
            let target = reconciliationTarget(
                for: destinationDirectory,
                grouping: grouping,
                storageMode: storageMode
            )
            let targetChanged = reconciledTarget != target

            var reconciliationDays: Set<Date> = []
            if reconcilesMissingFiles {
                if targetChanged {
                    reconciliationDays = Set(tracks.compactMap { track in
                        track.points.contains(where: { $0.canBeWrittenToGPX && $0.timestamp <= now })
                            ? track.day : nil
                    })
                } else if !historyIsLoading, !tracks.isEmpty {
                    reconciliationDays = try await backgroundWriteLane.run(until: deadline, cancellation: cancellation) {
                        try await executor.missingGPXDays(tracks: tracks, directory: directoryURL, grouping: grouping)
                    }
                }
            }
            try Task.checkCancellation()

            guard backgroundConfigurationMatches(
                grouping: grouping,
                storageMode: storageMode,
                timeZoneIdentifier: timeZoneIdentifier,
                destinationValidation: .matches
            ), target.accountScope == store.activeCloudAccountScope,
               historyGeneration == store.locationCaptureHistoryGeneration else {
                status = previousSuccessfulStatus ?? .idle
                return BackgroundExportPassResult(
                    attempted: false,
                    succeeded: false,
                    needsImmediateFollowUp: hasPendingMutations(through: now)
                )
            }

            if !reconciliationDays.isEmpty {
                let reconciliationTimestamps = tracks
                    .filter { reconciliationDays.contains($0.day) }
                    .flatMap { $0.points.filter { $0.canBeWrittenToGPX && $0.timestamp <= now }.map(\.timestamp) }
                if !reconciliationTimestamps.isEmpty {
                    setPendingMutationTimestamps(
                        pendingMutationTimestamps.union(reconciliationTimestamps)
                    )
                }
            } else if reconcilesMissingFiles,
                      targetChanged,
                      !historyIsLoading {
                recordReconciledTarget(target)
            }

            var days = pendingDays(through: now)
            if reconcilesMissingFiles, hasCurrentDayPoints(through: now) {
                days.insert(Calendar.autoupdatingCurrent.startOfDay(for: now))
            }
            let currentPointByID = Dictionary(
                uniqueKeysWithValues: store.points.map { ($0.id, $0) }
            )
            for entry in pendingJournal?.entries ?? [] {
                if let id = entry.supersededID,
                   let current = currentPointByID[id],
                   current.timestamp <= now {
                    days.insert(Calendar.autoupdatingCurrent.startOfDay(
                        for: current.timestamp
                    ))
                }
            }

            // If an incremental pass targets a weekly, monthly, or single-file
            // archive that was removed from disk, expand that target bucket to
            // all due historical days so the recreated archive is complete
            // instead of containing only today's incremental points.
            if !reconcilesMissingFiles,
               grouping != .daily,
               !historyIsLoading,
               !days.isEmpty,
               !tracks.isEmpty {
                let targetFilenames = Set(days.map {
                    DailyGPXPlan.filename(for: $0, grouping: grouping)
                })
                let bucketTracks = tracks.filter { track in
                    targetFilenames.contains(
                        DailyGPXPlan.filename(for: track.day, grouping: grouping)
                    )
                }
                if !bucketTracks.isEmpty {
                    let missingBucketDays = try await backgroundWriteLane.run(
                        until: deadline,
                        cancellation: cancellation
                    ) {
                        try await executor.missingGPXDays(
                            tracks: bucketTracks,
                            directory: directoryURL,
                            grouping: grouping
                        )
                    }
                    try Task.checkCancellation()
                    guard backgroundConfigurationMatches(
                        grouping: grouping,
                        storageMode: storageMode,
                        timeZoneIdentifier: timeZoneIdentifier,
                        destinationValidation: .matches
                    ), target.accountScope == store.activeCloudAccountScope,
                       historyGeneration == store.locationCaptureHistoryGeneration else {
                        status = previousSuccessfulStatus ?? .idle
                        return BackgroundExportPassResult(
                            attempted: false,
                            succeeded: false,
                            needsImmediateFollowUp: hasPendingMutations(through: now)
                        )
                    }
                    let todayStart = Calendar.autoupdatingCurrent.startOfDay(for: now)
                    for missingDay in missingBucketDays
                    where Calendar.autoupdatingCurrent.startOfDay(for: missingDay) <= todayStart {
                        days.insert(missingDay)
                    }
                }
            }

            let duePendingDays = pendingDays(through: now)
            let journalEntriesByFilename = Dictionary(
                grouping: pendingJournal?.entries ?? []
            ) { entry in
                DailyGPXPlan.filename(for: entry.timestamp, grouping: grouping)
            }
            let daysByFilename = Dictionary(grouping: days) { day in
                DailyGPXPlan.filename(for: day, grouping: grouping)
            }
            let jobs = daysByFilename.keys.sorted().compactMap { filename
                -> BackgroundExportJob? in
                let coveredDays = Set(daysByFilename[filename] ?? [])
                guard let day = coveredDays.max() else { return nil }
                let points = coveredDays.sorted().flatMap {
                    self.points(onDayContaining: $0, through: now)
                }
                guard !points.isEmpty
                    || !coveredDays.isDisjoint(with: duePendingDays) else {
                    return nil
                }
                let url = directoryURL.appendingPathComponent(filename)
                let supersededPoints = Self.uniqueSupersededPoints(
                    (journalEntriesByFilename[filename] ?? [])
                        .compactMap(GPXSupersededPoint.init(entry:))
                )
                return BackgroundExportJob(
                    day: day,
                    coveredDays: coveredDays,
                    points: points,
                    cutoffDate: cutoffDate(
                        forDayContaining: day,
                        relativeTo: now
                    ),
                    name: url.deletingPathExtension().lastPathComponent,
                    url: url,
                    storage: destinationDirectory.storage,
                    grouping: grouping,
                    currentFilenameByID: currentFilenameByID,
                    supersededPoints: supersededPoints
                )
            }

            guard !jobs.isEmpty else {
                // The scan already confirmed that every expected archive
                // exists. A history with only previous days can have no job.
                let upToDate = reportsUnchangedSavedLocations && !historyIsLoading
                    && hasSavedGPXPoint(through: now)
                status = upToDate ? .upToDate : previousSuccessfulStatus ?? .idle
                return BackgroundExportPassResult(
                    attempted: false,
                    succeeded: upToDate,
                    needsImmediateFollowUp: false
                )
            }

            let snapshot = BackgroundExportSnapshot(
                mutationRevision: pendingMutationRevision,
                grouping: grouping,
                storageMode: storageMode,
                timeZoneIdentifier: timeZoneIdentifier,
                reconciliationTarget: target,
                historyWasLoading: historyIsLoading,
                historyGeneration: historyGeneration,
                now: now,
                advancesSchedule: advancesSchedule,
                jobs: jobs,
                journalScope: pendingJournal?.scope,
                journalEntries: pendingJournal?.entries ?? []
            )
            let outcome = try await backgroundWriteLane.run(until: deadline, cancellation: cancellation) {
                await executor.export(jobs, cancellation: cancellation)
            }
            let destinationValidation: BackgroundDestinationValidation
            if backgroundConfigurationSettingsMatch(
                grouping: grouping,
                storageMode: storageMode,
                timeZoneIdentifier: timeZoneIdentifier
            ) {
                destinationValidation = try await backgroundWriteLane.run(until: deadline, cancellation: cancellation) {
                    await executor.validateDestination(destinationDirectory, request: destinationRequest)
                }
            } else {
                destinationValidation = .changed
            }
            let result = applyBackgroundExportOutcome(
                outcome,
                snapshot: snapshot,
                previousSuccessfulStatus: previousSuccessfulStatus,
                destinationValidation: destinationValidation
            )
            if reportsUnchangedSavedLocations && result.succeeded && !result.needsImmediateFollowUp
                && outcome.successes.allSatisfy({ $0.result.writtenAt == nil }) {
                status = .upToDate
            }
            return result
        } catch is CancellationError {
            status = previousSuccessfulStatus ?? .idle
            return BackgroundExportPassResult(
                attempted: false,
                succeeded: false,
                needsImmediateFollowUp: false
            )
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return BackgroundExportPassResult(
                attempted: false,
                succeeded: false,
                needsImmediateFollowUp: false
            )
        }
    }

    private func applyBackgroundExportOutcome(
        _ outcome: BackgroundExportOutcome,
        snapshot: BackgroundExportSnapshot,
        previousSuccessfulStatus: Status?,
        destinationValidation: BackgroundDestinationValidation
    ) -> BackgroundExportPassResult {
        let configurationMatches = backgroundConfigurationMatches(
            snapshot,
            destinationValidation: destinationValidation
        )
        let mayClearPendingMutations = Self
            .backgroundExportMayClearPendingMutations(
                snapshotRevision: snapshot.mutationRevision,
                currentRevision: pendingMutationRevision,
                configurationMatches: configurationMatches
            )

        if configurationMatches {
            for success in outcome.successes {
                lastExportURL = success.job.url
            }
            if let latestWrite = outcome.successes
                .compactMap({ success -> BackgroundExportSuccess? in
                    success.result.writtenAt == nil ? nil : success
                })
                .max(by: {
                    ($0.result.writtenAt ?? .distantPast)
                        < ($1.result.writtenAt ?? .distantPast)
                }), let writtenAt = latestWrite.result.writtenAt {
                defaults.set(
                    writtenAt,
                    forKey: Self.lastSuccessfulFileWriteKey
                )
                defaults.set(
                    latestWrite.job.storage.rawValue,
                    forKey: Self.lastSuccessfulStorageKey
                )
                defaults.set(
                    latestWrite.result.pointCount,
                    forKey: Self.lastSuccessfulPointCountKey
                )
                status = .success(
                    date: writtenAt,
                    pointCount: latestWrite.result.pointCount,
                    storage: latestWrite.job.storage
                )
            } else {
                status = previousSuccessfulStatus ?? .idle
            }

            if mayClearPendingMutations {
                let calendar = Calendar.autoupdatingCurrent
                let successfulDays = Set(outcome.successes
                    .flatMap { $0.job.coveredDays })
                let successfulDayStarts = Set(successfulDays.map {
                    calendar.startOfDay(for: $0)
                })
                if let journalScope = snapshot.journalScope {
                    let sequences = Set(snapshot.journalEntries
                        .filter { entry in
                            successfulDayStarts.contains(
                                calendar.startOfDay(for: entry.timestamp)
                            )
                        }.map(\.sequence))
                    do {
                        try store.acknowledgeGPXMutationJournal(
                            scope: journalScope,
                            sequences: sequences
                        )
                    } catch {
                        recordScheduledRefreshFailed(at: snapshot.now)
                        status = .unavailable(
                            L10n.format("GPX 更新失败：%@", error.localizedDescription)
                        )
                        return BackgroundExportPassResult(
                            attempted: true,
                            succeeded: false,
                            needsImmediateFollowUp: false
                        )
                    }
                }
                clearPendingMutations(onDaysContaining: successfulDays)
                do {
                    // A SQLite mutation may have committed while the file
                    // actor was writing, before its MainActor notification.
                    // Restore journal rows newer than this pass's high-water
                    // mark so they trigger the immediate follow-up worker.
                    _ = try restorePendingGPXJournal()
                } catch {
                    recordScheduledRefreshFailed(at: snapshot.now)
                    status = .unavailable(
                        L10n.format("GPX 更新失败：%@", error.localizedDescription)
                    )
                    return BackgroundExportPassResult(
                        attempted: true,
                        succeeded: false,
                        needsImmediateFollowUp: false
                    )
                }
                if snapshot.advancesSchedule,
                   successfulDays.contains(where: {
                       Calendar.autoupdatingCurrent.isDate(
                           $0,
                           inSameDayAs: snapshot.now
                       )
                   }) {
                    defaults.set(
                        snapshot.now,
                        forKey: Self.lastSuccessfulUpdateKey
                    )
                    defaults.set(
                        snapshot.now,
                        forKey: Self.lastCompletedRefreshKey
                    )
                }
            }
        } else {
            status = previousSuccessfulStatus ?? .idle
        }

        if let failure = outcome.failures.first {
            recordScheduledRefreshFailed(at: snapshot.now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", failure.message)
            )
        } else if case .unavailable(let message) = destinationValidation {
            // A transient container/account lookup failure is not a
            // configuration change. Keep every dirty marker, apply the normal
            // GPX retry delay, and stop the 150 ms coalescing loop.
            recordScheduledRefreshFailed(at: snapshot.now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", message)
            )
        } else if configurationMatches,
                  mayClearPendingMutations,
                  !hasPendingMutations(through: snapshot.now) {
            retryAfter = nil
            finishExplicitMutationExportIfComplete()
            if !snapshot.historyWasLoading, !store.isLoadingHistory {
                recordReconciledTarget(snapshot.reconciliationTarget)
            }
        }

        let allWritesSucceeded = !outcome.successes.isEmpty
            && outcome.failures.isEmpty
            && configurationMatches
        return BackgroundExportPassResult(
            attempted: !outcome.successes.isEmpty || !outcome.failures.isEmpty,
            succeeded: allWritesSucceeded,
            needsImmediateFollowUp: Self
                .backgroundExportNeedsImmediateFollowUp(
                    hadWriteFailure: !outcome.failures.isEmpty,
                    destinationUnavailable:
                        destinationValidation.isUnavailable,
                    mayClearPendingMutations: mayClearPendingMutations,
                    hasPendingMutations:
                        hasPendingMutations(through: snapshot.now)
                )
        )
    }

    private func backgroundConfigurationMatches(
        _ snapshot: BackgroundExportSnapshot,
        destinationValidation: BackgroundDestinationValidation
    ) -> Bool {
        backgroundConfigurationMatches(
            grouping: snapshot.grouping,
            storageMode: snapshot.storageMode,
            timeZoneIdentifier: snapshot.timeZoneIdentifier,
            destinationValidation: destinationValidation
        ) && snapshot.reconciliationTarget.accountScope == store.activeCloudAccountScope
            && snapshot.historyGeneration == store.locationCaptureHistoryGeneration
    }

    private func backgroundConfigurationSettingsMatch(
        grouping: GPXFileGrouping,
        storageMode: LocationStorageMode,
        timeZoneIdentifier: String
    ) -> Bool {
        settings.gpxFileGrouping == grouping
            && settings.locationStorageMode == storageMode
            && Calendar.autoupdatingCurrent.timeZone.identifier
                == timeZoneIdentifier
    }

    private func backgroundConfigurationMatches(
        grouping: GPXFileGrouping,
        storageMode: LocationStorageMode,
        timeZoneIdentifier: String,
        destinationValidation: BackgroundDestinationValidation
    ) -> Bool {
        guard backgroundConfigurationSettingsMatch(
            grouping: grouping,
            storageMode: storageMode,
            timeZoneIdentifier: timeZoneIdentifier
        ) else { return false }
        // URL, storage, and the opaque iCloud identity were re-read on the
        // serial file actor. Any account/container transition fails closed so
        // this pass cannot clear the durable dirty marker.
        if case .matches = destinationValidation { return true }
        return false
    }

    /// Flushes delayed visit days as well as today. CLVisit may report an
    /// arrival after midnight, so exporting only `today` would permanently
    /// omit the previous day's arrival from its GPX file.
    @discardableResult
    func exportPendingDatesAndCurrentDay(
        now: Date = Date(),
        advancesSchedule: Bool = true
    ) -> Bool {
        guard !storageModeTransitionPending,
              !isExporting, !backgroundWriteLane.isBusy else { return false }
        guard store.hasCompleteHistoryForGPX,
              !store.isRemoteMergeInProgress else { return false }
        do {
            _ = try restorePendingGPXJournal(now: now)
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return false
        }
        var days = pendingDays(through: now)
        let target: GPXReconciliationTarget
        do {
            let destination = try destinationDirectory()
            target = reconciliationTarget(
                for: destination,
                grouping: settings.gpxFileGrouping,
                storageMode: settings.locationStorageMode
            )
            let targetChanged = reconciledTarget != target
            let reconciliationDays = targetChanged
                ? Set(store.dayTracks.compactMap { track in
                    track.points.contains(where: { $0.canBeWrittenToGPX && $0.timestamp <= now })
                        ? track.day : nil
                })
                : try missingGPXDays(in: destination.url)
            if !reconciliationDays.isEmpty {
                let reconciliationTimestamps = reconciliationDays.flatMap { day in
                    store.points(on: day)
                        .filter { $0.canBeWrittenToGPX && $0.timestamp <= now }
                        .map(\.timestamp)
                }
                if !reconciliationTimestamps.isEmpty {
                    setPendingMutationTimestamps(
                        pendingMutationTimestamps.union(reconciliationTimestamps)
                    )
                }
                let todayStart = Calendar.autoupdatingCurrent.startOfDay(for: now)
                days.formUnion(reconciliationDays.filter {
                    Calendar.autoupdatingCurrent.startOfDay(for: $0) <= todayStart
                })
            } else if targetChanged, !store.isLoadingHistory {
                recordReconciledTarget(target)
            }
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return false
        }
        if hasCurrentDayPoints(through: now) {
            days.insert(Calendar.autoupdatingCurrent.startOfDay(for: now))
        }
        let succeeded = exportDays(
            days,
            now: now,
            advancesSchedule: advancesSchedule
        )
        if succeeded, !hasPendingMutations(through: now),
           !store.isLoadingHistory {
            recordReconciledTarget(target)
        }
        return succeeded
    }

    /// Rebuilds any missing file in the currently selected daily, weekly,
    /// monthly, or continuous layout. Existing files are merged and are never
    /// deleted, so changing the layout is a reversible conversion.
    @discardableResult
    func reconcileGPXFiles(now: Date = Date()) -> Bool {
        guard hasFullAccess(),
              !store.isLoadingHistory else { return false }
        return exportPendingDatesAndCurrentDay(
            now: now,
            advancesSchedule: false
        )
    }

    /// Finishes the selected layout before presenting any deletion choices.
    /// The returned names are app-generated files from other layouts only.
    func prepareUnusedGeneratedGPXFiles(now: Date = Date()) async throws -> CleanupPlan? {
        guard !storageModeTransitionPending,
              !isExporting, !backgroundWriteLane.isBusy else { throw GPXFileWaitError.busy }
        guard hasFullAccess() else {
            throw GeneratedGPXCleanupError.fullAccessRequired
        }
        guard !store.isLoadingHistory else {
            throw GeneratedGPXCleanupError.historyStillLoading
        }

        let configuration = cleanupConfiguration
        let initial = try await inspectCleanupCandidates(configuration: configuration)
        guard !storageModeTransitionPending else { throw GPXFileWaitError.busy }
        let initialCandidates = initial.filenames
        guard !initialCandidates.isEmpty else { return nil }
        guard !store.dayTracks.isEmpty else {
            throw GeneratedGPXCleanupError.noLocationsForRegeneration
        }

        let expectedTarget = reconciliationTarget(
            for: initial.destination,
            grouping: configuration.grouping,
            storageMode: configuration.storageMode
        )
        if reconciledTarget != expectedTarget || hasPendingMutations(through: now) {
            let succeeded = await exportPendingDatesAndCurrentDayInBackground(now: now, advancesSchedule: false)
            if !succeeded, case let .unavailable(reason) = status {
                throw GeneratedGPXCleanupError.exportFailed(reason)
            }
        }

        guard reconciledTarget == expectedTarget else {
            throw GeneratedGPXCleanupError.selectedLayoutNotReady
        }
        guard !storageModeTransitionPending else { throw GPXFileWaitError.busy }
        guard configuration == cleanupConfiguration else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        guard hasFullAccess() else {
            throw GeneratedGPXCleanupError.fullAccessRequired
        }
        guard !store.isLoadingHistory else {
            throw GeneratedGPXCleanupError.historyStillLoading
        }
        let verifiedTracks = store.dayTracks
        let cancellation = GPXFileInspectionCancellation()
        activeBackgroundWriteCancellation = cancellation
        isExporting = true
        let settingsChanges = settings.objectWillChange.sink { cancellation.cancel() }
        let historyChanges = store.objectWillChange.sink { cancellation.cancel() }
        let purchaseChanges = PurchaseManager.shared.objectWillChange.sink { cancellation.cancel() }
        defer {
            settingsChanges.cancel(); historyChanges.cancel(); purchaseChanges.cancel()
            cancellation.cancel()
            if activeBackgroundWriteCancellation === cancellation {
                activeBackgroundWriteCancellation = nil
            }
            isExporting = false
        }
        let executor = backgroundFileExecutor
        let request = cleanupDestinationRequest
        let candidateDigests = try await backgroundWriteLane.run(
            until: .now.advanced(by: .seconds(30)),
            cancellation: cancellation
        ) {
            try await executor.verifyCleanupCoverage(
                tracks: verifiedTracks,
                destination: initial.destination,
                request: request,
                grouping: configuration.grouping,
                candidateFilenames: initialCandidates,
                cancellation: cancellation
            )
        }
        guard let candidateDigests,
              candidateDigests.count == initialCandidates.count,
              configuration == cleanupConfiguration,
              verifiedTracks == store.dayTracks,
              reconciledTarget == expectedTarget else {
            throw GeneratedGPXCleanupError.selectedLayoutNotReady
        }
        return CleanupPlan(
            configuration: configuration,
            destination: initial.destination,
            candidateDigests: candidateDigests
        )
    }

    private func inspectCleanupCandidates(configuration: CleanupConfiguration) async throws
        -> (destination: BackgroundDestination, filenames: Set<String>) {
        let cancellation = GPXFileInspectionCancellation()
        defer { cancellation.cancel() }
        let request = cleanupDestinationRequest
        let executor = backgroundFileExecutor
        let grouping = configuration.grouping
        let (destination, filenames) = try await backgroundWriteLane.run(
            until: .now.advanced(by: .seconds(30)), cancellation: cancellation
        ) {
            let destination = try await executor.resolveAndPrepareDestination(for: request)
            try cancellation.checkCancellation()
            let filenames = try FileManager.default.contentsOfDirectory(
                at: destination.url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ).map(\.lastPathComponent)
            let possible = DailyGPXPlan.unusedGeneratedGPXFilenames(in: filenames, keeping: grouping)
            var owned = Set<String>()
            for filename in possible {
                try cancellation.checkCancellation()
                let data = try Self.coordinatedGPXDataForInspection(
                    at: destination.url.appendingPathComponent(filename), cancellation: cancellation)
                if try GPXImporter.isCleanupCandidate(from: data, named: filename) {
                    owned.insert(filename)
                }
            }
            return (destination, owned)
        }
        guard configuration == cleanupConfiguration else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        return (destination, filenames)
    }

    /// Deletes only the exact app-generated filenames that were shown in the
    /// confirmation dialog. Every name and the selected layout are rechecked
    /// immediately before deletion so a stale UI cannot broaden the scope.
    func deleteUnusedGeneratedGPXFiles(_ confirmed: CleanupPlan) async throws -> Int {
        guard confirmed.configuration == cleanupConfiguration else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        let current = try await prepareUnusedGeneratedGPXFiles()
        guard !storageModeTransitionPending else { throw GPXFileWaitError.busy }
        guard let current,
              current.configuration == confirmed.configuration,
              current.destination == confirmed.destination,
              confirmed.candidateDigests.allSatisfy({ filename, digest in
                  current.candidateDigests[filename] == digest
              }) else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        let cancellation = GPXFileInspectionCancellation()
        activeBackgroundWriteCancellation = cancellation
        let request = cleanupDestinationRequest
        let destination = confirmed.destination
        let configuration = confirmed.configuration
        isExporting = true
        // Cancel synchronously before published configuration/account/history
        // changes, rather than polling after a change has already happened.
        // The worker also rechecks Drive identity inside each delete callback.
        let settingsChanges = settings.objectWillChange.sink { cancellation.cancel() }
        let historyChanges = store.objectWillChange.sink { cancellation.cancel() }
        let purchaseChanges = PurchaseManager.shared.objectWillChange.sink { cancellation.cancel() }
        defer {
            settingsChanges.cancel(); historyChanges.cancel(); purchaseChanges.cancel()
            cancellation.cancel()
            if activeBackgroundWriteCancellation === cancellation {
                activeBackgroundWriteCancellation = nil
            }
            isExporting = false
        }
        let directory = destination.url.standardizedFileURL
        return try await backgroundWriteLane.run(
            until: .now.advanced(by: .seconds(30)), cancellation: cancellation
        ) {
            var deletedCount = 0
            for filename in confirmed.filenames {
                try cancellation.checkCancellation()
                guard let fileGrouping = DailyGPXPlan.grouping(forGeneratedGPXFilename: filename),
                      fileGrouping != configuration.grouping else {
                    throw GeneratedGPXCleanupError.fileListChanged
                }
                let url = directory.appendingPathComponent(filename).standardizedFileURL
                guard url.deletingLastPathComponent() == directory else {
                    throw GeneratedGPXCleanupError.fileListChanged
                }
                guard let expectedDigest = confirmed.candidateDigests[filename] else {
                    throw GeneratedGPXCleanupError.fileListChanged
                }
                if try await Self.coordinatedDeleteCoveredCandidate(
                    at: url,
                    expectedDigest: expectedDigest,
                    directory: directory,
                    grouping: configuration.grouping,
                    cancellation: cancellation,
                    validateDestination: {
                        let live = try Self.backgroundDestinationDirectory(
                            for: request, preparesDirectory: false
                        )
                        guard live == destination else {
                            throw GeneratedGPXCleanupError.fileListChanged
                        }
                    }
                ) { deletedCount += 1 }
            }
            return deletedCount
        }
    }

    @discardableResult
    func exportCurrentDay(now: Date = Date()) -> Bool {
        guard hasCurrentDayPoints(through: now) else {
            status = .unavailable(L10n.text("今天暂无地点，无法生成 GPX"))
            return false
        }
        let day = Calendar.autoupdatingCurrent.startOfDay(for: now)
        return exportDays([day], now: now)
    }

    private func currentDayPoints(through date: Date) -> [LocationPoint] {
        // TrackStore keeps a per-day index, so GPX refresh cost depends only
        // on today's points instead of the user's complete multi-year history.
        store.points(on: date).filter {
            $0.timestamp <= date && $0.canBeWrittenToGPX
        }
    }

    private var lastSuccessfulUpdateDate: Date? {
        defaults.object(forKey: Self.lastSuccessfulUpdateKey) as? Date
    }

    private var lastCompletedRefreshDate: Date? {
        defaults.object(forKey: Self.lastCompletedRefreshKey) as? Date
    }

    private var retryAfter: Date? {
        get { defaults.object(forKey: Self.retryAfterKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.retryAfterKey)
            } else {
                defaults.removeObject(forKey: Self.retryAfterKey)
            }
        }
    }

    private var locationCaptureRetryAfter: Date? {
        get { defaults.object(forKey: Self.locationCaptureRetryAfterKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.locationCaptureRetryAfterKey)
            } else {
                defaults.removeObject(forKey: Self.locationCaptureRetryAfterKey)
            }
        }
    }

    private var locationCaptureRetryIsPending: Bool {
        get { defaults.bool(forKey: Self.locationCaptureRetryPendingKey) }
        set { defaults.set(newValue, forKey: Self.locationCaptureRetryPendingKey) }
    }

    private var pendingMutationTimestamps: Set<Date> {
        let values = defaults.array(forKey: Self.pendingMutationTimestampsKey) ?? []
        let dates: Set<Date> = Set(values.compactMap { value in
            guard let number = value as? NSNumber,
                  number.doubleValue.isFinite else { return nil }
            return Date(timeIntervalSince1970: number.doubleValue)
        })
        return DailyGPXPlan.compactedMutationTimestamps(dates)
    }

    private var pendingDays: Set<Date> {
        pendingDays(through: Date())
    }

    private func hasPendingMutations(through now: Date) -> Bool {
        pendingMutationTimestamps.contains { $0 <= now }
    }

    private func pendingDays(through now: Date) -> Set<Date> {
        DailyGPXPlan.pendingDays(
            forMutationTimestamps: Set(
                pendingMutationTimestamps.filter { $0 <= now }
            )
        )
    }

    private func setPendingMutationTimestamps(_ dates: Set<Date>) {
        // Increment for every mutation notification, even when compaction leaves
        // the persisted marker bytes unchanged. This prevents an older writer
        // from clearing a newer point in the same 30-minute bucket.
        pendingMutationRevision &+= 1
        // Preserve actual point times rather than an absolute "midnight". A
        // midnight captured in Shanghai can belong to the previous day after
        // a flight to Los Angeles, while the point itself still belongs to the
        // correct new local day. Two extrema per absolute 30-minute bucket
        // keep this marker set bounded even during continuous recording and
        // preserve both sides if a future time-zone boundary splits a bucket.
        let compacted = DailyGPXPlan.compactedMutationTimestamps(dates)
        defaults.set(
            compacted.map(\.timeIntervalSince1970).sorted(),
            forKey: Self.pendingMutationTimestampsKey
        )
    }

    private func clearPendingMutations(onDayContaining day: Date) {
        clearPendingMutations(onDaysContaining: [day])
    }

    private func clearPendingMutations(onDaysContaining days: Set<Date>) {
        guard !days.isEmpty else { return }
        let calendar = Calendar.autoupdatingCurrent
        let dayStarts = Set(days.map { calendar.startOfDay(for: $0) })
        setPendingMutationTimestamps(Set(
            pendingMutationTimestamps.filter { timestamp in
                !dayStarts.contains(calendar.startOfDay(for: timestamp))
            }
        ))
    }

    @discardableResult
    private func exportDays(
        _ days: Set<Date>,
        now: Date,
        advancesSchedule: Bool = true
    ) -> Bool {
        guard !storageModeTransitionPending,
              !isExporting, !backgroundWriteLane.isBusy else { return false }
        guard !days.isEmpty else { return false }

        let pendingJournal: (scope: String, entries: [PendingGPXMutation])?
        do {
            pendingJournal = try restorePendingGPXJournal(now: now)
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return false
        }

        var expandedDays = days
        let currentPointByID = Dictionary(
            uniqueKeysWithValues: store.points.map { ($0.id, $0) }
        )
        for entry in pendingJournal?.entries ?? [] {
            if let id = entry.supersededID,
               let current = currentPointByID[id],
               current.timestamp <= now {
                expandedDays.insert(Calendar.autoupdatingCurrent.startOfDay(
                    for: current.timestamp
                ))
            }
        }

        var attempted = false
        var allSucceeded = true
        var failureStatus: Status?
        let grouping = settings.gpxFileGrouping
        if grouping != .daily,
           !store.isLoadingHistory,
           !expandedDays.isEmpty,
           let destinationDir = try? destinationDirectory() {
            let targetFilenames = Set(expandedDays.map {
                DailyGPXPlan.filename(for: $0, grouping: grouping)
            })
            let missingFilenames = Set(targetFilenames.filter { filename in
                !fileManager.fileExists(
                    atPath: destinationDir.url.appendingPathComponent(filename).path
                )
            })
            if !missingFilenames.isEmpty {
                let todayStart = Calendar.autoupdatingCurrent.startOfDay(for: now)
                for track in store.dayTracks {
                    guard Calendar.autoupdatingCurrent.startOfDay(for: track.day) <= todayStart,
                          track.points.contains(where: { $0.canBeWrittenToGPX && $0.timestamp <= now }),
                          missingFilenames.contains(
                              DailyGPXPlan.filename(for: track.day, grouping: grouping)
                          ) else {
                        continue
                    }
                    expandedDays.insert(track.day)
                }
            }
        }
        let daysByFilename = Dictionary(grouping: expandedDays) { day in
            DailyGPXPlan.filename(for: day, grouping: grouping)
        }
        let currentFilenameByID = Dictionary(
            uniqueKeysWithValues: currentPointByID.values
                .filter { $0.canBeWrittenToGPX && $0.timestamp <= now }
                .map { point in
                    (point.id, DailyGPXPlan.filename(
                        for: point.timestamp, grouping: grouping
                    ))
                }
        )
        let needsPrime = (pendingJournal?.entries ?? []).contains { entry in
            guard let id = entry.supersededID,
                  let target = currentFilenameByID[id] else { return false }
            return target != DailyGPXPlan.filename(
                for: entry.timestamp, grouping: grouping
            )
        }
        var primedWrittenAtByFilename: [String: Date] = [:]
        if needsPrime {
            let primingProtectedIDs = Set(currentFilenameByID.keys)
                .union((pendingJournal?.entries ?? []).compactMap(\.supersededID))
            do {
                for filename in daysByFilename.keys.sorted() {
                    let coveredDays = Set(daysByFilename[filename] ?? [])
                    guard let day = coveredDays.max() else { continue }
                    let points = coveredDays.sorted().flatMap {
                        self.points(onDayContaining: $0, through: now)
                    }
                    guard !points.isEmpty else { continue }
                    let destination = try destination(for: day)
                    let result = try Self.coordinatedMergeAndWrite(
                        points,
                        name: destination.url.deletingPathExtension()
                            .lastPathComponent,
                        through: cutoffDate(forDayContaining: day,
                                            relativeTo: now),
                        to: destination.url,
                        grouping: grouping,
                        primingProtectedIDs: primingProtectedIDs
                    )
                    primedWrittenAtByFilename[filename] = result.writtenAt
                }
            } catch {
                recordScheduledRefreshFailed(at: now)
                status = .unavailable(
                    L10n.format("GPX 更新失败：%@", error.localizedDescription)
                )
                return false
            }
        }
        for filename in daysByFilename.keys.sorted() {
            let coveredDays = Set(daysByFilename[filename] ?? [])
            guard let day = coveredDays.max() else { continue }
            let points = coveredDays.sorted().flatMap {
                self.points(onDayContaining: $0, through: now)
            }
            if points.isEmpty
                && coveredDays.isDisjoint(with: pendingDays(through: now)) {
                continue
            }
            attempted = true
            if !export(
                dayContaining: day,
                coveredDays: coveredDays,
                points: points,
                now: now,
                advancesSchedule: advancesSchedule,
                pendingJournal: pendingJournal,
                primedWrittenAt: primedWrittenAtByFilename[filename]
            ) {
                allSucceeded = false
                failureStatus = status
            }
        }
        if attempted && allSucceeded && !hasPendingMutations(through: now) {
            retryAfter = nil
            finishExplicitMutationExportIfComplete()
        } else if let failureStatus {
            status = failureStatus
        }
        return attempted && allSucceeded
    }

    private func export(
        dayContaining day: Date,
        coveredDays: Set<Date>,
        points: [LocationPoint],
        now: Date,
        advancesSchedule: Bool,
        pendingJournal: (scope: String, entries: [PendingGPXMutation])?,
        primedWrittenAt: Date?
    ) -> Bool {
        isExporting = true
        let previousSuccessfulStatus = Self.restoredSuccessfulStatus(
            from: defaults
        )
        status = .exporting
        defer { isExporting = false }

        do {
            let destination = try destination(for: day)
            let name = destination.url.deletingPathExtension().lastPathComponent
            let cutoff = cutoffDate(forDayContaining: day, relativeTo: now)
            let grouping = settings.gpxFileGrouping
            let currentFilenameByID = Dictionary(
                uniqueKeysWithValues: store.points
                    .filter { $0.canBeWrittenToGPX && $0.timestamp <= now }
                    .map { point in
                        (point.id, DailyGPXPlan.filename(
                            for: point.timestamp,
                            grouping: grouping
                        ))
                    }
            )
            let supersededPoints = Self.uniqueSupersededPoints(
                (pendingJournal?.entries ?? [])
                .filter { entry in
                    DailyGPXPlan.datesShareFile(
                        entry.timestamp, day, grouping: grouping
                    )
                }
                .compactMap(GPXSupersededPoint.init(entry:))
            )
            let writeResult = try Self.coordinatedMergeAndWrite(
                points,
                name: name,
                through: cutoff,
                to: destination.url,
                grouping: grouping,
                currentFilenameByID: currentFilenameByID,
                supersededPoints: supersededPoints
            )
            if let pendingJournal {
                let calendar = Calendar.autoupdatingCurrent
                let coveredDayStarts = Set(coveredDays.map {
                    calendar.startOfDay(for: $0)
                })
                let sequences = Set(pendingJournal.entries
                    .filter { entry in
                        coveredDayStarts.contains(
                            calendar.startOfDay(for: entry.timestamp)
                        )
                    }.map(\.sequence))
                try store.acknowledgeGPXMutationJournal(
                    scope: pendingJournal.scope,
                    sequences: sequences
                )
            }
            lastExportURL = destination.url
            let writtenAt = writeResult.writtenAt ?? primedWrittenAt
            if let writtenAt {
                defaults.set(
                    writtenAt,
                    forKey: Self.lastSuccessfulFileWriteKey
                )
                defaults.set(
                    destination.storage.rawValue,
                    forKey: Self.lastSuccessfulStorageKey
                )
                defaults.set(
                    writeResult.pointCount,
                    forKey: Self.lastSuccessfulPointCountKey
                )
            }
            if advancesSchedule,
               Calendar.autoupdatingCurrent.isDate(day, inSameDayAs: now) {
                defaults.set(now, forKey: Self.lastSuccessfulUpdateKey)
                defaults.set(now, forKey: Self.lastCompletedRefreshKey)
            }
            clearPendingMutations(onDaysContaining: coveredDays)
            if let writtenAt {
                status = .success(
                    date: writtenAt,
                    pointCount: writeResult.pointCount,
                    storage: destination.storage
                )
            } else {
                // A CloudKit refresh commonly asks for a second merge after
                // its pull completes. If the GPX bytes are unchanged, retain
                // the actual file-write time instead of displaying the cloud
                // synchronization completion time.
                status = previousSuccessfulStatus ?? .idle
            }
            return true
        } catch {
            recordScheduledRefreshFailed(at: now)
            status = .unavailable(
                L10n.format("GPX 更新失败：%@", error.localizedDescription)
            )
            return false
        }
    }

    private func points(onDayContaining day: Date, through now: Date) -> [LocationPoint] {
        let points = store.points(on: day).filter(\.canBeWrittenToGPX)
        return points.filter { $0.timestamp <= now }
    }

    private func cutoffDate(forDayContaining day: Date, relativeTo now: Date) -> Date {
        let calendar = Calendar.autoupdatingCurrent
        if calendar.isDate(day, inSameDayAs: now) { return now }
        let start = calendar.startOfDay(for: day)
        guard let nextDayStart = calendar.date(byAdding: .day, value: 1, to: start) else {
            return day
        }
        // The merge's `through` bound is inclusive. Use the immediately preceding
        // representable Date for [start, nextDayStart), without dropping the last
        // millisecond or admitting an exact-midnight point from the next day.
        return Date(timeIntervalSinceReferenceDate:
            nextDayStart.timeIntervalSinceReferenceDate.nextDown)
    }

    private func destination(for date: Date) throws -> (url: URL, storage: Storage) {
        let destinationDirectory = try destinationDirectory()
        let filename = DailyGPXPlan.filename(
            for: date,
            grouping: settings.gpxFileGrouping
        )
        return (
            destinationDirectory.url.appendingPathComponent(filename),
            destinationDirectory.storage
        )
    }

    nonisolated private static func backgroundDestinationDirectory(
        for request: BackgroundDestinationRequest,
        preparesDirectory: Bool
    ) throws -> BackgroundDestination {
        let fileManager = FileManager.default
        // Injected test directories must not query or write the signed host's
        // real iCloud container, even after a storage-mode or account change.
        if request.localDirectoryOverride == nil,
           request.usesICloud,
           request.hasCloudDocumentsEntitlement {
            let identityToken = fileManager.ubiquityIdentityToken
            let identityTokenData: Data?
            if let identityToken {
                guard let encoded = try? NSKeyedArchiver.archivedData(
                    withRootObject: identityToken,
                    requiringSecureCoding: false
                ) else {
                    throw ExportError.iCloudTemporarilyUnavailable
                }
                identityTokenData = encoded
            } else {
                identityTokenData = nil
            }
            if let container = fileManager.url(
                forUbiquityContainerIdentifier: iCloudContainerIdentifier
            ) {
                let directory = container
                    .appendingPathComponent("Documents", isDirectory: true)
                    .appendingPathComponent("GPX", isDirectory: true)
                if preparesDirectory {
                    try fileManager.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                }
                return BackgroundDestination(
                    url: directory,
                    storage: .iCloudDrive,
                    ubiquityIdentityTokenData: identityTokenData
                )
            }
            if identityToken != nil
                || request.lastSuccessfulStorageRawValue
                    == Storage.iCloudDrive.rawValue {
                throw ExportError.iCloudTemporarilyUnavailable
            }
        }

        guard let documents = request.localDirectoryOverride
            ?? fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            throw ExportError.documentsUnavailable
        }
        let directory = request.localDirectoryOverride == nil
            ? documents.appendingPathComponent("GPX", isDirectory: true)
            : documents
        if preparesDirectory {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        return BackgroundDestination(
            url: directory,
            storage: .localDocuments,
            ubiquityIdentityTokenData: nil
        )
    }

    private func destinationDirectory() throws -> BackgroundDestination {
        try Self.backgroundDestinationDirectory(
            for: cleanupDestinationRequest,
            preparesDirectory: true
        )
    }

    private func missingGPXDays(in directory: URL) throws -> Set<Date> {
        guard !store.isLoadingHistory else { return [] }
        let tracks = store.dayTracks
        guard !tracks.isEmpty else { return [] }

        let filenames = Set(
            try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).map(\.lastPathComponent)
        )
        return DailyGPXPlan.missingGPXDays(
            tracks: tracks,
            existingFilenames: filenames,
            grouping: settings.gpxFileGrouping
        )
    }

    nonisolated private static func performBackgroundExports(
        _ jobs: [BackgroundExportJob],
        cancellation: GPXFileInspectionCancellation
    ) -> BackgroundExportOutcome {
        var successes: [BackgroundExportSuccess] = []
        var failures: [BackgroundExportFailure] = []
        let needsPrime = jobs.contains { job in
            job.supersededPoints.contains { superseded in
                guard let target = job.currentFilenameByID[superseded.id] else {
                    return false
                }
                return target != job.url.lastPathComponent
            }
        }
        var primedByURL: [URL: CoordinatedWriteResult] = [:]
        if needsPrime, let firstJob = jobs.first {
            // Every job shares this pass's full database ID-to-filename map.
            let primingProtectedIDs = Set(firstJob.currentFilenameByID.keys)
                .union(jobs.lazy.flatMap(\.supersededPoints).map(\.id))
            // First add all current points without pruning any old file. If
            // a destination fails, every prior GPX representation remains.
            for job in jobs where !job.points.isEmpty {
                do {
                    try cancellation.checkCancellation()
                    primedByURL[job.url] = try coordinatedMergeAndWrite(
                        job.points,
                        name: job.name,
                        through: job.cutoffDate,
                        to: job.url,
                        grouping: job.grouping,
                        primingProtectedIDs: primingProtectedIDs,
                        cancellation: cancellation
                    )
                } catch {
                    return BackgroundExportOutcome(
                        successes: [],
                        failures: [BackgroundExportFailure(
                            day: job.day,
                            message: error.localizedDescription
                        )]
                    )
                }
            }
        }
        for job in jobs {
            do {
                try cancellation.checkCancellation()
                let result = try coordinatedMergeAndWrite(
                    job.points,
                    name: job.name,
                    through: job.cutoffDate,
                    to: job.url,
                    grouping: job.grouping,
                    currentFilenameByID: job.currentFilenameByID,
                    supersededPoints: job.supersededPoints,
                    cancellation: cancellation
                )
                let writtenAt = [result.writtenAt,
                                 primedByURL[job.url]?.writtenAt]
                    .compactMap { $0 }.max()
                successes.append(BackgroundExportSuccess(
                    job: job,
                    result: CoordinatedWriteResult(
                        pointCount: result.pointCount,
                        writtenAt: writtenAt
                    )
                ))
            } catch {
                failures.append(
                    BackgroundExportFailure(
                        day: job.day,
                        message: error.localizedDescription
                    )
                )
            }
        }
        return BackgroundExportOutcome(
            successes: successes,
            failures: failures
        )
    }

    nonisolated private static func coordinatedMergeAndWrite(
        _ currentPoints: [LocationPoint],
        name: String,
        through date: Date,
        to url: URL,
        grouping: GPXFileGrouping,
        currentFilenameByID: [UUID: String] = [:],
        supersededPoints revisions: [GPXSupersededPoint] = [],
        primingProtectedIDs: Set<UUID> = [],
        cancellation: GPXFileInspectionCancellation? = nil
    ) throws -> CoordinatedWriteResult {
        let fileManager = FileManager.default
        let coordinator = NSFileCoordinator()
        try cancellation?.install(coordinator)
        defer { cancellation?.clear() }
        try cancellation?.checkCancellation()
        var coordinationError: NSError?
        var writeError: Error?
        var result: CoordinatedWriteResult?

        coordinator.coordinate(
            writingItemAt: url,
            options: Self.coordinatedWriteOptions,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                try cancellation?.checkCancellation()
                let mergedPoints: [LocationPoint]
                let existingFilePoints: [LocationPoint]?
                var supersededPoints = revisions.map { GPXSupersededPoint(id: $0.id, payload: $0.payload) }
                if fileManager.fileExists(atPath: coordinatedURL.path) {
                    let loadedData: Data
                    do {
                        loadedData = try Data(contentsOf: coordinatedURL)
                    } catch {
                        throw ExportError.existingGPXUnreadable
                    }
                    let document: GPXImporter.ParsedDocument
                    do {
                        document = try GPXImporter.document(
                            from: loadedData, preservingPointIdentifiers: true
                        )
                    } catch {
                        throw ExportError.existingGPXInvalid
                    }
                    let existingPoints = document.points
                    guard existingPoints.allSatisfy(\.canBeWrittenToGPX) else {
                        throw ExportError.existingGPXInvalid
                    }
                    existingFilePoints = existingPoints
                    if revisions.contains(where: { $0.legacyPayload != nil }) {
                        supersededPoints = try Self.onDiskRevisions(revisions, existing: existingPoints)
                    }

                    let belongsToCurrentPeriod = { (point: LocationPoint) in
                        DailyGPXPlan.datesShareFile(
                            point.timestamp,
                            date,
                            grouping: grouping
                        )
                    }
                    guard document.isGeneratedArchive(named: url.lastPathComponent) else {
                        throw ExportError.unrecognizedArchive(url.lastPathComponent)
                    }
                    var existingIDs: Set<UUID> = []
                    var repeatedIDs: Set<UUID> = []
                    for point in existingPoints where !existingIDs.insert(point.id).inserted {
                        repeatedIDs.insert(point.id)
                    }
                    // An editor can copy a point together with its ID. Opaque
                    // archive-only rows can be carried forward as a group. Never
                    // choose which row a database point or revision refers to.
                    let archiveOnlyRows: [LocationPoint]
                    if repeatedIDs.isEmpty {
                        archiveOnlyRows = []
                    } else {
                        archiveOnlyRows = existingPoints.filter { repeatedIDs.contains($0.id) }
                        guard existingPoints.allSatisfy(belongsToCurrentPeriod),
                              repeatedIDs.isDisjoint(with: primingProtectedIDs),
                              repeatedIDs.allSatisfy({ currentFilenameByID[$0] == nil }),
                              !supersededPoints.contains(where: { repeatedIDs.contains($0.id) }),
                              !DailyGPXPlan.hasEquivalentPoint(in: archiveOnlyRows, matchingAny: currentPoints)
                        else { throw ExportError.supersededPointConflict }
                    }
                    // A generated GPX is a historical archive. A time-zone
                    // change can put its older points in another local day,
                    // week or month; preserve those points while adding the
                    // current period. A new filename mapping alone cannot
                    // prove that an old point was copied to its new file.
                    let journaledIDs = Set(supersededPoints.map(\.id))
                    let retainedHistoricalIDs = Set(existingPoints
                        .filter { !belongsToCurrentPeriod($0) && !journaledIDs.contains($0.id) }
                        .map(\.id))
                    let safeFilenameByID = currentFilenameByID.filter {
                        !retainedHistoricalIDs.contains($0.key)
                    }
                    // Missing-ID entries reach this writer only after journal
                    // restoration has confirmed that a real observation
                    // disproves their stationary copy. Stable UUID archives
                    // need the same removal that the legacy payload-only merge
                    // already performs, without requiring a replacement row.
                    let retractionCandidates = Set(supersededPoints.filter {
                        currentFilenameByID[$0.id] == nil && isStationaryGPXPayload($0.payload)
                    })
                    var existingRetractionKeys: [GPXSupersededPoint?] = []
                    var matchingRetractionCounts: [GPXSupersededPoint: Int] = [:]
                    if !retractionCandidates.isEmpty {
                        existingRetractionKeys = existingPoints.map { point in
                            guard point.source == .stationaryInterval,
                                  let payload = GPXExporter.semanticPointPayloads([point]).first else {
                                return nil
                            }
                            let key = GPXSupersededPoint(id: point.id, payload: payload)
                            guard retractionCandidates.contains(key) else { return nil }
                            matchingRetractionCounts[key, default: 0] += 1
                            return key
                        }
                    }
                    let exactRetractions = Set(matchingRetractionCounts.compactMap { key, count in
                        count == 1 ? key : nil
                    })
                    let retainedExisting = exactRetractions.isEmpty ? existingPoints
                        : zip(existingPoints, existingRetractionKeys).compactMap { point, key in
                            key.map(exactRetractions.contains) == true ? nil : point
                        }
                    let mergeCandidates = repeatedIDs.isEmpty ? retainedExisting
                        : retainedExisting.filter { !repeatedIDs.contains($0.id) }
                    let activeSuperseded = supersededPoints.filter { !exactRetractions.contains($0) }
                    if !activeSuperseded.isEmpty {
                        let activeTombstonesByID = Dictionary(grouping: activeSuperseded, by: \.id)
                        let currentPayloadsByID: [UUID: Set<String>] = currentPoints.reduce(into: [:]) { acc, point in
                            guard point.canBeWrittenToGPX, point.timestamp <= date,
                                  let payload = GPXExporter.semanticPointPayloads([point]).first else { return }
                            acc[point.id, default: []].insert(payload)
                        }
                        for existingPoint in mergeCandidates {
                            guard let tombstones = activeTombstonesByID[existingPoint.id] else { continue }
                            let currentPayloads = currentPayloadsByID[existingPoint.id]
                            let movedToAnotherFile = safeFilenameByID[existingPoint.id] != nil
                                && safeFilenameByID[existingPoint.id] != url.lastPathComponent
                            guard currentPayloads != nil || movedToAnotherFile else { continue }
                            let diskPayload = GPXExporter.semanticPointPayloads([existingPoint]).first
                            let matchesTombstone = tombstones.contains(where: {
                                $0.payload == diskPayload
                                    || ($0.legacyPayload != nil && $0.legacyPayload == diskPayload)
                            })
                            let matchesCurrent = diskPayload.map { currentPayloads?.contains($0) == true } ?? false
                            if !matchesTombstone && !matchesCurrent {
                                throw ExportError.supersededPointConflict
                            }
                        }
                    }
                    mergedPoints = DailyGPXPlan.mergedFilePoints(
                        existing: mergeCandidates,
                        current: currentPoints,
                        through: date,
                        filename: url.lastPathComponent,
                        currentFilenameByID: safeFilenameByID,
                        // A matched stable tombstone must not be consumed a
                        // second time by an identical archive-only legacy row.
                        supersededPoints: activeSuperseded,
                        extraProtectedExistingIDs: primingProtectedIDs
                    ) + archiveOnlyRows
                } else {
                    existingFilePoints = nil
                    mergedPoints = currentPoints
                }

                // A current identity may deliberately return to an earlier
                // payload, or another current identity may share that payload.
                // Require both the UUID and complete eligible current payload;
                // an unknown legacy copy must still keep its journal pending.
                if !supersededPoints.isEmpty {
                    let supersededPayloads = Set(supersededPoints.map(\.payload))
                    let currentIdentifiedPayloads = Set(currentPoints.compactMap {
                        point -> GPXSupersededPoint? in
                        guard point.canBeWrittenToGPX, point.timestamp <= date,
                              let payload = GPXExporter.semanticPointPayloads([point]).first else {
                            return nil
                        }
                        return GPXSupersededPoint(id: point.id, payload: payload)
                    })
                    guard !mergedPoints.contains(where: { point in
                        guard let payload = GPXExporter.semanticPointPayloads([point]).first,
                              supersededPayloads.contains(payload) else { return false }
                        return !currentIdentifiedPayloads.contains(
                            GPXSupersededPoint(id: point.id, payload: payload)
                        )
                    }) else {
                        throw ExportError.supersededPointConflict
                    }
                }

                if existingFilePoints == nil && mergedPoints.isEmpty {
                    result = CoordinatedWriteResult(
                        pointCount: 0,
                        writtenAt: nil
                    )
                    return
                }

                if Self.mergedGPXRequiresWrite(
                    existingPoints: existingFilePoints,
                    mergedPoints: mergedPoints
                ) {
                    let data = Data(
                        GPXExporter.string(points: mergedPoints, name: name, preservingPointIdentifiers: true).utf8
                    )
                    // Cancellation after this check may arrive during the atomic
                    // write. The lane remains held until it exits, and no dirty
                    // markers are acknowledged after a caller timeout.
                    try cancellation?.checkCancellation()
                    try data.write(to: coordinatedURL, options: .atomic)
                    result = CoordinatedWriteResult(
                        pointCount: mergedPoints.count,
                        writtenAt: Date()
                    )
                } else {
                    result = CoordinatedWriteResult(
                        pointCount: mergedPoints.count,
                        writtenAt: nil
                    )
                }
            } catch {
                writeError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        guard let result else { throw ExportError.coordinationDidNotRun }
        return result
    }

    private func coordinatedGPXPoints(at url: URL) throws -> [LocationPoint] {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var readError: Error?
        var result: [LocationPoint]?

        coordinator.coordinate(
            readingItemAt: url,
            options: .withoutChanges,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                let data = try Data(contentsOf: coordinatedURL)
                result = try GPXImporter.points(from: data, preservingPointIdentifiers: true)
            } catch {
                readError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw ExportError.coordinationDidNotRun }
        return result
    }

    nonisolated private static func managedArchivePoints(
        from data: Data, named filename: String, preservingPointIdentifiers: Bool = true
    ) throws -> [LocationPoint] {
        let document = try GPXImporter.document(from: data, preservingPointIdentifiers: preservingPointIdentifiers)
        guard document.isGeneratedArchive(named: filename) else {
            throw ExportError.unrecognizedArchive(filename)
        }
        return document.points
    }

    nonisolated private static func validateCleanupCandidateData(
        _ data: Data,
        named filename: String,
        expectedDigest: Data,
        directory: URL,
        grouping: GPXFileGrouping,
        cancellation: GPXFileInspectionCancellation,
        coordinatedReads: Bool,
        coordinatedURLs: [String: URL] = [:]
    ) throws -> [LocationPoint] {
        try cancellation.checkCancellation()
        guard Data(SHA256.hash(data: data)) == expectedDigest else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        let oldPoints = try managedArchivePoints(from: data, named: filename)
        guard oldPoints.allSatisfy(\.canBeWrittenToGPX) else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        var cache: [String: GPXCleanupInventory] = [:]
        guard try selectedLayoutContains(
            points: oldPoints,
            directory: directory,
            grouping: grouping,
            cancellation: cancellation,
            cachedPayloadCounts: &cache, legacyArchive: true,
            coordinatedReads: coordinatedReads,
            coordinatedURLs: coordinatedURLs
        ) else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        try cancellation.checkCancellation()
        return oldPoints
    }

    /// Hold read intents for every selected-layout file alongside the old
    /// file's delete intent. A cooperating writer cannot invalidate coverage
    /// between the final check and removal.
    nonisolated static func coordinatedDeleteCoveredCandidate(
        at url: URL,
        expectedDigest: Data,
        directory: URL,
        grouping: GPXFileGrouping,
        cancellation: GPXFileInspectionCancellation,
        validateDestination: @escaping @Sendable () throws -> Void = {},
        afterPreflight: @Sendable () throws -> Void = {}
    ) async throws -> Bool {
        try cancellation.checkCancellation()
        // Discover the read-intent filenames using coordinated reads. Any
        // change before the multi-intent accessor is caught by its digest and
        // complete coverage check.
        let preflightData = try coordinatedGPXDataForInspection(
            at: url, cancellation: cancellation
        )
        let preflightPoints = try validateCleanupCandidateData(
            preflightData,
            named: url.lastPathComponent,
            expectedDigest: expectedDigest,
            directory: directory,
            grouping: grouping,
            cancellation: cancellation,
            coordinatedReads: true
        )
        let filenames = Set(preflightPoints.map {
            DailyGPXPlan.filename(for: $0.timestamp, grouping: grouping)
        }).sorted()
        guard !filenames.contains(url.lastPathComponent) else {
            throw GeneratedGPXCleanupError.fileListChanged
        }
        try afterPreflight()
        try cancellation.checkCancellation()
        let readIntents = filenames.map { filename in
            (filename, NSFileAccessIntent.readingIntent(
                with: directory.appendingPathComponent(filename),
                options: .withoutChanges
            ))
        }
        let deleteIntent = NSFileAccessIntent.writingIntent(
            with: url, options: .forDeleting
        )
        let coordinator = NSFileCoordinator()
        try cancellation.install(coordinator)
        defer { cancellation.clear() }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                coordinator.coordinate(
                    with: readIntents.map(\.1) + [deleteIntent],
                    queue: queue
                ) { coordinationError in
                    do {
                        if let coordinationError { throw coordinationError }
                        try cancellation.checkCancellation()
                        let coordinatedURLs = Dictionary(uniqueKeysWithValues:
                            readIntents.map { ($0.0, $0.1.url) })
                        _ = try validateCleanupCandidateData(
                            Data(contentsOf: deleteIntent.url),
                            named: url.lastPathComponent,
                            expectedDigest: expectedDigest,
                            directory: directory,
                            grouping: grouping,
                            cancellation: cancellation,
                            coordinatedReads: false,
                            coordinatedURLs: coordinatedURLs
                        )
                        try validateDestination()
                        try cancellation.checkCancellation()
                        try FileManager.default.removeItem(at: deleteIntent.url)
                        continuation.resume(returning: true)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    nonisolated static func coordinatedDelete(
        at url: URL,
        cancellation: GPXFileInspectionCancellation,
        validate: (URL) throws -> Void = { _ in }
    ) throws -> Bool {
        try cancellation.checkCancellation()
        let fileManager = FileManager.default
        let coordinator = NSFileCoordinator()
        try cancellation.install(coordinator)
        defer { cancellation.clear() }
        var coordinationError: NSError?
        var deletionError: Error?
        var deleted = false

        coordinator.coordinate(
            writingItemAt: url,
            options: .forDeleting,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                try cancellation.checkCancellation()
                try validate(coordinatedURL)
                try cancellation.checkCancellation()
                guard fileManager.fileExists(atPath: coordinatedURL.path) else {
                    return
                }
                try cancellation.checkCancellation()
                try fileManager.removeItem(at: coordinatedURL)
                deleted = true
            } catch {
                deletionError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let deletionError { throw deletionError }
        return deleted
    }

    private enum GeneratedGPXCleanupError: LocalizedError {
        case exportFailed(String)
        case fullAccessRequired
        case historyStillLoading
        case noLocationsForRegeneration
        case selectedLayoutNotReady
        case recordsNotConvertible
        case fileListChanged

        var errorDescription: String? {
            switch self {
            case .exportFailed(let reason):
                reason
            case .fullAccessRequired:
                L10n.text("重新分组和清理 GPX 文件需要完整功能")
            case .historyStillLoading:
                L10n.text("地点仍在载入，请稍后再试")
            case .noLocationsForRegeneration:
                L10n.text("应用内没有可用于核对当前分组的地点，已保留所有文件")
            case .selectedLayoutNotReady:
                L10n.text("当前分组的文件尚未全部生成，已保留所有旧文件")
            case .recordsNotConvertible:
                L10n.text("部分 GPX 记录无法安全归入当前分组，已保留所有旧文件")
            case .fileListChanged:
                L10n.text("GPX 文件列表已经变化，请重新检查后再删除")
            }
        }
    }

    private enum ExportError: LocalizedError {
        case documentsUnavailable
        case existingGPXUnreadable
        case existingGPXInvalid
        case unrecognizedArchive(String)
        case supersededPointConflict
        case coordinationDidNotRun
        case iCloudTemporarilyUnavailable

        var errorDescription: String? {
            switch self {
            case .documentsUnavailable:
                L10n.text("无法访问文稿文件夹")
            case .existingGPXUnreadable:
                L10n.text("无法读取现有 GPX，已停止覆盖")
            case .existingGPXInvalid:
                L10n.text("现有 GPX 已损坏或无法解析，已停止覆盖")
            case .unrecognizedArchive(let filename):
                L10n.format("无法确认“%@”是 ShutterMap 归档，已保留原文件。", filename)
            case .supersededPointConflict:
                L10n.text("现有 GPX 含无法安全辨认的旧地点，已保留文件并等待处理")
            case .coordinationDidNotRun:
                L10n.text("无法协调更新 GPX")
            case .iCloudTemporarilyUnavailable:
                L10n.text("iCloud Drive 暂时不可用，将稍后重试")
            }
        }
    }
}
