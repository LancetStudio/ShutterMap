import CloudKit
import Combine
import Foundation
import OSLog

@MainActor
protocol MetadataCloudBackend: AnyObject {
    var containerIdentifier: String? { get }

    func accountStatus() async throws -> CKAccountStatus
    func userRecordID() async throws -> CKRecord.ID
    func fetchRecord(withID recordID: CKRecord.ID) async throws -> CKRecord?
    func saveRecord(_ record: CKRecord) async throws
}

@MainActor
private final class LiveMetadataCloudBackend: MetadataCloudBackend {
    private let container: CKContainer

    init(container: CKContainer) {
        self.container = container
    }

    var containerIdentifier: String? {
        container.containerIdentifier
    }

    func accountStatus() async throws -> CKAccountStatus {
        try await container.accountStatus()
    }

    func userRecordID() async throws -> CKRecord.ID {
        try await container.userRecordID()
    }

    func fetchRecord(withID recordID: CKRecord.ID) async throws -> CKRecord? {
        let operation = CKFetchRecordsOperation(recordIDs: [recordID])
        configureDeadline(for: operation)
        let recordResult = MetadataCloudRecordOperationResult()
        let result: Result<CKRecord, Error> = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                MetadataCloudOperationCallbacks.installFetchCallbacks(
                    on: operation,
                    expectedRecordID: recordID,
                    accumulator: recordResult,
                    continuation: continuation
                )
                container.privateCloudDatabase.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
        switch result {
        case .success(let record):
            return record
        case .failure(let error as CKError)
            where error.code == .unknownItem
                && CloudSyncService.retryAfterInterval(for: error) == nil:
            return nil
        case .failure(let error):
            throw error
        }
    }

    func saveRecord(_ record: CKRecord) async throws {
        let operation = CKModifyRecordsOperation(
            recordsToSave: [record],
            recordIDsToDelete: []
        )
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = true
        configureDeadline(for: operation)
        let expectedRecordID = record.recordID
        let recordResult = MetadataCloudRecordOperationResult()
        let _: CKRecord = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                MetadataCloudOperationCallbacks.installSaveCallbacks(
                    on: operation,
                    expectedRecordID: expectedRecordID,
                    accumulator: recordResult,
                    continuation: continuation
                )
                container.privateCloudDatabase.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    private func configureDeadline(for operation: CKOperation) {
        // A single small settings record is expected promptly. Do not leave
        // it on CloudKit's default discretionary scheduling policy.
        operation.configuration.qualityOfService = .userInitiated
        operation.configuration.timeoutIntervalForRequest = 90
        operation.configuration.timeoutIntervalForResource = 120
    }
}

/// CloudKit calls the final callback after its per-record callbacks. Keep
/// their result on that callback queue until final completion, then resume
/// on the main actor; separate Tasks for each callback could reorder them.
final class MetadataCloudRecordOperationResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<CKRecord, Error>?
    private var didFinish = false

    func store(_ result: Result<CKRecord, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !didFinish else { return }
        self.result = result
    }

    func finish() -> (
        isFirst: Bool,
        result: Result<CKRecord, Error>?
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard !didFinish else { return (false, nil) }
        didFinish = true
        return (true, result)
    }
}

/// Construct CloudKit operation callback closures outside MainActor so they
/// never inherit main-actor executor assertions when CloudKit invokes them on
/// an internal background queue.
enum MetadataCloudOperationCallbacks {
    nonisolated static func installFetchCallbacks(
        on operation: CKFetchRecordsOperation,
        expectedRecordID: CKRecord.ID,
        accumulator: MetadataCloudRecordOperationResult,
        continuation: CheckedContinuation<Result<CKRecord, Error>, Error>
    ) {
        operation.perRecordResultBlock = { returnedID, result in
            guard returnedID == expectedRecordID else { return }
            accumulator.store(result)
        }
        operation.fetchRecordsResultBlock = { operationResult in
            let completion = accumulator.finish()
            guard completion.isFirst else { return }
            Task { @MainActor in
                continuation.resume(returning:
                    MetadataCloudOperationResult.resolve(
                        operationResult: operationResult,
                        recordResult: completion.result
                    )
                )
            }
        }
    }

    nonisolated static func installSaveCallbacks(
        on operation: CKModifyRecordsOperation,
        expectedRecordID: CKRecord.ID,
        accumulator: MetadataCloudRecordOperationResult,
        continuation: CheckedContinuation<CKRecord, Error>
    ) {
        operation.perRecordSaveBlock = { returnedID, result in
            guard returnedID == expectedRecordID else { return }
            accumulator.store(result)
        }
        operation.modifyRecordsResultBlock = { operationResult in
            let completion = accumulator.finish()
            guard completion.isFirst else { return }
            Task { @MainActor in
                continuation.resume(with:
                    MetadataCloudOperationResult.resolve(
                        operationResult: operationResult,
                        recordResult: completion.result
                    )
                )
            }
        }
    }
}

/// Preserves per-record bootstrap/conflict semantics when CloudKit wraps them
/// in a partial failure. A server Retry-After or fatal operation error must
/// never be hidden by a missing record or an apparently successful item.
@MainActor
enum MetadataCloudOperationResult {
    static func resolve(
        operationResult: Result<Void, Error>,
        recordResult: Result<CKRecord, Error>?
    ) -> Result<CKRecord, Error> {
        var results = [operationResult]
        if let recordResult {
            results.append(recordResult.map { _ in () })
        }
        if let serverFailure = CloudSyncService.preferredCloudFailure(
            in: results,
            ignoring: { _ in true }
        ) {
            return .failure(serverFailure)
        }

        if case .failure(let error) = operationResult {
            let nsError = error as NSError
            guard nsError.domain == CKErrorDomain,
                  nsError.code == CKError.partialFailure.rawValue,
                  let recordResult else {
                return .failure(error)
            }
            return recordResult
        }

        return recordResult ?? .failure(
            MetadataCloudSyncService.MetadataSyncError.missingCloudKitResult
        )
    }
}

@MainActor
final class MetadataCloudSyncService: ObservableObject {
    enum Status: Equatable {
        case disabled
        case idle
        case syncing
        case success(Date)
        case unavailable(String)
    }

    enum UserInteractionResult: Equatable {
        case succeeded
        case continuing
        case failed(String)
        case timedOut(String)

        var succeeded: Bool {
            if case .succeeded = self { return true }
            return false
        }
    }

    struct AutomaticRefreshDeferralLease: Hashable, Sendable {
        fileprivate let id: UUID
    }

    struct LocalOnlyTransitionLease: Hashable, Sendable {
        fileprivate let id: UUID
    }

    struct CompletionLedger: Equatable, Sendable {
        private(set) var nextGeneration: UInt64 = 0
        private(set) var pendingThroughGeneration: UInt64?
        private var outstandingTickets: Set<UInt64> = []
        private var results: [UInt64: Bool] = [:]

        mutating func enqueue(awaitsCompletion: Bool) -> UInt64 {
            nextGeneration &+= 1
            pendingThroughGeneration = nextGeneration
            if awaitsCompletion {
                outstandingTickets.insert(nextGeneration)
            }
            return nextGeneration
        }

        mutating func beginBatch() -> UInt64? {
            defer { pendingThroughGeneration = nil }
            return pendingThroughGeneration
        }

        mutating func finishBatch(
            through generation: UInt64,
            succeeded: Bool
        ) {
            let resolved = outstandingTickets.filter { $0 <= generation }
            for ticket in resolved {
                results[ticket] = succeeded
                outstandingTickets.remove(ticket)
            }
        }

        mutating func takeResult(for ticket: UInt64) -> Bool? {
            results.removeValue(forKey: ticket)
        }

        func result(for ticket: UInt64) -> Bool? {
            results[ticket]
        }

        mutating func cancel(ticket: UInt64) {
            outstandingTickets.remove(ticket)
            results.removeValue(forKey: ticket)
        }

        func isOutstanding(_ ticket: UInt64) -> Bool {
            outstandingTickets.contains(ticket)
        }

        func hasOutstanding(excluding ticket: UInt64) -> Bool {
            outstandingTickets.contains { $0 != ticket }
        }

        var hasOutstandingTickets: Bool {
            !outstandingTickets.isEmpty
        }
    }

    private enum PassOutcome {
        case success
        case partialSuccess(message: String)
        case failure(
            message: String,
            retryAt: Date?,
            enforcesServerNotBefore: Bool
        )
        case superseded
    }

    private enum SyncStage: String {
        case waitingForCloudLease
        case accountStatus
        case userRecordID
        case fetchRecord
        case saveRecord
    }

    static let shared = MetadataCloudSyncService()
    static let recordType = "MetadataProfile"
    static let recordName = "shuttermap-metadata-profile-v1"
    static let payloadField = "payload"
    static let debounceInterval: TimeInterval = 0.45
    nonisolated static let lifecycleRefreshTimeout: TimeInterval = 8
    nonisolated static let defaultRequestTimeout: TimeInterval = 135
    nonisolated static let defaultWorkerTimeout: TimeInterval = 150

    nonisolated static func boundedRetrySleepDelay(
        until date: Date,
        now: Date
    ) -> TimeInterval {
        let remaining = date.timeIntervalSince(now)
        let maximumDelay: TimeInterval = 24 * 60 * 60
        guard remaining.isFinite else {
            return remaining == .infinity ? maximumDelay : 1
        }
        return min(max(remaining, 1), maximumDelay)
    }

    static func localRetryDelay(forConsecutiveFailureCount count: Int) -> TimeInterval {
        let intervals = CloudSyncService.fallbackAutomaticRetryIntervals
        return intervals[min(max(count, 1) - 1, intervals.count - 1)]
    }

    @Published private(set) var status: Status = .idle

    private let backend: (any MetadataCloudBackend)?
    private let settings: AppSettings
    private var storageModeUsesICloud: Bool
    private let notificationCenter: NotificationCenter
    private let operationArbiter: ICloudOperationArbiter
    private let requestTimeout: TimeInterval
    private let workerTimeout: TimeInterval
    private let logger = Logger(
        subsystem: AppIdentity.namespace,
        category: "MetadataCloudSync"
    )
    private var mutationObserver: NSObjectProtocol?
    private var accountObserver: NSObjectProtocol?
    private var storageModeObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private let workerProgressWatchdog = ICloudProgressWatchdog()
    private var retryTask: Task<Void, Never>?
    private var automaticRetryDate: Date?
    private var consecutiveLocalFailureCount = 0
    private var lastAutomaticAttemptDate: Date?
    private var lastSuccessfulRefreshDate: Date?
    private var lastAppActivationRefreshDate: Date?
    private var userPauseUntil: Date?
    private var networkRecoveryMonitor: CloudNetworkRecoveryMonitor?
    private var serverRetryNotBefore: Date?
    private var activeAccountScope: String?
    private var workerID: UUID?
    private var activeStage: SyncStage?
    private var activeStageWorkerID: UUID?
    private var activeStageStartedAt: Date?
    private var activeBatchThroughGeneration: UInt64?
    private var completions = CompletionLedger()
    private var completionWaiters: [
        UInt64: CheckedContinuation<Bool, Never>
    ] = [:]
    private var accountGeneration: UInt64 = 0
    private var userInteractionGeneration: UInt64 = 0
    private(set) var userRequestStopGeneration: UInt64 = 0
    private var workPending = false
    private var automaticRefreshDeferralLeases: Set<
        AutomaticRefreshDeferralLease
    > = []
    private var deferredAutomaticRefreshPending = false
    private var localOnlyTransitionLeases: Set<LocalOnlyTransitionLease> = []
    private var inFlightSaveCount = 0

    private convenience init() {
        let backend: (any MetadataCloudBackend)?
        if ICloudCapability.hasCloudKitContainerEntitlement {
            backend = LiveMetadataCloudBackend(
                container: CKContainer(
                    identifier: CloudSyncService.cloudKitContainerIdentifier
                )
            )
        } else {
            backend = nil
        }

        self.init(
            backend: backend,
            settings: AppSettings.shared,
            notificationCenter: .default,
            operationArbiter: .shared
        )
        if backend != nil {
            networkRecoveryMonitor = CloudNetworkRecoveryMonitor { [weak self] in
                self?.networkDidRecover()
            }
        }
    }

    init(
        backend: (any MetadataCloudBackend)?,
        settings: AppSettings,
        notificationCenter: NotificationCenter,
        operationArbiter: ICloudOperationArbiter? = nil,
        requestTimeout: TimeInterval = MetadataCloudSyncService.defaultRequestTimeout,
        workerTimeout: TimeInterval = MetadataCloudSyncService.defaultWorkerTimeout
    ) {
        self.backend = backend
        self.settings = settings
        self.storageModeUsesICloud = settings.locationStorageMode.usesICloud
        self.notificationCenter = notificationCenter
        self.operationArbiter = operationArbiter ?? ICloudOperationArbiter()
        self.requestTimeout = requestTimeout
        self.workerTimeout = workerTimeout

        mutationObserver = notificationCenter.addObserver(
            forName: AppSettings.metadataCloudMutationNotification,
            object: settings,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleDebouncedRefresh()
            }
        }
        accountObserver = notificationCenter.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAccountChange()
            }
        }
        storageModeObserver = notificationCenter.addObserver(
            forName: AppSettings.locationStorageModeDidChangeNotification,
            object: settings,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleStorageModeChange()
            }
        }

        restorePersistedServerRetryIfNeeded()
        if !settings.locationStorageMode.usesICloud {
            status = .disabled
        }
    }

    var userFacingFailureMessage: String? {
        if case .unavailable(let message) = status { return message }
        return localMetadataLengthMessage
    }

    private var localMetadataLengthMessage: String? {
        guard settings.locationStorageMode.usesICloud,
              !settings.privateMetadataCloudOversizedFields.isEmpty else { return nil }
        return L10n.text(
            "写入信息超过同步长度限制，已保留在本机。请缩短作者、邮箱、网站或版权内容后重试。"
        )
    }

    private func nextLocalRetryDate(after failureDate: Date = Date()) -> Date {
        consecutiveLocalFailureCount = min(
            consecutiveLocalFailureCount + 1,
            CloudSyncService.fallbackAutomaticRetryIntervals.count
        )
        return failureDate.addingTimeInterval(
            Self.localRetryDelay(
                forConsecutiveFailureCount: consecutiveLocalFailureCount
            )
        )
    }

    private func beginStage(_ stage: SyncStage, worker taskID: UUID?) {
        guard let taskID, workerID == taskID else { return }
        activeStage = stage
        activeStageWorkerID = taskID
        activeStageStartedAt = Date()
        logger.info("Private metadata sync stage started: \(stage.rawValue, privacy: .public)")
    }

    private func finishStage(
        _ stage: SyncStage,
        worker taskID: UUID?,
        outcome: String,
        error: Error? = nil
    ) {
        guard let taskID,
              workerID == taskID,
              activeStageWorkerID == taskID,
              activeStage == stage else { return }
        let elapsed = max(0, Date().timeIntervalSince(activeStageStartedAt ?? Date()))
        if let error {
            let nsError = error as NSError
            if nsError.domain == CKErrorDomain {
                logger.error(
                    "Private metadata sync stage failed: \(stage.rawValue, privacy: .public), elapsed \(elapsed, privacy: .public) seconds, CKError code \(nsError.code, privacy: .public)"
                )
            } else {
                let errorType = String(reflecting: type(of: error))
                logger.error(
                    "Private metadata sync stage failed: \(stage.rawValue, privacy: .public), elapsed \(elapsed, privacy: .public) seconds, error type \(errorType, privacy: .public)"
                )
            }
        } else {
            logger.info(
                "Private metadata sync stage \(outcome, privacy: .public): \(stage.rawValue, privacy: .public), elapsed \(elapsed, privacy: .public) seconds"
            )
        }
        activeStage = nil
        activeStageWorkerID = nil
        activeStageStartedAt = nil
    }

    private func logTimeout(_ source: String, worker taskID: UUID?) {
        guard let taskID, workerID == taskID else { return }
        let elapsed = max(0, Date().timeIntervalSince(activeStageStartedAt ?? Date()))
        logger.error(
            "Private metadata sync \(source, privacy: .public) timeout at stage \(self.activeStage?.rawValue ?? "unknown", privacy: .public), elapsed \(elapsed, privacy: .public) seconds"
        )
    }

    var hasActiveSync: Bool {
        worker != nil
    }

    var nextAutomaticRetryDate: Date? {
        automaticRetryDate
    }

    /// Fence new metadata writes before the storage-mode transaction suspends.
    /// Cancelling a worker does not prove that an already dispatched CloudKit
    /// save has stopped; waitForInFlightSavesToSettle observes its final reply.
    func beginLocalOnlyTransition() -> LocalOnlyTransitionLease {
        let lease = LocalOnlyTransitionLease(id: UUID())
        localOnlyTransitionLeases.insert(lease)
        if worker != nil || workPending || debounceTask != nil {
            deferredAutomaticRefreshPending = true
        }
        debounceTask?.cancel()
        debounceTask = nil
        if worker != nil || workPending || completions.hasOutstandingTickets {
            invalidateWorker(message: nil, schedulesRetry: false)
        }
        return lease
    }

    func waitForInFlightSavesToSettle(
        _ lease: LocalOnlyTransitionLease,
        timeout: TimeInterval = 30
    ) async -> Bool {
        guard localOnlyTransitionLeases.contains(lease) else { return false }
        let delay = timeout.isFinite ? min(max(timeout, 0), 300) : 30
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        while inFlightSaveCount > 0 {
            guard localOnlyTransitionLeases.contains(lease),
                  !Task.isCancelled,
                  ContinuousClock.now < deadline else { return false }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                return false
            }
        }
        return localOnlyTransitionLeases.contains(lease) && !Task.isCancelled
    }

    func endLocalOnlyTransition(_ lease: LocalOnlyTransitionLease) {
        guard localOnlyTransitionLeases.remove(lease) != nil,
              localOnlyTransitionLeases.isEmpty else { return }
        guard settings.locationStorageMode.usesICloud,
              deferredAutomaticRefreshPending else { return }
        deferredAutomaticRefreshPending = false
        scheduleDebouncedRefresh()
    }

    var userInitiatedRetryWaitMessage: String? {
        guard let retryDate = serverRetryNotBefore,
              retryDate > Date() else { return nil }
        return retryWaitMessage(for: retryDate)
    }

    @discardableResult
    func refresh(
        automaticRefreshDeferralLease: AutomaticRefreshDeferralLease? = nil
    ) async -> Bool {
        guard settings.locationStorageMode.usesICloud else { return false }
        guard mayStartExplicitRefresh(
            ownedBy: automaticRefreshDeferralLease
        ) else {
            deferredAutomaticRefreshPending = true
            return false
        }
        guard let ticket = enqueueExplicitRefreshTicket() else {
            return false
        }
        return await waitForCompletion(ticket)
    }

    private func enqueueExplicitRefreshTicket() -> UInt64? {
        if waitForServerRetryIfNeeded() {
            return nil
        }
        retryTask?.cancel()
        retryTask = nil
        automaticRetryDate = nil
        userPauseUntil = nil
        debounceTask?.cancel()
        debounceTask = nil
        deferredAutomaticRefreshPending = false
        return enqueueRefresh(awaitsCompletion: true)
    }

    /// Returns whether another CloudKit subsystem may safely start. It is
    /// deliberately not the save result: a completed ticket still returns
    /// false while metadata has queued work, backoff, or a server deadline.
    @discardableResult
    func refreshForLifecycle(
        timeout: TimeInterval = MetadataCloudSyncService.lifecycleRefreshTimeout,
        automaticRefreshDeferralLease: AutomaticRefreshDeferralLease? = nil,
        recoversLocalBackoff: Bool = false
    ) async -> Bool {
        guard settings.locationStorageMode.usesICloud else { return false }
        // An in-flight pass already owns a current read. A second lifecycle
        // ticket would leave another full pass queued after its 8-second UI
        // waiter expires, even when no metadata changed.
        guard worker == nil else { return false }
        guard mayStartExplicitRefresh(
            ownedBy: automaticRefreshDeferralLease
        ) else {
            deferredAutomaticRefreshPending = true
            return false
        }
        // Passive maintenance keeps local backoff. An app activation may
        // retry it, but never overrides a pause made in the current session.
        guard userPauseUntil.map({ $0 > Date() }) != true else { return false }
        guard retryTask == nil || recoversLocalBackoff else { return false }
        guard let ticket = enqueueExplicitRefreshTicket() else {
            return false
        }
        let owningWorkerID = workerID
        let gate = ICloudInteractionDeadlineGate<Bool>()
        Task { @MainActor [weak self] in
            guard let self else {
                gate.resolve(.completed(false))
                return
            }
            _ = await self.waitForCompletion(ticket)
            gate.resolve(
                .completed(self.canYieldCloudKitAfterLifecycleTicket())
            )
        }
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(timeout * 1_000_000_000)
                )
            } catch {
                return
            }
            guard let self, !gate.isResolved else { return }
            if self.completions.result(for: ticket) != nil {
                return
            }
            guard self.workerID == owningWorkerID,
                  self.completions.isOutstanding(ticket) else {
                // A stopped worker may already have settled and consumed this
                // ticket before its old timer resumes. Never stop its successor.
                self.cancelCompletionWaiter(ticket)
                gate.resolve(.timedOut)
                return
            }
            // Eight seconds bounds startup waiting, not CloudKit's network
            // request. Keep a healthy slow save alive under its own request
            // and worker deadlines; the arbiter still serializes its peers.
            self.cancelCompletionWaiter(ticket)
            gate.resolve(.timedOut)
        }

        switch await gate.wait() {
        case .completed(let canYieldCloudKit):
            return canYieldCloudKit
        case .timedOut:
            return false
        }
    }

    /// Recheck on launch/activation even when an earlier automatic attempt
    /// failed. The explicit-ticket gate retains authoritative server limits.
    @discardableResult
    func refreshForAppActivation(
        timeout: TimeInterval = MetadataCloudSyncService.lifecycleRefreshTimeout,
        automaticRefreshDeferralLease: AutomaticRefreshDeferralLease? = nil,
        now: Date = Date()
    ) async -> Bool {
        guard settings.locationStorageMode.usesICloud, worker == nil else {
            return false
        }
        let recoversLocalBackoff = CloudAutomaticRefreshPolicy
            .shouldRecoverOnAppActivation(
                now: now,
                lastActivation: lastAppActivationRefreshDate,
                userPause: userPauseUntil
            )
        if recoversLocalBackoff { lastAppActivationRefreshDate = now }
        return await refreshForLifecycle(
            timeout: timeout,
            automaticRefreshDeferralLease: automaticRefreshDeferralLease,
            recoversLocalBackoff: recoversLocalBackoff
        )
    }

    private func canYieldCloudKitAfterLifecycleTicket() -> Bool {
        !workPending
            && !completions.hasOutstandingTickets
            && retryTask == nil
            && serverRetryNotBefore == nil
            && worker == nil
            && activeBatchThroughGeneration == nil
            && debounceTask == nil
    }

    /// Keeps automatic metadata work out of another CloudKit operation's
    /// critical section. The returned lease lets only that owner settle
    /// metadata first; overlapping owners cannot bypass each other's lock.
    @discardableResult
    func beginAutomaticRefreshDeferral() -> AutomaticRefreshDeferralLease {
        let lease = AutomaticRefreshDeferralLease(id: UUID())
        automaticRefreshDeferralLeases.insert(lease)
        if debounceTask != nil {
            deferredAutomaticRefreshPending = true
        }
        debounceTask?.cancel()
        debounceTask = nil
        return lease
    }

    func endAutomaticRefreshDeferral(_ lease: AutomaticRefreshDeferralLease) {
        guard automaticRefreshDeferralLeases.remove(lease) != nil else {
            return
        }
        guard automaticRefreshDeferralLeases.isEmpty,
              deferredAutomaticRefreshPending else { return }
        deferredAutomaticRefreshPending = false
        guard settings.locationStorageMode.usesICloud else { return }
        scheduleDebouncedRefresh()
    }

    private func mayStartExplicitRefresh(
        ownedBy lease: AutomaticRefreshDeferralLease?
    ) -> Bool {
        if automaticRefreshDeferralLeases.isEmpty {
            return lease == nil
        }
        guard let lease else { return false }
        return automaticRefreshDeferralLeases.count == 1
            && automaticRefreshDeferralLeases.contains(lease)
    }

    /// The settings-screen wait is shorter than a real CloudKit request.
    /// Ending that wait leaves a healthy worker and its completion ticket
    /// intact, so a slow response can still finish without starting over.
    @discardableResult
    func refreshForUserInteraction(
        timeout: TimeInterval = CloudSyncService.userInitiatedSyncTimeout,
        automaticRefreshDeferralLease: AutomaticRefreshDeferralLease? = nil
    ) async -> Bool {
        let result = await refreshResultForUserInteraction(
            timeout: timeout,
            automaticRefreshDeferralLease: automaticRefreshDeferralLease
        )
        return result.succeeded
    }

    func refreshResultForUserInteraction(
        timeout: TimeInterval = CloudSyncService.userInitiatedSyncTimeout,
        automaticRefreshDeferralLease: AutomaticRefreshDeferralLease? = nil
    ) async -> UserInteractionResult {
        guard settings.locationStorageMode.usesICloud else {
            return .failed(L10n.text("仅本机时不同步"))
        }
        guard !Task.isCancelled else {
            return .failed(L10n.text("同步已暂停，将稍后重试"))
        }
        guard mayStartExplicitRefresh(
            ownedBy: automaticRefreshDeferralLease
        ) else {
            deferredAutomaticRefreshPending = true
            return .failed(
                L10n.text("另一个 iCloud 同步正在进行，请稍后重试。")
            )
        }
        let startingAccountGeneration = accountGeneration
        guard let ticket = enqueueExplicitRefreshTicket() else {
            return .failed(
                userFacingFailureMessage
                    ?? L10n.text(
                        "未能完成 iCloud 同步，请检查 iCloud 登录与网络后重试。"
                    )
            )
        }
        userInteractionGeneration &+= 1
        let interactionGeneration = userInteractionGeneration
        let owningWorkerID = workerID
        let gate = ICloudInteractionDeadlineGate<UserInteractionResult>()
        let operationTask = Task { @MainActor [weak self] in
            guard let self else {
                gate.resolve(
                    .completed(
                        .failed(
                            L10n.text("未能完成 iCloud 同步，请检查 iCloud 登录与网络后重试。")
                        )
                    )
                )
                return
            }
            let succeeded = await self.waitForCompletion(ticket)
            let result = Self.userInteractionResult(
                succeeded: succeeded,
                startingAccountGeneration: startingAccountGeneration,
                currentAccountGeneration: self.accountGeneration,
                failureMessage: self.userFacingFailureMessage
            )
            gate.resolve(.completed(result))
        }
        gate.installCancellation {
            operationTask.cancel()
        }
        let delay = timeout.isFinite
            ? min(max(timeout, 0.001), 300)
            : CloudSyncService.userInitiatedSyncTimeout
        let deadlineTask = Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                try await self.workerProgressWatchdog.waitForInactivity(timeout: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled, !gate.isResolved else { return }
            if self?.completions.result(for: ticket) != nil {
                // The worker has settled this exact ticket. Its continuation
                // will resolve the gate on the main actor without converting
                // a completed operation into a timeout.
                return
            }
            if let self,
               self.userInteractionGeneration == interactionGeneration,
               self.workerID == owningWorkerID,
               self.completions.isOutstanding(ticket) {
                self.logger.info(
                    "Private metadata sync UI wait ended; worker continues at stage \(self.activeStage?.rawValue ?? "unknown", privacy: .public)"
                )
                // Resolving the gate clears its cancellation closure. The
                // original completion task keeps this ticket until the same
                // worker succeeds, fails, or is explicitly stopped.
                gate.resolve(.completed(.continuing))
            } else {
                // A newer request or explicit stop owns the worker now. Only
                // abandon this old ticket, never the replacement sync.
                gate.cancelPendingOperation()
                self?.cancelCompletionWaiter(ticket)
                gate.resolve(.timedOut)
            }
        }

        defer {
            deadlineTask.cancel()
            gate.cancelPendingOperation()
        }
        let outcome = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            Task { @MainActor [weak self] in
                gate.cancelPendingOperation()
                self?.cancelCompletionWaiter(ticket)
                gate.resolve(
                    .completed(.failed(L10n.text("同步已暂停，将稍后重试")))
                )
            }
        })
        guard !Task.isCancelled else {
            return .failed(L10n.text("同步已暂停，将稍后重试"))
        }
        switch outcome {
        case .completed(let result):
            return result
        case .timedOut:
            return .timedOut(
                L10n.text(
                    "写入信息的 iCloud 同步响应超时，稍后将自动重试。"
                )
            )
        }
    }

    static func userInteractionResult(
        succeeded: Bool,
        startingAccountGeneration: UInt64,
        currentAccountGeneration: UInt64,
        failureMessage: String?
    ) -> UserInteractionResult {
        if startingAccountGeneration != currentAccountGeneration {
            return .failed(
                L10n.text("iCloud 账户已变化，已停止本次同步")
            )
        }
        if succeeded { return .succeeded }
        return .failed(
            failureMessage
                ?? L10n.text(
                    "未能完成 iCloud 同步，请检查 iCloud 登录与网络后重试。"
                )
        )
    }

    func flushBeforeBackgrounding() {
        guard settings.locationStorageMode.usesICloud else { return }
        guard automaticRefreshDeferralLeases.isEmpty else {
            deferredAutomaticRefreshPending = true
            return
        }
        guard !waitForServerRetryIfNeeded() else { return }
        // A queued fallback retry already owns this durable pending edit.
        // Backgrounding must not turn repeated network failures into a tight
        // request loop.
        guard retryTask == nil else { return }
        debounceTask?.cancel()
        debounceTask = nil
        _ = enqueueRefresh(awaitsCompletion: false)
    }

    /// Stop the current metadata owner as well as its waiters. The durable
    /// profile and server Retry-After remain intact for an automatic or manual
    /// retry, and unrelated owners retain their automatic-deferral leases.
    func stopActiveSyncForUserRequest() {
        userRequestStopGeneration &+= 1
        guard hasActiveSync || workPending || debounceTask != nil
                || completions.hasOutstandingTickets
                || deferredAutomaticRefreshPending else { return }
        debounceTask?.cancel()
        debounceTask = nil
        userPauseUntil = Date().addingTimeInterval(CloudSyncService.fallbackAutomaticRetryInterval)
        invalidateWorker(
            message: L10n.text("同步已暂停，将稍后重试"),
            schedulesRetry: true
        )
    }

    func requestForegroundRefreshIfNeeded(now: Date = Date()) {
        guard settings.locationStorageMode.usesICloud,
              backend != nil, automaticRefreshDeferralLeases.isEmpty,
              retryTask == nil, debounceTask == nil else { return }
        // Permanent account/permission errors require an account change or
        // explicit action; passive polling must not reopen them.
        if case .unavailable = status { return }
        guard CloudAutomaticRefreshPolicy.shouldRefresh(
            now: now, lastPull: lastSuccessfulRefreshDate,
            lastAttempt: lastAutomaticAttemptDate, hasWorker: worker != nil,
            hasDeferredDemand: false
        ), !waitForServerRetryIfNeeded(now: now) else { return }
        _ = enqueueRefresh(awaitsCompletion: false)
    }

    func networkDidRecover(now: Date = Date()) {
        guard settings.locationStorageMode.usesICloud,
              backend != nil, worker == nil,
              let retryDate = CloudAutomaticRefreshPolicy.recoveredRetryDate(
                now: now, retryDate: automaticRetryDate,
                enforcesServerNotBefore: serverRetryNotBefore.map { $0 > now } ?? false,
                userPause: userPauseUntil, lastAttempt: lastAutomaticAttemptDate
              ) else { return }
        scheduleRetry(at: retryDate, expectedGeneration: accountGeneration,
                      enforcesServerNotBefore: false)
    }

    private func scheduleDebouncedRefresh() {
        guard settings.locationStorageMode.usesICloud else { return }
        guard localOnlyTransitionLeases.isEmpty else {
            deferredAutomaticRefreshPending = true
            return
        }
        guard automaticRefreshDeferralLeases.isEmpty else {
            deferredAutomaticRefreshPending = true
            return
        }
        guard !waitForServerRetryIfNeeded() else { return }
        // Keep the existing automatic backoff while edits continue. The
        // profile remains durable in AppSettings and the scheduled pass will
        // upload the newest merged snapshot.
        guard retryTask == nil else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(Self.debounceInterval * 1_000_000_000)
                )
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            guard !self.waitForServerRetryIfNeeded(),
                  self.retryTask == nil else { return }
            _ = self.enqueueRefresh(awaitsCompletion: false)
        }
    }

    @discardableResult
    private func enqueueRefresh(awaitsCompletion: Bool) -> UInt64 {
        let ticket = completions.enqueue(
            awaitsCompletion: awaitsCompletion
        )
        guard localOnlyTransitionLeases.isEmpty else {
            deferredAutomaticRefreshPending = true
            if let generation = completions.beginBatch() {
                settleBatch(through: generation, succeeded: false)
            }
            return ticket
        }
        guard settings.locationStorageMode.usesICloud else {
            if let generation = completions.beginBatch() {
                settleBatch(through: generation, succeeded: false)
            }
            status = .disabled
            return ticket
        }
        workPending = true
        startWorkerIfNeeded()
        return ticket
    }

    private func waitForCompletion(_ ticket: UInt64) async -> Bool {
        if let result = completions.takeResult(for: ticket) {
            return result
        }
        if Task.isCancelled {
            completions.cancel(ticket: ticket)
            return false
        }
        startWorkerIfNeeded()
        let result = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if let settled = completions.result(for: ticket) {
                    continuation.resume(returning: settled)
                } else if Task.isCancelled {
                    completions.cancel(ticket: ticket)
                    continuation.resume(returning: false)
                } else {
                    completionWaiters[ticket] = continuation
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelCompletionWaiter(ticket)
            }
        })
        _ = completions.takeResult(for: ticket)
        return result
    }

    private func cancelCompletionWaiter(_ ticket: UInt64) {
        completions.cancel(ticket: ticket)
        completionWaiters.removeValue(forKey: ticket)?.resume(
            returning: false
        )
    }

    private func settleBatch(
        through generation: UInt64,
        succeeded: Bool
    ) {
        completions.finishBatch(
            through: generation,
            succeeded: succeeded
        )
        let settledTickets = completionWaiters.keys.filter {
            $0 <= generation && completions.result(for: $0) != nil
        }
        for ticket in settledTickets {
            guard let result = completions.result(for: ticket) else { continue }
            completionWaiters.removeValue(forKey: ticket)?.resume(
                returning: result
            )
        }
    }

    private func startWorkerIfNeeded() {
        guard settings.locationStorageMode.usesICloud,
              localOnlyTransitionLeases.isEmpty,
              worker == nil, workPending else { return }
        let taskID = UUID()
        workerID = taskID
        worker = Task { @MainActor [weak self] in
            await self?.runWorker(taskID: taskID)
        }
    }

    private func runWorker(taskID: UUID) async {
        defer { finishWorker(taskID: taskID) }

        while workPending, !Task.isCancelled {
            workPending = false
            guard let batchThroughGeneration = completions.beginBatch() else {
                continue
            }
            activeBatchThroughGeneration = batchThroughGeneration
            let expectedGeneration = accountGeneration
            status = .syncing
            lastAutomaticAttemptDate = Date()
            let outcome = await performOnePass(
                expectedGeneration: expectedGeneration
            )
            guard workerID == taskID,
                  expectedGeneration == accountGeneration else { return }
            workerProgressWatchdog.stop()
            activeBatchThroughGeneration = nil

            switch outcome {
            case .success:
                consecutiveLocalFailureCount = 0
                automaticRetryDate = nil
                lastSuccessfulRefreshDate = Date()
                status = .success(Date())
                settleBatch(
                    through: batchThroughGeneration,
                    succeeded: true
                )
            case .partialSuccess(let message):
                consecutiveLocalFailureCount = 0
                automaticRetryDate = nil
                lastSuccessfulRefreshDate = Date()
                status = .unavailable(message)
                settleBatch(
                    through: batchThroughGeneration,
                    succeeded: false
                )
            case .failure(
                let message,
                let retryAt,
                let enforcesServerNotBefore
            ):
                status = .unavailable(message)
                if let retryAt {
                    scheduleRetry(
                        at: retryAt,
                        expectedGeneration: expectedGeneration,
                        enforcesServerNotBefore: enforcesServerNotBefore
                    )
                }
                settleBatch(
                    through: batchThroughGeneration,
                    succeeded: false
                )
                failPendingRefreshes()
                return
            case .superseded:
                status = .unavailable(
                    L10n.text("同步暂时中断，将自动重试")
                )
                scheduleRetry(
                    at: Date().addingTimeInterval(
                        CloudSyncService.fallbackAutomaticRetryInterval
                    ),
                    expectedGeneration: expectedGeneration,
                    enforcesServerNotBefore: false
                )
                settleBatch(
                    through: batchThroughGeneration,
                    succeeded: false
                )
                failPendingRefreshes()
                return
            }
        }
    }

    private func finishWorker(taskID: UUID) {
        guard workerID == taskID else { return }
        workerProgressWatchdog.stop()
        activeStage = nil
        activeStageWorkerID = nil
        activeStageStartedAt = nil
        worker = nil
        workerID = nil
        activeBatchThroughGeneration = nil
        if workPending {
            startWorkerIfNeeded()
        }
    }

    private func failPendingRefreshes() {
        if let pendingThroughGeneration = completions.beginBatch() {
            settleBatch(
                through: pendingThroughGeneration,
                succeeded: false
            )
        }
        workPending = false
    }

    private func invalidateWorker(
        message: String?,
        schedulesRetry: Bool,
        countsAsLocalFailure: Bool = false
    ) {
        // Invalidate UI timers synchronously with Stop, before cancellation
        // continuations run and before the user can start another request.
        userInteractionGeneration &+= 1
        let staleWorker = worker
        workerProgressWatchdog.stop()
        worker = nil
        workerID = nil
        activeStage = nil
        activeStageWorkerID = nil
        activeStageStartedAt = nil
        if let activeBatchThroughGeneration {
            settleBatch(
                through: activeBatchThroughGeneration,
                succeeded: false
            )
        }
        activeBatchThroughGeneration = nil
        failPendingRefreshes()
        staleWorker?.cancel()
        if let message {
            status = .unavailable(message)
        }
        if schedulesRetry {
            scheduleRetry(
                at: countsAsLocalFailure
                    ? nextLocalRetryDate()
                    : Date().addingTimeInterval(
                        CloudSyncService.fallbackAutomaticRetryInterval
                    ),
                expectedGeneration: accountGeneration,
                enforcesServerNotBefore: false
            )
        }
    }

    /// Queued work and stalled requests remain bounded. Successful account,
    /// fetch and save responses renew the inactivity deadline for this owner.
    private func armWorkerDeadline(taskID: UUID) {
        let delay = workerTimeout.isFinite
            ? min(max(workerTimeout, 0.001), 300)
            : CloudSyncService.visibleSyncTimeout
        workerProgressWatchdog.start(generation: accountGeneration, timeout: .seconds(delay)) { [weak self] in
            guard let self, self.workerID == taskID else { return }
            self.logTimeout("worker", worker: taskID)
            self.invalidateWorker(
                message: L10n.text("写入信息的 iCloud 同步响应超时，稍后将自动重试。"),
                schedulesRetry: true,
                countsAsLocalFailure: true
            )
        }
    }

    private func performRequest<Value>(
        expectedGeneration: UInt64,
        stage: SyncStage,
        accountScope: String? = nil,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard settings.locationStorageMode.usesICloud,
              localOnlyTransitionLeases.isEmpty,
              expectedGeneration == accountGeneration else {
            throw CancellationError()
        }
        try requireServerRetryDeadline(for: accountScope)
        let owningWorkerID = workerID
        beginStage(stage, worker: owningWorkerID)
        var stageError: Error?
        defer {
            finishStage(
                stage,
                worker: owningWorkerID,
                outcome: stageError == nil ? "completed" : "failed",
                error: stageError
            )
        }
        let value: Value
        do {
            value = try await ICloudRequestDeadline.run(
                timeout: requestTimeout,
                onLateFailure: { [weak self] error in
                    guard let self,
                          self.accountGeneration == expectedGeneration,
                          let interval = CloudSyncService.retryAfterInterval(for: error)
                    else { return }
                    let date = Date().addingTimeInterval(interval)
                    // An abandoned request can still carry an authoritative
                    // Retry-After. Preserve it only for its original identity.
                    self.operationArbiter.deferServerRequests(until: date, for: accountScope)
                    if let accountScope {
                        let previous = self.settings.privateMetadataCloudRetryNotBefore(
                            for: accountScope
                        )
                        self.settings.setPrivateMetadataCloudRetryNotBefore(
                            max(previous ?? date, date), for: accountScope
                        )
                    }
                    guard accountScope == nil || accountScope == self.activeAccountScope
                    else { return }
                    // Do not reschedule or settle a newer worker from an old
                    // callback. Its existing retry wake checks this deadline;
                    // future passes also consult the shared arbiter.
                    self.serverRetryNotBefore = max(
                        self.serverRetryNotBefore ?? date, date
                    )
                },
                operation: {
                    try Task.checkCancellation()
                    guard self.settings.locationStorageMode.usesICloud,
                          self.localOnlyTransitionLeases.isEmpty,
                          expectedGeneration == self.accountGeneration else {
                        throw CancellationError()
                    }
                    // The request task starts on a later actor turn. A peer's
                    // abandoned request may establish Retry-After in between.
                    try self.requireServerRetryDeadline(for: accountScope)
                    return try await operation()
                }
            )
        } catch {
            stageError = error
            // The request deadline and CloudKit's own network failure share
            // CKError.networkFailure. Keep this log honest about both cases.
            if let cloudError = error as? CKError,
               cloudError.code == .networkFailure {
                logger.error(
                    "Private metadata request timed out or network failed at stage \(stage.rawValue, privacy: .public)"
                )
            }
            throw error
        }
        do {
            try Task.checkCancellation()
            guard settings.locationStorageMode.usesICloud,
                  localOnlyTransitionLeases.isEmpty,
                  expectedGeneration == accountGeneration else {
                throw CancellationError()
            }
            if workerID == owningWorkerID, accountGeneration == expectedGeneration {
                workerProgressWatchdog.recordProgress(generation: expectedGeneration)
            }
            return value
        } catch {
            stageError = error
            throw error
        }
    }

    private func requireServerRetryDeadline(for accountScope: String?) throws {
        let now = Date()
        let localDeadline = accountScope == nil || accountScope == activeAccountScope
            ? serverRetryNotBefore : nil
        // Before identity is known, consult only this session's unscoped
        // deadline. Once resolved, include that account's shared ledger too.
        let sharedDeadline = operationArbiter.serverRetryNotBefore(
            for: accountScope, now: now
        )
        // A location request can finish late while this metadata pass is reading.
        // Recheck both owners' deadlines before every subsequent framework call.
        if let retryDate = [localDeadline, sharedDeadline]
            .compactMap({ $0 }).filter({ $0 > now }).max() {
            throw NSError(
                domain: CKErrorDomain,
                code: CKError.serviceUnavailable.rawValue,
                userInfo: [CKErrorRetryAfterKey: retryDate.timeIntervalSince(now)]
            )
        }
    }

    private func handleStorageModeChange() {
        let usesICloud = settings.locationStorageMode.usesICloud
        guard usesICloud != storageModeUsesICloud else { return }
        storageModeUsesICloud = usesICloud
        consecutiveLocalFailureCount = 0
        guard !usesICloud else {
            status = .idle
            scheduleDebouncedRefresh()
            return
        }

        // The saved profile remains on this device. Cancel active and queued
        // CloudKit work without scheduling the user-stop retry.
        accountGeneration &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        automaticRetryDate = nil
        userPauseUntil = nil
        deferredAutomaticRefreshPending = false
        invalidateWorker(message: nil, schedulesRetry: false)
        status = .disabled
    }

    private func handleAccountChange() {
        accountGeneration &+= 1
        consecutiveLocalFailureCount = 0
        operationArbiter.serviceObservedAccountChange()
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        automaticRetryDate = nil
        userPauseUntil = nil
        lastSuccessfulRefreshDate = nil
        serverRetryNotBefore = nil
        activeAccountScope = nil
        // A pre-identity deadline cannot be attributed to the replacement
        // account. Account-scoped deadlines remain keyed for the original
        // account and are reconsidered only if that exact owner returns.
        settings.setPrivateMetadataCloudContainerRetryNotBefore(nil)
        invalidateWorker(
            message: nil,
            schedulesRetry: false
        )
        guard settings.locationStorageMode.usesICloud else {
            status = .disabled
            return
        }
        settings.restartPrivateMetadataCloudAccountChange()
        if !automaticRefreshDeferralLeases.isEmpty {
            deferredAutomaticRefreshPending = true
        } else {
            _ = enqueueRefresh(awaitsCompletion: false)
        }
    }

    private func performOnePass(
        expectedGeneration: UInt64
    ) async -> PassOutcome {
        guard settings.locationStorageMode.usesICloud else { return .superseded }
        guard let backend else {
            return .failure(
                message: L10n.text("本地体验版未启用 iCloud"),
                retryAt: nil,
                enforcesServerNotBefore: false
            )
        }
        var cloudOperationLease: ICloudOperationArbiter.Lease?
        defer {
            if let cloudOperationLease {
                operationArbiter.release(cloudOperationLease)
            }
        }
        do {
            let owningWorkerID = workerID
            beginStage(.waitingForCloudLease, worker: owningWorkerID)
            let acquisition = await operationArbiter.acquire()
            let acquisitionOutcome: String
            switch acquisition {
            case .acquired: acquisitionOutcome = "acquired"
            case .deferred: acquisitionOutcome = "deferred"
            case .cancelled: acquisitionOutcome = "cancelled"
            }
            finishStage(
                .waitingForCloudLease,
                worker: owningWorkerID,
                outcome: acquisitionOutcome
            )
            switch acquisition {
            case .acquired(let lease):
                cloudOperationLease = lease
                // Time spent waiting behind the location worker is not a
                // stalled metadata network request. Keep our FIFO place and
                // start the inactivity watchdog only after acquiring it.
                if let owningWorkerID,
                   workerID == owningWorkerID,
                   !Task.isCancelled {
                    armWorkerDeadline(taskID: owningWorkerID)
                }
            case .deferred(let accountScope, let retryDate):
                activeAccountScope = accountScope
                return .failure(
                    message: retryWaitMessage(for: retryDate),
                    retryAt: retryDate,
                    enforcesServerNotBefore: true
                )
            case .cancelled:
                throw CancellationError()
            }
            try Task.checkCancellation()
            settings.beginPrivateMetadataCloudAccountChange()
            let accountStatus = try await performRequest(
                expectedGeneration: expectedGeneration,
                stage: .accountStatus
            ) { try await backend.accountStatus() }
            try Task.checkCancellation()
            guard expectedGeneration == accountGeneration else {
                return .superseded
            }
            guard accountStatus == .available else {
                if accountStatus == .noAccount {
                    settings.resolvePrivateMetadataCloudNoAccount()
                }
                return .failure(
                    message: Self.userFacingMessage(
                        for: accountStatus
                    ),
                    retryAt: retryDate(for: accountStatus),
                    enforcesServerNotBefore: false
                )
            }
            let userRecordID = try await performRequest(
                expectedGeneration: expectedGeneration,
                stage: .userRecordID
            ) { try await backend.userRecordID() }
            try Task.checkCancellation()
            guard expectedGeneration == accountGeneration else {
                return .superseded
            }

            let resolvedContainerIdentifier = backend.containerIdentifier
                ?? Bundle.main.bundleIdentifier
                ?? CloudSyncService.cloudKitContainerIdentifier
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: resolvedContainerIdentifier,
                userRecordName: userRecordID.recordName,
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            guard let cloudOperationLease else {
                throw CancellationError()
            }
            switch operationArbiter.bind(
                cloudOperationLease,
                to: accountScope
            ) {
            case .authorized:
                break
            case .deferred(let retryDate):
                activeAccountScope = accountScope
                return .failure(
                    message: retryWaitMessage(for: retryDate),
                    retryAt: retryDate,
                    enforcesServerNotBefore: true
                )
            case .invalidLease:
                throw CancellationError()
            }
            activeAccountScope = accountScope
            if let retryDate = persistedServerRetry(
                for: accountScope,
                now: Date()
            ) {
                serverRetryNotBefore = retryDate
                operationArbiter.deferServerRequests(
                    until: retryDate,
                    for: accountScope
                )
                return .failure(
                    message: retryWaitMessage(for: retryDate),
                    retryAt: retryDate,
                    enforcesServerNotBefore: true
                )
            }
            guard let localState = settings.privateMetadataCloudState(
                for: accountScope
            ) else { return .superseded }

            try await reconcile(
                localState: localState,
                backend: backend,
                expectedGeneration: expectedGeneration
            )
            retryTask?.cancel()
            retryTask = nil
            serverRetryNotBefore = nil
            settings.setPrivateMetadataCloudRetryNotBefore(
                nil,
                for: accountScope
            )
            settings.setPrivateMetadataCloudContainerRetryNotBefore(nil)
            if let message = localMetadataLengthMessage {
                return .partialSuccess(message: message)
            }
            return .success
        } catch is CancellationError {
            return .superseded
        } catch {
            // An old account operation may ignore task cancellation and fail
            // after CKAccountChanged has already admitted the new account.
            // Its server deadline belongs to the abandoned account and must
            // never throttle the replacement account through the shared
            // CloudKit arbiter.
            guard expectedGeneration == accountGeneration else {
                return .superseded
            }
            logger.error(
                "Private metadata sync failed: \(String(describing: error), privacy: .private)"
            )
            let retryAt = retryDate(for: error)
            let enforcesServerNotBefore =
                CloudSyncService.retryAfterInterval(for: error) != nil
            if enforcesServerNotBefore, let retryAt {
                operationArbiter.deferServerRequests(
                    until: retryAt,
                    for: activeAccountScope
                )
            }
            return .failure(
                message: Self.userFacingMessage(for: error),
                retryAt: retryAt,
                enforcesServerNotBefore: enforcesServerNotBefore
            )
        }
    }

    private func retryDate(for accountStatus: CKAccountStatus) -> Date? {
        guard CloudSyncService.deferredRetryDate(
            after: Date(),
            accountStatus: accountStatus
        ) != nil else { return nil }
        return nextLocalRetryDate()
    }

    private func retryDate(for error: Error) -> Date? {
        if let date = CloudSyncService.deferredRetryDate(
            after: Date(),
            error: error
        ) {
            return CloudSyncService.retryAfterInterval(for: error) == nil
                ? nextLocalRetryDate()
                : date
        }
        guard let syncError = error as? MetadataSyncError else { return nil }
        switch syncError {
        case .invalidPayload:
            return nil
        case .missingCloudKitResult, .conflictDidNotConverge:
            return nextLocalRetryDate()
        }
    }

    static func userFacingMessage(for accountStatus: CKAccountStatus) -> String {
        switch accountStatus {
        case .available:
            return L10n.text("iCloud 已就绪")
        case .noAccount:
            return L10n.text("同步失败：请先在系统设置中登录 iCloud")
        case .restricted:
            return L10n.text("同步失败：当前 Apple 账户无法使用此应用的 iCloud 同步。")
        case .couldNotDetermine, .temporarilyUnavailable:
            return L10n.text("同步暂时不可用，iCloud 稍后会恢复")
        @unknown default:
            return L10n.text("iCloud 账户不可用")
        }
    }

    static func userFacingMessage(for error: Error) -> String {
        if let syncError = error as? MetadataSyncError {
            return syncError.localizedDescription
        }
        return CloudSyncService.userFacingMessage(for: error)
    }

    private func waitForServerRetryIfNeeded(now: Date = Date()) -> Bool {
        guard let retryDate = serverRetryNotBefore else { return false }
        guard retryDate > now else {
            serverRetryNotBefore = nil
            if let activeAccountScope {
                settings.setPrivateMetadataCloudRetryNotBefore(
                    nil,
                    for: activeAccountScope
                )
            }
            settings.setPrivateMetadataCloudContainerRetryNotBefore(nil)
            return false
        }
        status = .unavailable(
            userInitiatedRetryWaitMessage
                ?? L10n.text("同步暂时不可用，iCloud 稍后会恢复")
        )
        if retryTask == nil {
            scheduleRetry(
                at: retryDate,
                expectedGeneration: accountGeneration,
                enforcesServerNotBefore: true
            )
        }
        return true
    }

    private func scheduleRetry(
        at date: Date,
        expectedGeneration: UInt64,
        enforcesServerNotBefore: Bool
    ) {
        guard settings.locationStorageMode.usesICloud,
              expectedGeneration == accountGeneration else { return }
        let effectiveDate: Date
        if enforcesServerNotBefore {
            effectiveDate = max(
                serverRetryNotBefore ?? date,
                date
            )
            serverRetryNotBefore = effectiveDate
            operationArbiter.deferServerRequests(
                until: effectiveDate,
                for: activeAccountScope
            )
            if let activeAccountScope {
                settings.setPrivateMetadataCloudRetryNotBefore(
                    effectiveDate,
                    for: activeAccountScope
                )
            } else {
                settings.setPrivateMetadataCloudContainerRetryNotBefore(
                    effectiveDate
                )
            }
        } else if let serverRetryNotBefore {
            effectiveDate = max(serverRetryNotBefore, date)
        } else {
            effectiveDate = date
        }
        automaticRetryDate = effectiveDate
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            let delay = Self.boundedRetrySleepDelay(
                until: effectiveDate,
                now: Date()
            )
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000)
                )
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  expectedGeneration == self.accountGeneration else { return }
            self.retryTask = nil
            self.automaticRetryDate = nil
            if let serverRetryNotBefore = self.serverRetryNotBefore,
               serverRetryNotBefore > Date() {
                self.scheduleRetry(
                    at: serverRetryNotBefore,
                    expectedGeneration: expectedGeneration,
                    enforcesServerNotBefore: true
                )
                return
            }
            if effectiveDate > Date() {
                self.scheduleRetry(
                    at: effectiveDate,
                    expectedGeneration: expectedGeneration,
                    enforcesServerNotBefore: enforcesServerNotBefore
                )
                return
            }
            if self.serverRetryNotBefore.map({ $0 <= Date() }) == true {
                self.serverRetryNotBefore = nil
                if let activeAccountScope = self.activeAccountScope {
                    self.settings.setPrivateMetadataCloudRetryNotBefore(
                        nil,
                        for: activeAccountScope
                    )
                }
                self.settings
                    .setPrivateMetadataCloudContainerRetryNotBefore(nil)
            }
            if !self.automaticRefreshDeferralLeases.isEmpty {
                self.deferredAutomaticRefreshPending = true
                return
            }
            _ = self.enqueueRefresh(awaitsCompletion: false)
        }
    }

    private func restorePersistedServerRetryIfNeeded(now: Date = Date()) {
        let accountScope = settings.privateMetadataCloudBoundAccountScope
        activeAccountScope = nil
        if let accountScope,
           let retryDate = settings.privateMetadataCloudRetryNotBefore(
                for: accountScope
           ) {
            if retryDate > now {
                // Register the exact account, but leave the live scope unknown.
                // Cold launch must first identify the current account; only a
                // matching account is then stopped before private DB access.
                operationArbiter.deferServerRequests(
                    until: retryDate,
                    for: accountScope
                )
            } else {
                settings.setPrivateMetadataCloudRetryNotBefore(
                    nil,
                    for: accountScope
                )
            }
        }
        // A pre-identity v1 deadline has no trustworthy account owner after a
        // relaunch. Keeping it would let an offline switch inherit another
        // account's throttle. In-process pre-identity deadlines remain enforced
        // by serverRetryNotBefore and the arbiter's session-only gate.
        settings.setPrivateMetadataCloudContainerRetryNotBefore(nil)
    }

    private func persistedServerRetry(
        for accountScope: String?,
        now: Date
    ) -> Date? {
        var candidates: [Date] = []
        if let accountScope,
           let scopedDate = settings.privateMetadataCloudRetryNotBefore(
                for: accountScope
           ) {
            if scopedDate > now {
                candidates.append(scopedDate)
            } else {
                settings.setPrivateMetadataCloudRetryNotBefore(
                    nil,
                    for: accountScope
                )
            }
        }
        if let containerDate = settings
            .privateMetadataCloudContainerRetryNotBefore {
            if containerDate > now {
                candidates.append(containerDate)
            } else {
                settings.setPrivateMetadataCloudContainerRetryNotBefore(nil)
            }
        }
        return candidates.max()
    }

    private func retryWaitMessage(for retryDate: Date) -> String {
        L10n.format(
            "iCloud 要求稍后重试，将于 %@ 自动恢复同步。",
            retryDate.formatted(date: .omitted, time: .shortened)
        )
    }

    private func reconcile(
        localState: MetadataCloudSyncState,
        backend: any MetadataCloudBackend,
        expectedGeneration: UInt64
    ) async throws {
        for _ in 0..<3 {
            try Task.checkCancellation()
            guard expectedGeneration == accountGeneration else {
                throw CancellationError()
            }

            let existingRecord = try await performRequest(
                expectedGeneration: expectedGeneration,
                stage: .fetchRecord,
                accountScope: localState.accountScope
            ) {
                try await backend.fetchRecord(
                    withID: CKRecord.ID(recordName: Self.recordName)
                )
            }
            try Task.checkCancellation()
            guard expectedGeneration == accountGeneration else {
                throw CancellationError()
            }
            let remoteProfile = try existingRecord.map(Self.profile(from:))
            guard let currentLocalState =
                    settings.migrateLegacyPrivateMetadataIfTrusted(
                        accountScope: localState.accountScope,
                        remoteProfile: remoteProfile
                    ) else { throw CancellationError() }

            // Do not create an empty record merely because iCloud is enabled.
            // This leaves a safe migration opportunity for an older local
            // profile once its existing CloudKit account scope is verified.
            if remoteProfile == nil, currentLocalState.profile.isEmpty {
                return
            }
            guard expectedGeneration == accountGeneration else {
                throw CancellationError()
            }
            if let remoteProfile {
                settings.applyPrivateMetadataCloudProfile(
                    remoteProfile,
                    accountScope: currentLocalState.accountScope
                )
            }
            guard let refreshedLocalState = settings.privateMetadataCloudState(
                for: currentLocalState.accountScope
            ) else { throw CancellationError() }
            let oversizedFields = refreshedLocalState.profile.oversizedStringFields
            let uploadableFields = Set(MetadataCloudField.allCases)
                .subtracting(oversizedFields)
            let uploadableProfile = refreshedLocalState.profile.keeping(uploadableFields)
            if remoteProfile == nil, uploadableProfile.isEmpty { return }
            let mergedProfile = MetadataCloudProfile.merged(
                remote: remoteProfile,
                local: uploadableProfile,
                pendingFields: refreshedLocalState.pendingFields.subtracting(oversizedFields)
            )

            guard mergedProfile != remoteProfile else {
                settings.confirmPrivateMetadataCloudSync(
                    mergedProfile,
                    accountScope: currentLocalState.accountScope
                )
                return
            }

            let record = try Self.record(
                profile: mergedProfile,
                existingRecord: existingRecord
            )
            do {
                try await performRequest(
                    expectedGeneration: expectedGeneration,
                    stage: .saveRecord,
                    accountScope: currentLocalState.accountScope
                ) {
                    // This check and count run on MainActor without a
                    // suspension between them. A transition beginning later
                    // must wait for the backend's actual final callback, even
                    // if the request deadline abandons its own await.
                    guard self.localOnlyTransitionLeases.isEmpty,
                          self.settings.locationStorageMode.usesICloud,
                          expectedGeneration == self.accountGeneration else {
                        throw CancellationError()
                    }
                    self.inFlightSaveCount += 1
                    defer { self.inFlightSaveCount -= 1 }
                    try await backend.saveRecord(record)
                }
                try Task.checkCancellation()
                guard expectedGeneration == accountGeneration else {
                    throw CancellationError()
                }
                settings.confirmPrivateMetadataCloudSync(
                    mergedProfile,
                    accountScope: currentLocalState.accountScope
                )
                return
            } catch let error as CKError
                where error.code == .serverRecordChanged
                    && CloudSyncService.retryAfterInterval(for: error) == nil {
                continue
            }
        }
        throw MetadataSyncError.conflictDidNotConverge
    }

    static func record(
        profile: MetadataCloudProfile,
        existingRecord: CKRecord? = nil
    ) throws -> CKRecord {
        guard profile.isStructurallyValid else {
            throw MetadataSyncError.invalidPayload
        }
        let record = existingRecord ?? CKRecord(
            recordType: recordType,
            recordID: CKRecord.ID(recordName: recordName)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(profile)
        record.encryptedValues[payloadField] = data as NSData
        return record
    }

    static func profile(from record: CKRecord) throws -> MetadataCloudProfile {
        guard record.recordType == recordType,
              let data = record.encryptedValues[payloadField] as? Data else {
            throw MetadataSyncError.invalidPayload
        }
        let profile: MetadataCloudProfile
        do {
            profile = try JSONDecoder().decode(
                MetadataCloudProfile.self,
                from: data
            )
        } catch {
            throw MetadataSyncError.invalidPayload
        }
        guard profile.isStructurallyValid else {
            throw MetadataSyncError.invalidPayload
        }
        return profile
    }

    enum MetadataSyncError: LocalizedError {
        case invalidPayload
        case missingCloudKitResult
        case conflictDidNotConverge

        var errorDescription: String? {
            switch self {
            case .invalidPayload:
                L10n.text("iCloud 中的资料设置已损坏，已保留本机副本")
            case .missingCloudKitResult:
                L10n.text("iCloud 未返回完整的资料同步结果")
            case .conflictDidNotConverge:
                L10n.text("资料在多台设备间同时修改，将稍后重试")
            }
        }
    }
}
