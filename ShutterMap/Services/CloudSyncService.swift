import CloudKit
import Foundation
import OSLog
import Network

/// Network callbacks are delivered off the main actor. Only transitions from
/// an observed outage to a usable path request recovery; initial delivery and
/// repeated satisfied paths must not create extra launch-time requests.
final class CloudNetworkRecoveryMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: AppIdentity.cloudNetworkQueueLabel)
    private var wasUnavailable = false

    nonisolated init(onRecovery: @escaping @MainActor @Sendable () -> Void) {
        // This state is accessed exclusively on the monitor's serial queue.
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let available = path.status == .satisfied
            let recovered = self.wasUnavailable && available
            self.wasUnavailable = !available
            if recovered { Task { @MainActor in onRecovery() } }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }
}

enum CloudAutomaticRefreshPolicy {
    static let foregroundInterval: TimeInterval = 45
    static let recoveryCooldown: TimeInterval = 30

    /// Opening the app is a new opportunity to recover an old local failure.
    /// Coalesce short inactive/active transitions without lifting a user pause.
    static func shouldRecoverOnAppActivation(
        now: Date, lastActivation: Date?, userPause: Date?
    ) -> Bool {
        if let userPause, userPause > now { return false }
        if let lastActivation {
            let elapsed = now.timeIntervalSince(lastActivation)
            if elapsed >= 0, elapsed < recoveryCooldown { return false }
        }
        return true
    }

    static func shouldRefresh(now: Date, lastPull: Date?, lastAttempt: Date?,
                              hasWorker: Bool, hasDeferredDemand: Bool) -> Bool {
        guard !hasWorker, !hasDeferredDemand else { return false }
        if let lastPull, now.timeIntervalSince(lastPull) < foregroundInterval { return false }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < recoveryCooldown { return false }
        return true
    }

    static func recoveredRetryDate(now: Date, retryDate: Date?,
                                   enforcesServerNotBefore: Bool,
                                   userPause: Date?, lastAttempt: Date?) -> Date? {
        // No date means an account/permission pause, not a transient outage.
        guard let retryDate, !enforcesServerNotBefore else { return nil }
        if let userPause, userPause > now { return nil }
        let cooldown = lastAttempt?.addingTimeInterval(recoveryCooldown) ?? now
        return min(retryDate, max(now.addingTimeInterval(2), cooldown))
    }
}

/// A healthy paginated download may run for minutes. Bound inactivity instead
/// of total duration, and never let an abandoned worker extend its successor.
@MainActor
final class ICloudProgressWatchdog {
    private var task: Task<Void, Never>?
    private var activeGeneration: UInt64?
    private var epoch: UInt64 = 0
    private var lastProgress = ContinuousClock.now

    func start(generation: UInt64, timeout: Duration, onStall: @escaping @MainActor () -> Void) {
        stop()
        activeGeneration = generation
        lastProgress = .now
        let currentEpoch = epoch
        let interval = max(timeout, .milliseconds(1))
        task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.epoch == currentEpoch {
                let deadline = self.lastProgress.advanced(by: interval)
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled, self.epoch == currentEpoch else { return }
                if ContinuousClock.now >= self.lastProgress.advanced(by: interval) {
                    self.task = nil
                    self.activeGeneration = nil
                    onStall()
                    return
                }
            }
        }
    }

    /// UI waiters use the same real request progress as the worker. A slow
    /// multi-step transfer is healthy; only an interval without results stalls.
    func waitForInactivity(timeout: Duration) async throws {
        let started = ContinuousClock.now
        let interval = max(timeout, .milliseconds(1))
        while true {
            let deadline = max(started, lastProgress).advanced(by: interval)
            try await Task.sleep(until: deadline, clock: .continuous)
            try Task.checkCancellation()
            if ContinuousClock.now >= max(started, lastProgress).advanced(by: interval) {
                return
            }
        }
    }

    func recordProgress(generation: UInt64) {
        guard activeGeneration == generation else { return }
        lastProgress = .now
    }

    func stop() {
        epoch &+= 1
        task?.cancel()
        task = nil
        activeGeneration = nil
    }
}

/// Bounds a single framework request, not an entire history download. Swift
/// task cancellation alone does not resume a CloudKit continuation. Abandon
/// that await when cancelled/timed out so its owning pass can release its
/// lease; a late callback never resumes the caller a second time. Callers
/// must keep remote writes idempotent/CAS-protected and re-fetch on retry.
@MainActor
enum ICloudRequestDeadline {
    nonisolated static let requestTimeout: TimeInterval = 30

    static func run<Value>(
        timeout: TimeInterval = requestTimeout,
        onLateFailure: @escaping @MainActor (Error) -> Void = { _ in },
        onLateSuccess: @escaping @MainActor (Value) -> Void = { _ in },
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let gate = ICloudInteractionDeadlineGate<Result<Value, Error>>()
        let request = Task { @MainActor in
            do {
                try Task.checkCancellation()
                let value = try await operation()
                if gate.isResolved {
                    onLateSuccess(value)
                } else {
                    gate.resolve(.completed(.success(value)))
                }
            } catch {
                if gate.isResolved {
                    onLateFailure(error)
                } else {
                    gate.resolve(.completed(.failure(error)))
                }
            }
        }
        // Clamp injected/configured deadlines before converting to UInt64.
        let delay = timeout.isFinite ? min(max(timeout, 0.001), 300) : requestTimeout
        let deadline = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch { return }
            guard !gate.isResolved else { return }
            gate.resolve(.timedOut)
            request.cancel()
        }
        defer {
            deadline.cancel()
            request.cancel()
        }
        let outcome = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            Task { @MainActor in
                request.cancel()
                // Keep synthetic abandonment separate from a real backend
                // failure. Task.isCancelled distinguishes it from timeout.
                gate.resolve(.timedOut)
            }
        })
        if Task.isCancelled {
            // The backend can settle an authoritative error just before the
            // cancellation handler wins the actor. Preserve its Retry-After
            // even though cancellation remains the caller's final outcome.
            if case .completed(.failure(let error)) = outcome {
                onLateFailure(error)
            } else if case .completed(.success(let value)) = outcome {
                onLateSuccess(value)
            }
            throw CancellationError()
        }
        switch outcome {
        case .completed(let result):
            return try result.get()
        case .timedOut:
            throw CKError(.networkFailure)
        }
    }
}

@MainActor
final class ICloudInteractionDeadlineGate<Value> {
    enum Outcome {
        case completed(Value)
        case timedOut
    }

    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var cancelOperation: (() -> Void)?

    var isResolved: Bool { outcome != nil }

    func wait() async -> Outcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resolve(_ outcome: Outcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        cancelOperation = nil
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func installCancellation(_ cancelOperation: @escaping () -> Void) {
        guard outcome == nil else { return }
        self.cancelOperation = cancelOperation
    }

    func cancelPendingOperation() {
        cancelOperation?()
        cancelOperation = nil
    }
}

/// Serializes this app's private-container operations and carries an
/// authoritative, account-scoped CloudKit Retry-After across otherwise
/// independent sync services. Waiting never holds the main actor:
/// continuations are resumed in FIFO order, and cancellation removes its
/// waiter without stealing the lock.
@MainActor
final class ICloudOperationArbiter {
    struct Lease: Hashable, Sendable {
        fileprivate let id: UUID
    }

    enum Acquisition: Equatable, Sendable {
        case acquired(Lease)
        case deferred(accountScope: String?, until: Date)
        case cancelled
    }

    enum AccountBinding: Equatable, Sendable {
        case authorized
        case deferred(until: Date)
        case invalidLease
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Acquisition, Never>
    }

    static let shared = ICloudOperationArbiter(
        defaults: .standard,
        persistenceKey:
            "cloudKit.sharedRetryNotBefore.\(CloudSyncService.cloudEnvironment).v1",
        accountChangeNotificationCenter: .default
    )

    private let defaults: UserDefaults?
    private let persistenceKey: String
    private let observesAccountChanges: Bool
    private var accountChangeObserver: NSObjectProtocol?
    private var ownerID: UUID?
    private var waiters: [Waiter] = []
    private var verifiedAccountScope: String?
    private var unscopedSessionRetryNotBefore: Date?
    private var retryNotBeforeByAccountScope: [String: Date] = [:]

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = "cloudKit.ephemeralRetryNotBefore",
        accountChangeNotificationCenter: NotificationCenter? = nil
    ) {
        self.defaults = defaults
        self.persistenceKey = persistenceKey
        observesAccountChanges = accountChangeNotificationCenter != nil
        if let stored = defaults?.dictionary(forKey: persistenceKey) {
            let now = Date()
            retryNotBeforeByAccountScope = stored.reduce(into: [:]) {
                output, entry in
                guard !entry.key.isEmpty,
                      let date = entry.value as? Date,
                      date > now else { return }
                output[entry.key] = date
            }
            persistAccountScopedRetryLedger()
        } else if defaults?.object(forKey: persistenceKey) != nil {
            // v1 persisted one unscoped deadline. It cannot be applied before
            // the current iCloud identity is known, because the user may have
            // switched accounts while the app was not running. A location
            // retry with a known legacy scope is migrated by CloudSyncService.
            defaults?.removeObject(forKey: persistenceKey)
        }
        if let accountChangeNotificationCenter {
            accountChangeObserver = accountChangeNotificationCenter.addObserver(
                forName: .CKAccountChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearServerRetryForAccountChange()
                }
            }
        }
    }

    var hasOwner: Bool { ownerID != nil }
    var waitingCount: Int { waiters.count }

    /// A late response from an abandoned operation may establish a throttle
    /// while the next pass already owns its lease. Check again before each
    /// new database request without changing the verified account binding.
    func serverRetryNotBefore(for accountScope: String?, now: Date = Date()) -> Date? {
        // Identity probes consult only the current session's unattributed
        // deadline. A persisted old-account deadline cannot block a new probe.
        [unscopedSessionRetryNotBefore,
         accountScope.flatMap { retryNotBeforeByAccountScope[$0] }]
            .compactMap { $0 }
            .filter { $0 > now }
            .max()
    }

    func acquire(now: Date = Date()) async -> Acquisition {
        if let retry = activeServerRetry(now: now) {
            return .deferred(
                accountScope: retry.accountScope,
                until: retry.date
            )
        }
        guard !Task.isCancelled else { return .cancelled }

        let id = UUID()
        if ownerID == nil {
            ownerID = id
            return .acquired(Lease(id: id))
        }

        let acquisition: Acquisition = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Acquisition, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                } else if let retry = activeServerRetry(now: Date()) {
                    continuation.resume(
                        returning: .deferred(
                            accountScope: retry.accountScope,
                            until: retry.date
                        )
                    )
                } else if ownerID == nil {
                    ownerID = id
                    continuation.resume(
                        returning: .acquired(Lease(id: id))
                    )
                } else {
                    waiters.append(
                        Waiter(id: id, continuation: continuation)
                    )
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiterOrPromotedOwner(id: id)
            }
        })
        guard !Task.isCancelled else {
            if case .acquired(let lease) = acquisition {
                release(lease)
            }
            return .cancelled
        }
        return acquisition
    }

    func release(_ lease: Lease) {
        guard ownerID == lease.id else { return }
        ownerID = nil
        promoteNextWaiter(now: Date())
    }

    /// Binds the current lease to the identity just returned by CloudKit. A
    /// persisted deadline is consulted only here, after accountStatus and
    /// userRecordID have run serially, and before any private-database request.
    func bind(
        _ lease: Lease,
        to accountScope: String,
        now: Date = Date()
    ) -> AccountBinding {
        guard ownerID == lease.id, !accountScope.isEmpty else {
            return .invalidLease
        }
        verifiedAccountScope = accountScope
        if let retry = activeServerRetry(now: now) {
            return .deferred(until: retry.date)
        }
        return .authorized
    }

    /// An unattributed pre-identity Retry-After is deliberately session-only.
    /// Persisting it globally would let account A throttle account B after an
    /// offline switch. Once identity is known, callers always pass its scope.
    func deferServerRequests(
        until date: Date,
        for accountScope: String? = nil
    ) {
        guard date > Date() else { return }
        if let accountScope, !accountScope.isEmpty {
            retryNotBeforeByAccountScope[accountScope] = max(
                retryNotBeforeByAccountScope[accountScope] ?? date,
                date
            )
            persistAccountScopedRetryLedger()
        } else {
            unscopedSessionRetryNotBefore = max(
                unscopedSessionRetryNotBefore ?? date,
                date
            )
        }

        guard let activeRetry = activeServerRetry(now: Date()) else {
            // Registering a deadline for a non-live account must not disturb
            // the currently verified account or an identity probe in flight.
            return
        }

        let deferredWaiters = waiters
        waiters.removeAll()
        for waiter in deferredWaiters {
            waiter.continuation.resume(
                returning: .deferred(
                    accountScope: activeRetry.accountScope,
                    until: activeRetry.date
                )
            )
        }
    }

    /// Test or standalone arbiters rely on their owning service for account
    /// notifications. The production shared arbiter observes the notification
    /// itself, so two services cannot clear a newly published deadline twice.
    func serviceObservedAccountChange() {
        guard !observesAccountChanges else { return }
        clearServerRetryForAccountChange()
    }

    private func clearServerRetryForAccountChange() {
        verifiedAccountScope = nil
        unscopedSessionRetryNotBefore = nil
        if ownerID == nil {
            promoteNextWaiter(now: Date())
        }
    }

    private func activeServerRetry(
        now: Date
    ) -> (accountScope: String?, date: Date)? {
        var candidate: (accountScope: String?, date: Date)?
        if let unscopedSessionRetryNotBefore {
            if unscopedSessionRetryNotBefore > now {
                candidate = (nil, unscopedSessionRetryNotBefore)
            } else {
                self.unscopedSessionRetryNotBefore = nil
            }
        }
        if let verifiedAccountScope,
           let scopedDate = retryNotBeforeByAccountScope[verifiedAccountScope] {
            if scopedDate > now {
                if candidate.map({ scopedDate >= $0.date }) ?? true {
                    candidate = (verifiedAccountScope, scopedDate)
                }
            } else {
                retryNotBeforeByAccountScope.removeValue(
                    forKey: verifiedAccountScope
                )
                persistAccountScopedRetryLedger()
            }
        }
        return candidate
    }

    private func persistAccountScopedRetryLedger(now: Date = Date()) {
        retryNotBeforeByAccountScope = retryNotBeforeByAccountScope.filter {
            !$0.key.isEmpty
                && $0.value.timeIntervalSinceReferenceDate.isFinite
                && $0.value > now
        }
        guard !retryNotBeforeByAccountScope.isEmpty else {
            defaults?.removeObject(forKey: persistenceKey)
            return
        }
        defaults?.set(
            retryNotBeforeByAccountScope,
            forKey: persistenceKey
        )
    }

    private func cancelWaiterOrPromotedOwner(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: .cancelled)
            return
        }
        guard ownerID == id else { return }
        ownerID = nil
        promoteNextWaiter(now: Date())
    }

    private func promoteNextWaiter(now: Date) {
        guard ownerID == nil else { return }
        if let retry = activeServerRetry(now: now) {
            let deferredWaiters = waiters
            waiters.removeAll()
            for waiter in deferredWaiters {
                waiter.continuation.resume(
                    returning: .deferred(
                        accountScope: retry.accountScope,
                        until: retry.date
                    )
                )
            }
            return
        }
        guard !waiters.isEmpty else { return }
        let waiter = waiters.removeFirst()
        ownerID = waiter.id
        waiter.continuation.resume(
            returning: .acquired(Lease(id: waiter.id))
        )
    }
}

/// An abandoned worker may still be waiting for file coordination. Release
/// its CloudKit turn immediately on Stop, rather than waiting for its defer.
/// Its eventual cleanup must not release a replacement worker's turn.
@MainActor
final class ICloudWorkerLease {
    private let arbiter: ICloudOperationArbiter
    private var lease: ICloudOperationArbiter.Lease?

    init(_ lease: ICloudOperationArbiter.Lease, arbiter: ICloudOperationArbiter) {
        self.lease = lease
        self.arbiter = arbiter
    }

    func release() {
        guard let lease else { return }
        self.lease = nil
        arbiter.release(lease)
    }
}

/// The remote boundary is intentionally below the sync state machine. A
/// simulator backend can return pages and failures while the production worker
/// still owns migration, checkpointing, conflict resolution, and retries.
@MainActor
protocol CloudSyncBackend: AnyObject {
    var containerIdentifier: String { get }
    func accountStatus() async throws -> CKAccountStatus
    func userRecordName() async throws -> String
    func records(for ids: [CKRecord.ID]) async throws
        -> [CKRecord.ID: Result<CKRecord, Error>]
    func modifyRecords(
        saving records: [CKRecord],
        deleting ids: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> CloudSyncRecordSaveResults
    func recordZones(for ids: [CKRecordZone.ID]) async throws
        -> [CKRecordZone.ID: Result<CKRecordZone, Error>]
    func saveRecordZone(_ zone: CKRecordZone) async throws
        -> CloudSyncZoneSaveResults
    func isValidChangeTokenData(_ data: Data) -> Bool
    func changePage(since tokenData: Data?, limit: Int) async throws
        -> CloudSyncChangePage
    func queryPage(
        inZoneWith zoneID: CKRecordZone.ID?,
        cursorData: Data?,
        limit: Int
    ) async throws -> CloudSyncQueryPage
    func subscriptionConfiguration() async throws
        -> CloudSyncService.LocationSubscriptionConfiguration?
    func deleteSubscription() async throws
    func saveSubscription() async throws
}

struct CloudSyncRecordSaveResults {
    let saveResults: [CKRecord.ID: Result<CKRecord, Error>]
}

struct CloudSyncZoneSaveResults {
    let saveResults: [CKRecordZone.ID: Result<CKRecordZone, Error>]
}

struct CloudSyncDeletedRecord {
    let recordID: CKRecord.ID
    let recordType: String?
}

struct CloudSyncChangePage {
    let modificationResultsByID: [CKRecord.ID: Result<CKRecord, Error>]
    let deletions: [CloudSyncDeletedRecord]
    let tokenData: Data?
    let moreComing: Bool
}

struct CloudSyncQueryPage {
    let matchResults: [(CKRecord.ID, Result<CKRecord, Error>)]
    let cursorData: Data?
}

@MainActor
final class LiveCloudSyncBackend: CloudSyncBackend {
    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    init(container: CKContainer) {
        self.container = container
    }

    var containerIdentifier: String {
        container.containerIdentifier ?? Bundle.main.bundleIdentifier ?? "default"
    }

    func accountStatus() async throws -> CKAccountStatus {
        try await container.accountStatus()
    }

    func userRecordName() async throws -> String {
        try await container.userRecordID().recordName
    }

    func records(for ids: [CKRecord.ID]) async throws
        -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await database.records(for: ids)
    }

    func modifyRecords(
        saving records: [CKRecord],
        deleting ids: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> CloudSyncRecordSaveResults {
        let result = try await database.modifyRecords(
            saving: records,
            deleting: ids,
            savePolicy: savePolicy,
            atomically: atomically
        )
        return CloudSyncRecordSaveResults(saveResults: result.saveResults)
    }

    func recordZones(for ids: [CKRecordZone.ID]) async throws
        -> [CKRecordZone.ID: Result<CKRecordZone, Error>] {
        try await database.recordZones(for: ids)
    }

    func saveRecordZone(_ zone: CKRecordZone) async throws
        -> CloudSyncZoneSaveResults {
        let result = try await database.modifyRecordZones(
            saving: [zone], deleting: []
        )
        return CloudSyncZoneSaveResults(saveResults: result.saveResults)
    }

    func isValidChangeTokenData(_ data: Data) -> Bool {
        CloudSyncService.decodeChangeToken(data) != nil
    }

    func changePage(since tokenData: Data?, limit: Int) async throws
        -> CloudSyncChangePage {
        let token: CKServerChangeToken?
        if let tokenData {
            guard let decoded = CloudSyncService.decodeChangeToken(tokenData) else {
                throw CKError(.invalidArguments)
            }
            token = decoded
        } else {
            token = nil
        }
        let page = try await database.recordZoneChanges(
            inZoneWith: CloudSyncService.locationZoneID,
            since: token,
            resultsLimit: limit
        )
        return try CloudSyncChangePage(
            modificationResultsByID: page.modificationResultsByID.mapValues {
                $0.map(\.record)
            },
            deletions: page.deletions.map {
                CloudSyncDeletedRecord(
                    recordID: $0.recordID,
                    recordType: $0.recordType
                )
            },
            tokenData: CloudSyncService.encodeChangeToken(page.changeToken),
            moreComing: page.moreComing
        )
    }

    func queryPage(
        inZoneWith zoneID: CKRecordZone.ID?,
        cursorData: Data?,
        limit: Int
    ) async throws -> CloudSyncQueryPage {
        let page: (
            matchResults: [(CKRecord.ID, Result<CKRecord, Error>)],
            queryCursor: CKQueryOperation.Cursor?
        )
        if let cursorData {
            guard let cursor = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: CKQueryOperation.Cursor.self,
                from: cursorData
            ) else {
                throw CKError(.invalidArguments)
            }
            page = try await database.records(
                continuingMatchFrom: cursor,
                resultsLimit: limit
            )
        } else {
            let query = CKQuery(
                recordType: "LocationPoint",
                predicate: NSPredicate(value: true)
            )
            page = try await database.records(
                matching: query,
                inZoneWith: zoneID,
                resultsLimit: limit
            )
        }
        let nextCursorData = try page.queryCursor.map {
            try NSKeyedArchiver.archivedData(
                withRootObject: $0,
                requiringSecureCoding: true
            )
        }
        return CloudSyncQueryPage(
            matchResults: page.matchResults,
            cursorData: nextCursorData
        )
    }

    func subscriptionConfiguration() async throws
        -> CloudSyncService.LocationSubscriptionConfiguration? {
        let subscription = try await database.subscription(
            for: CloudSyncService.locationChangesSubscriptionID
        )
        return CloudSyncService.locationSubscriptionConfiguration(
            for: subscription
        )
    }

    func deleteSubscription() async throws {
        _ = try await database.deleteSubscription(
            withID: CloudSyncService.locationChangesSubscriptionID
        )
    }

    func saveSubscription() async throws {
        _ = try await database.save(
            CloudSyncService.makeLocationChangesSubscription()
        )
    }
}

@MainActor
final class CloudSyncService: ObservableObject {
    private enum SyncPhase: String {
        case waitingForTurn
        case checkingAccount
        case identifyingAccount
        case preparingLocalData
        case checkingCloudStorage
        case readingLegacyLocations
        case checkingLegacyMigration
        case readingExistingCloudLocations
        case migratingLegacyLocations
        case settingUpChangeNotifications
        case downloadingLocations
        case savingDownloadedLocations
        case uploadingLocations

        var label: String {
            switch self {
            case .waitingForTurn: L10n.text("等待 iCloud 同步")
            case .checkingAccount: L10n.text("检查 iCloud 账户")
            case .identifyingAccount: L10n.text("确认 iCloud 账户")
            case .preparingLocalData: L10n.text("准备本机地点")
            case .checkingCloudStorage: L10n.text("检查 iCloud 地点空间")
            case .readingLegacyLocations: L10n.text("读取旧版地点")
            case .checkingLegacyMigration: L10n.text("检查旧版迁移状态")
            case .readingExistingCloudLocations: L10n.text("核对云端地点")
            case .migratingLegacyLocations: L10n.text("迁移旧版地点")
            case .settingUpChangeNotifications: L10n.text("设置同步通知")
            case .downloadingLocations: L10n.text("下载地点")
            case .savingDownloadedLocations: L10n.text("保存已下载地点")
            case .uploadingLocations: L10n.text("上传本机地点")
            }
        }
    }

    private func enterSyncPhase(_ phase: SyncPhase) {
        guard !Task.isCancelled, activeSyncPhase != phase else { return }
        activeSyncPhase = phase
        logger.info("CloudKit sync phase: \(phase.rawValue, privacy: .public)")
    }

    private func timedOutSyncMessage() -> String {
        let message = L10n.text("iCloud 暂无响应，稍后会自动重试。")
        guard let activeSyncPhase else { return message }
        if activeSyncPhase == .downloadingLocations {
            return message + "\n" + L10n.format(
                "停在：%@（已读取 %lld 页）",
                activeSyncPhase.label,
                Int64(pendingRemoteChangePages?.pageCount ?? 0)
            )
        }
        return message + "\n" + L10n.format("停在：%@", activeSyncPhase.label)
    }

    /// A page fetch outlives a worker that stops waiting for it. The task only
    /// returns a remote page; it never writes a checkpoint or mutates a store.
    /// A replacement worker may await the same request instead of restarting
    /// a slow first page forever.
    final class RemotePageFlight {
        let startingTokenData: Data?
        private(set) var completion: Result<CloudSyncChangePage, Error>?
        var permitsResume = false
        var hasRequestedResume = false
        private var task: Task<CloudSyncChangePage, Error>?

        init(
            backend: any CloudSyncBackend,
            startingTokenData: Data?,
            limit: Int,
            onCompletion: @escaping @MainActor (
                RemotePageFlight,
                Result<CloudSyncChangePage, Error>
            ) -> Void
        ) {
            self.startingTokenData = startingTokenData
            task = Task { @MainActor [weak self] in
                do {
                    let page = try await backend.changePage(
                        since: startingTokenData,
                        limit: limit
                    )
                    if let self {
                        self.completion = .success(page)
                        onCompletion(self, .success(page))
                    }
                    return page
                } catch {
                    if let self {
                        self.completion = .failure(error)
                        onCompletion(self, .failure(error))
                    }
                    throw error
                }
            }
        }

        var isCompleted: Bool { completion != nil }

        func value() async throws -> CloudSyncChangePage {
            guard let task else { throw CancellationError() }
            return try await task.value
        }

        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    /// A query page may finish after its worker stops waiting. It returns a
    /// read-only result; only the current, identity-checked worker appends it.
    final class RemoteQueryFlight {
        let startingCursorData: Data?
        private(set) var completion: Result<CloudSyncQueryPage, Error>?
        var permitsResume = false
        var hasRequestedResume = false
        private var task: Task<CloudSyncQueryPage, Error>?

        init(
            backend: any CloudSyncBackend,
            zoneID: CKRecordZone.ID?,
            startingCursorData: Data?,
            limit: Int,
            onCompletion: @escaping @MainActor (
                RemoteQueryFlight,
                Result<CloudSyncQueryPage, Error>
            ) -> Void
        ) {
            self.startingCursorData = startingCursorData
            task = Task { @MainActor [weak self] in
                do {
                    let page = try await backend.queryPage(
                        inZoneWith: zoneID,
                        cursorData: startingCursorData,
                        limit: limit
                    )
                    if let self {
                        self.completion = .success(page)
                        onCompletion(self, .success(page))
                    }
                    return page
                } catch {
                    if let self {
                        self.completion = .failure(error)
                        onCompletion(self, .failure(error))
                    }
                    throw error
                }
            }
        }

        var isCompleted: Bool { completion != nil }

        func value() async throws -> CloudSyncQueryPage {
            guard let task else { throw CancellationError() }
            return try await task.value
        }

        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    /// Keep default-zone and v2 snapshots separately until migration commits.
    /// A slow v2 page must not cause the next worker to re-query the legacy
    /// default zone, and a failed page must not discard already decoded pages.
    final class RemoteQueryAccumulator {
        let zoneKey: String
        let accountScope: String
        let cloudEnvironment: String
        let storageMode: LocationStorageMode
        let accountChangeGeneration: UInt64
        let boundAccountScopeAtStart: String?
        let replicaGenerationData: Data?
        private(set) var points: [LocationPoint] = []
        private(set) var nextCursorData: Data?
        private(set) var pageCount = 0
        private(set) var isComplete = false
        var inFlightPage: RemoteQueryFlight?

        init(
            zoneKey: String,
            accountScope: String,
            cloudEnvironment: String,
            storageMode: LocationStorageMode,
            accountChangeGeneration: UInt64,
            boundAccountScopeAtStart: String?,
            replicaGenerationData: Data?
        ) {
            self.zoneKey = zoneKey
            self.accountScope = accountScope
            self.cloudEnvironment = cloudEnvironment
            self.storageMode = storageMode
            self.accountChangeGeneration = accountChangeGeneration
            self.boundAccountScopeAtStart = boundAccountScopeAtStart
            self.replicaGenerationData = replicaGenerationData
        }

        func belongsTo(
            zoneKey: String,
            accountScope: String,
            cloudEnvironment: String,
            storageMode: LocationStorageMode,
            accountChangeGeneration: UInt64,
            replicaGenerationData: Data?
        ) -> Bool {
            self.zoneKey == zoneKey
                && self.accountScope == accountScope
                && self.cloudEnvironment == cloudEnvironment
                && self.storageMode == storageMode
                && self.accountChangeGeneration == accountChangeGeneration
                && self.replicaGenerationData == replicaGenerationData
        }

        func append(_ pagePoints: [LocationPoint], nextCursorData: Data?) {
            points.append(contentsOf: pagePoints)
            self.nextCursorData = nextCursorData
            pageCount += 1
            isComplete = nextCursorData == nil
            inFlightPage = nil
        }

        func discardInFlightPage() {
            inFlightPage?.cancel()
            inFlightPage = nil
        }
    }

    /// CloudKit page tokens remain in memory until a complete zone snapshot
    /// and its SQLite merge succeed. A failed page may then resume without
    /// replaying every earlier page, while a process relaunch still starts
    /// from the last durable SQLite checkpoint.
    final class RemoteChangePageAccumulator {
        let accountScope: String
        let cloudEnvironment: String
        let storageMode: LocationStorageMode
        let replicaGenerationData: Data?
        let originTokenData: Data?
        var nextTokenData: Data?
        var isFullSnapshot: Bool
        var didResetExpiredToken = false
        var inFlightPage: RemotePageFlight?
        private(set) var modificationsByID: [UUID: LocationPoint] = [:]
        private(set) var deletedIDs: Set<UUID> = []
        private(set) var pageCount = 0

        init(
            accountScope: String,
            cloudEnvironment: String,
            storageMode: LocationStorageMode,
            replicaGenerationData: Data?,
            originTokenData: Data?,
            nextTokenData: Data?,
            isFullSnapshot: Bool,
            didResetExpiredToken: Bool = false
        ) {
            self.accountScope = accountScope
            self.cloudEnvironment = cloudEnvironment
            self.storageMode = storageMode
            self.replicaGenerationData = replicaGenerationData
            self.originTokenData = originTokenData
            self.nextTokenData = nextTokenData
            self.isFullSnapshot = isFullSnapshot
            self.didResetExpiredToken = didResetExpiredToken
        }

        func belongsTo(
            accountScope: String,
            cloudEnvironment: String,
            storageMode: LocationStorageMode,
            replicaGenerationData: Data?,
            originTokenData: Data?
        ) -> Bool {
            self.accountScope == accountScope
                && self.cloudEnvironment == cloudEnvironment
                && self.storageMode == storageMode
                && self.replicaGenerationData == replicaGenerationData
                && self.originTokenData == originTokenData
        }

        func discardInFlightPage() {
            inFlightPage?.cancel()
            inFlightPage = nil
        }

        func append(
            points: [LocationPoint],
            deletedIDs: Set<UUID>,
            nextTokenData: Data
        ) {
            for point in points {
                modificationsByID[point.id] = point
                self.deletedIDs.remove(point.id)
            }
            for id in deletedIDs {
                modificationsByID.removeValue(forKey: id)
                self.deletedIDs.insert(id)
            }
            self.nextTokenData = nextTokenData
            pageCount += 1
        }

    }

    enum Status: Equatable {
        case idle
        case syncing
        case success(Date)
        case disabled
        case unavailable(String)

        var label: String {
            switch self {
            case .idle: L10n.text("iCloud 已就绪")
            case .syncing: L10n.text("正在同步…")
            case .success(let date):
                L10n.format(
                    "已同步 %@",
                    date.formatted(date: .omitted, time: .shortened)
                )
            case .disabled: L10n.text("已关闭 iCloud 地点同步")
            case .unavailable(let message): message
            }
        }
    }

    struct SyncDemand: OptionSet, Equatable, Sendable {
        let rawValue: Int

        static let upload = SyncDemand(rawValue: 1 << 0)
        static let pull = SyncDemand(rawValue: 1 << 1)
        static let all: SyncDemand = [.upload, .pull]
    }

    struct SyncDemandAccumulator: Equatable, Sendable {
        private(set) var pending: SyncDemand = []

        var isEmpty: Bool { pending.isEmpty }

        mutating func enqueue(_ demand: SyncDemand) {
            pending.formUnion(demand)
        }

        mutating func takePending() -> SyncDemand {
            let demand = pending
            pending = []
            return demand
        }
    }

    struct DeferredPostSyncGPXRefresh: Equatable, Sendable {
        private(set) var isPending = false

        mutating func markPending() {
            isPending = true
        }

        mutating func consume() -> Bool {
            defer { isPending = false }
            return isPending
        }
    }

    enum ScheduledGPXCloudRefreshOutcome: Equatable, Sendable {
        case succeeded
        case failed
        case deferred
        case timedOut
    }

    nonisolated static func emptyScheduledGPXCheckMayComplete(
        storageUsesICloud: Bool,
        cloudOutcome: ScheduledGPXCloudRefreshOutcome,
        cloudHasDurableDeferral: Bool
    ) -> Bool {
        !storageUsesICloud
            || cloudHasDurableDeferral
            || cloudOutcome != .failed
    }

    nonisolated static func scheduledGPXNeedsAfterCloudExport(
        hadPointsBeforeCloud: Bool,
        hasPointsAfterCloud: Bool,
        firstExportSucceeded: Bool,
        hasPendingMutationsAfterFirstExport: Bool,
        cloudOutcome: ScheduledGPXCloudRefreshOutcome
    ) -> Bool {
        guard hasPointsAfterCloud else { return false }
        return firstExportSucceeded && hasPendingMutationsAfterFirstExport
            || cloudOutcome == .succeeded
            || !hadPointsBeforeCloud
    }

    /// Associates an awaited refresh with the batch that actually contains
    /// its demand. New location writes may enqueue later batches, but they must
    /// not keep an earlier settings action waiting for the entire global queue
    /// to become empty.
    struct SyncDemandCompletionTracker: Equatable, Sendable {
        private(set) var nextGeneration: UInt64 = 0
        private(set) var pendingThroughGeneration: UInt64?
        private(set) var lastTakenThroughGeneration: UInt64 = 0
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

        mutating func takePendingBatch() -> UInt64? {
            guard let pendingThroughGeneration else { return nil }
            self.pendingThroughGeneration = nil
            lastTakenThroughGeneration = pendingThroughGeneration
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

        func isOutstanding(_ ticket: UInt64) -> Bool {
            outstandingTickets.contains(ticket)
        }

        mutating func cancel(ticket: UInt64) {
            outstandingTickets.remove(ticket)
            results.removeValue(forKey: ticket)
        }
    }

    struct FreshLocationRetryDecision: Equatable, Sendable {
        let retryDate: Date?
        let isPaused: Bool
    }

    /// One small, durable retry credit represents any amount of newly written
    /// local payload. It may pull one attempt forward; that attempt consumes
    /// the credit even if it fails, without buying another fast retry. Further
    /// payload coalesces behind a persisted rearm gate instead of creating an
    /// unbounded UUID queue or a perpetual 30-second request loop.
    struct FreshUploadRetryCredit: Equatable, Sendable {
        private(set) var generation: UInt64
        private(set) var creditGeneration: UInt64?
        private(set) var rearmNotBefore: Date?

        init(
            generation: UInt64 = 0,
            creditGeneration: UInt64? = nil,
            rearmNotBefore: Date? = nil
        ) {
            let validCredit = creditGeneration.flatMap { $0 == 0 ? nil : $0 }
            self.generation = max(generation, validCredit ?? 0)
            self.creditGeneration = validCredit
            self.rearmNotBefore = self.generation == 0
                ? nil
                : rearmNotBefore
        }

        var hasPendingCredit: Bool { creditGeneration != nil }

        func creditIsAvailable(at date: Date) -> Bool {
            guard hasPendingCredit else { return false }
            return rearmNotBefore.map { $0 <= date } ?? true
        }

        @discardableResult
        mutating func grantForNewPayload() -> UInt64 {
            generation &+= 1
            if generation == 0 { generation = 1 }
            creditGeneration = generation
            return generation
        }

        @discardableResult
        mutating func consume(
            at date: Date,
            rearmInterval: TimeInterval
        ) -> UInt64? {
            guard creditIsAvailable(at: date) else { return nil }
            defer {
                creditGeneration = nil
                rearmNotBefore = date.addingTimeInterval(rearmInterval)
            }
            return creditGeneration
        }

        /// The worker used an available older generation, but a newer payload
        /// arrived while that request was in flight. Keep the newer credit and
        /// move it behind the same bounded rearm gate that consuming the older
        /// generation would have established.
        @discardableResult
        mutating func deferPendingCreditAfterAttempt(
            at date: Date,
            rearmInterval: TimeInterval
        ) -> Bool {
            guard hasPendingCredit else { return false }
            let candidate = date.addingTimeInterval(rearmInterval)
            let deferredUntil = max(rearmNotBefore ?? candidate, candidate)
            guard rearmNotBefore != deferredUntil else { return false }
            rearmNotBefore = deferredUntil
            return true
        }

        /// A successful batch may acknowledge only the payload generation it
        /// observed when it began. A refinement written while CloudKit was in
        /// flight has a newer generation and must retain its own retry credit.
        @discardableResult
        mutating func acknowledgeSuccessfulUpload(
            of observedGeneration: UInt64?
        ) -> Bool {
            guard let observedGeneration,
                  generation == observedGeneration else { return false }
            let changed = creditGeneration != nil || rearmNotBefore != nil
            creditGeneration = nil
            rearmNotBefore = nil
            return changed
        }

        mutating func reset() {
            generation = 0
            creditGeneration = nil
            rearmNotBefore = nil
        }
    }

    struct FreshLocationFailureRetryTransition: Equatable, Sendable {
        let retryCredit: FreshUploadRetryCredit
        let decision: FreshLocationRetryDecision?
        let didConsumeCredit: Bool
    }

    struct LocationSubscriptionConfiguration: Equatable, Sendable {
        let isDatabaseSubscription: Bool
        let recordType: String?
        let sendsContentAvailable: Bool
        var zoneName: String? = nil
    }

    enum LocationSubscriptionAction: Equatable, Sendable {
        case create
        case keep
        case replace
    }

    struct RemoteNotificationDescriptor: Equatable, Sendable {
        let subscriptionID: String?
        let isPrivateDatabaseChange: Bool
    }

    enum RemoteNotificationOutcome: Equatable, Sendable {
        case ignored
        case noData
        case newData
        case failed
    }

    static let shared = CloudSyncService()
    static let cloudKitContainerIdentifier = LocationCloudSchema.containerID
    static let locationChangesSubscriptionID =
        AppIdentity.cloudLocationSubscriptionID
    static let locationZoneName = LocationCloudSchema.zoneName
    static let locationZoneID = LocationCloudSchema.zoneID
    static let legacyMigrationMarkerRecordName = "shuttermap-v2-migration-complete"
    static let zoneEstablishedSentinelRecordName = LocationCloudSchema.establishedRecordName
    static let scheduledGPXResumesPausedRetry = false
    static let scheduledGPXAbortsOnDeferredRetry = true
    static let lifecycleRefreshDemand: SyncDemand = .all
    static let lifecycleRefreshResumesPausedRetry = false
    static let lifecycleRefreshAwaitsCompletion = false
#if DEBUG
    static let cloudEnvironment = "development"
#else
    static let cloudEnvironment = "production"
#endif
    // A transient CloudKit outage should recover quickly when it is brief, but
    // repeated failures must not hammer the service. Retry after 30 seconds,
    // then progressively back off to a 15-minute ceiling. A server-provided
    // CKErrorRetryAfterKey always takes precedence over this local schedule.
    static let fallbackAutomaticRetryIntervals: [TimeInterval] = [
        30,
        2 * 60,
        5 * 60,
        15 * 60
    ]
    static let fallbackAutomaticRetryInterval: TimeInterval = 30
    static let minimumAutomaticRetryInterval: TimeInterval = 1
    /// A fresh recorder write may pull a locally calculated retry forward,
    /// but repeated location callbacks must not turn an outage into one
    /// CloudKit request per point.
    static let freshLocationRetryCooldown: TimeInterval = 30
    /// Continuous recording must not convert a prolonged outage into one
    /// CloudKit request every 30 seconds forever. After a credit is spent, new
    /// payload coalesces behind this bounded token-bucket rearm gate.
    static let freshRetryCreditRearmInterval: TimeInterval = 2 * 60
    nonisolated static let userInitiatedSyncTimeout: TimeInterval = 30
    nonisolated static let visibleSyncTimeout: TimeInterval = 60
    nonisolated static let scheduledGPXCloudWaitTimeout: TimeInterval = 30
    nonisolated static let maximumUploadsPerWorker = 200
    nonisolated static let verifiedLocationSetupTTL: Duration = .seconds(300)

    static func replacementDemand(
        hasPendingUploadAfterFrozenBatch: Bool
    ) -> SyncDemand {
        hasPendingUploadAfterFrozenBatch ? .upload : []
    }

    static func shouldPreloadAccountSnapshot(
        activeAccountScope: String?,
        resolvedAccountScope: String
    ) -> Bool {
        activeAccountScope != resolvedAccountScope
    }

    static func shouldContinuePendingUploadFlush(
        batchSucceeded: Bool,
        hasPendingUpload: Bool,
        hasDeferredRetry: Bool,
        isCancelled: Bool
    ) -> Bool {
        batchSucceeded
            && hasPendingUpload
            && !hasDeferredRetry
            && !isCancelled
    }

    static var deferredRetryDefaultsPrefix: String {
        "cloudSync.deferredRetry.\(cloudEnvironment)"
    }

    private static var deferredRetryDemandDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).demand"
    }

    private static var deferredRetryDateDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).notBefore"
    }

    private static var deferredRetryAccountDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).accountScope"
    }

    private static var deferredRetryServerNotBeforeDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).serverNotBefore"
    }

    private static var deferredRetryFailureCountDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).failureCount"
    }

    private static var lastCloudAttemptDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).lastAttempt"
    }

    private static var freshUploadGenerationDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).freshUploadGeneration"
    }

    private static var freshRetryCreditGenerationDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).freshRetryCreditGeneration"
    }

    private static var freshRetryCreditRearmDateDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).freshRetryCreditRearmNotBefore"
    }

    private static var legacyFreshUploadRecordIDsDefaultsKey: String {
        "\(deferredRetryDefaultsPrefix).freshUploadRecordIDs"
    }

    private static var userDeletedLocationZoneScopesDefaultsKey: String {
        "cloudSync.userDeletedLocationZoneScopes.\(cloudEnvironment)"
    }

    struct RestoredDeferredRetryPlan: Equatable {
        let ledgerAccountScope: String?
        let ledgerRetryDate: Date?
        let activeRetryDate: Date?
        let activeAccountScope: String?
        let activeEnforcesServerNotBefore: Bool
        let isPaused: Bool
        let startsIdentityProbe: Bool
    }

    static func restoredDeferredRetryPlan(
        retryDate: Date?,
        accountScope: String?,
        enforcesServerNotBefore: Bool,
        now: Date
    ) -> RestoredDeferredRetryPlan {
        let isAttributedServerRetry = enforcesServerNotBefore
            && retryDate != nil
        if isAttributedServerRetry {
            let validScope = accountScope.flatMap {
                $0.isEmpty ? nil : $0
            }
            let validLedgerDate = retryDate.flatMap {
                $0.timeIntervalSinceReferenceDate.isFinite && $0 > now
                    ? $0
                    : nil
            }
            return RestoredDeferredRetryPlan(
                ledgerAccountScope: validLedgerDate == nil ? nil : validScope,
                ledgerRetryDate: validScope == nil ? nil : validLedgerDate,
                activeRetryDate: nil,
                activeAccountScope: nil,
                activeEnforcesServerNotBefore: false,
                isPaused: false,
                startsIdentityProbe: true
            )
        }
        return RestoredDeferredRetryPlan(
            ledgerAccountScope: nil,
            ledgerRetryDate: nil,
            activeRetryDate: retryDate,
            activeAccountScope: accountScope,
            activeEnforcesServerNotBefore: false,
            isPaused: retryDate.map { $0 > now } ?? true,
            startsIdentityProbe: false
        )
    }

    enum LocationZoneRecoveryMode: Sendable, Equatable {
        case clearLocalCacheAndReenable
        case keepLocalDataAndReenable
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var requiresLocationZoneRecovery = false
    private(set) var scheduledGPXRefreshIsInProgress = false

    private let backend: (any CloudSyncBackend)?
    private let store: TrackStore
    private let settings: AppSettings
    private let operationArbiter: ICloudOperationArbiter
    private let logger = Logger(
        subsystem: AppIdentity.namespace,
        category: "CloudSync"
    )
    private let defaults: UserDefaults
    private let requestTimeout: TimeInterval
    private let workerInactivityTimeout: TimeInterval
    private let manualInactivityTimeout: TimeInterval
    private let verifiedSetupClock: () -> ContinuousClock.Instant
    private let enablesSystemSideEffects: Bool
    private var demands = SyncDemandAccumulator()
    private var demandCompletions = SyncDemandCompletionTracker()
    private var worker: Task<Void, Never>?
    private var activeCloudWorkerLease: ICloudWorkerLease?
    private var userInteractionGeneration: UInt64 = 0
    private(set) var userRequestStopGeneration: UInt64 = 0
    private var workerTimeoutTask: Task<Void, Never>?
    private let workerProgressWatchdog = ICloudProgressWatchdog()
    private var visibleSyncWindowExpired = false
    private var visibleSyncWindowGeneration: UInt64 = 0
    private var postSyncGPXRefreshTask: Task<Void, Never>?
    private var deferredPostSyncGPXRefresh = DeferredPostSyncGPXRefresh()
    private var nextWorkerGeneration: UInt64 = 0
    private var activeWorkerGeneration: UInt64?
    private var activeBatchAfterGeneration: UInt64?
    private var activeBatchThroughGeneration: UInt64?
    private var activeFreshRetryCreditGeneration: UInt64?
    private var activeLocalMergeCount = 0
    private struct LocationZoneRecoveryTarget: Equatable {
        let accountScope: String
        let accountChangeGeneration: UInt64
        let replicaGenerationData: Data?
    }

    private struct PendingZoneRecovery: Equatable {
        let mode: LocationZoneRecoveryMode
        let expectedAccountScope: String
        let expectedAccountGeneration: UInt64
        let expectedReplicaGenerationData: Data?
    }

    private var storageModeChangeIsPending = false
    private var storageModeChangeNeedsReadOnlyPull = false
    private var locationZoneRecoveryTarget: LocationZoneRecoveryTarget?
    private var pendingZoneRecovery: PendingZoneRecovery?
    var beforeStorageModeCommitForTesting: (@MainActor () async -> Void)?
    private var activeCloudWriteCount = 0
    private var accountChangeGeneration: UInt64 = 0
    private var accountChangeObserver: NSObjectProtocol?
    private var deferredRetryDemands: SyncDemand = []
    private var automaticRetryNotBefore: Date?
    private var deferredRetryAccountScope: String?
    private var retryWakeTask: Task<Void, Never>?
    private var retryWakeDate: Date?
    private var automaticRetryIsPaused = false
    private var automaticRetryEnforcesServerNotBefore = false
    private var automaticRetryFailureCount = 0
    private var userRequestedRetryNotBefore: Date?
    private var lastCloudAttemptDate: Date?
    private var lastSuccessfulPullDate: Date?
    private var lastAppActivationRefreshDate: Date?
    private var networkRecoveryMonitor: CloudNetworkRecoveryMonitor?
    private var freshUploadRetryCredit = FreshUploadRetryCredit()
    private var volatileCloudChangeTokenDataByAccountScope: [String: Data] = [:]
    private var pendingRemoteChangePages: RemoteChangePageAccumulator?
    private var pendingRemoteQueries: [String: RemoteQueryAccumulator] = [:]
    private var activeSyncPhase: SyncPhase?
    private var verifiedLocationSetup: VerifiedLocationSetup?

    private struct VerifiedLocationSetup {
        let accountScope: String
        let cloudEnvironment: String
        let accountChangeGeneration: UInt64
        let storageMode: LocationStorageMode
        let replicaGenerationData: Data?
        let verifiedAt: ContinuousClock.Instant

        func matches(
            accountScope: String,
            cloudEnvironment: String,
            accountChangeGeneration: UInt64,
            storageMode: LocationStorageMode,
            replicaGenerationData: Data?,
            now: ContinuousClock.Instant
        ) -> Bool {
            let age = verifiedAt.duration(to: now)
            return self.accountScope == accountScope
                && self.cloudEnvironment == cloudEnvironment
                && self.accountChangeGeneration == accountChangeGeneration
                && self.storageMode == storageMode
                && self.replicaGenerationData == replicaGenerationData
                && age >= .zero
                && age < CloudSyncService.verifiedLocationSetupTTL
        }
    }

    private convenience init() {
        let liveBackend: (any CloudSyncBackend)? =
            ICloudCapability.hasCloudKitContainerEntitlement
            ? LiveCloudSyncBackend(
                container: CKContainer(identifier: Self.cloudKitContainerIdentifier)
            )
            : nil
        self.init(
            backend: liveBackend,
            store: .shared,
            settings: .shared,
            defaults: .standard,
            operationArbiter: .shared,
            enablesSystemSideEffects: true
        )
    }

    init(
        backend: (any CloudSyncBackend)?,
        store: TrackStore,
        settings: AppSettings,
        defaults: UserDefaults,
        operationArbiter: ICloudOperationArbiter,
        requestTimeout: TimeInterval = ICloudRequestDeadline.requestTimeout,
        workerInactivityTimeout: TimeInterval = CloudSyncService.visibleSyncTimeout,
        manualInactivityTimeout: TimeInterval = CloudSyncService.userInitiatedSyncTimeout,
        verifiedSetupClock: @escaping () -> ContinuousClock.Instant = { .now },
        enablesSystemSideEffects: Bool = false,
        accountChangeNotificationCenter: NotificationCenter? = nil
    ) {
        self.backend = backend
        self.store = store
        self.settings = settings
        self.defaults = defaults
        self.operationArbiter = operationArbiter
        self.requestTimeout = requestTimeout
        self.workerInactivityTimeout = workerInactivityTimeout
        self.manualInactivityTimeout = manualInactivityTimeout
        self.verifiedSetupClock = verifiedSetupClock
        self.enablesSystemSideEffects = enablesSystemSideEffects
        if backend == nil {
            status = .unavailable(L10n.text("本地体验版未启用 iCloud"))
        }

        // TrackStore can complete an interrupted local+cloud -> iCloud-only
        // compaction before AppSettings is constructed. Reconcile the in-memory
        // setting as well as UserDefaults so this process immediately follows
        // the recovered mode and performs a full zone replay.
        if settings.locationStorageMode != store.storageMode {
            settings.locationStorageMode = store.storageMode
        }

        if !settings.locationStorageMode.usesICloud {
            status = .disabled
        }

        let resolvedAccountChangeCenter = accountChangeNotificationCenter
            ?? (enablesSystemSideEffects ? .default : nil)
        if backend != nil, let resolvedAccountChangeCenter {
            accountChangeObserver = resolvedAccountChangeCenter.addObserver(
                forName: .CKAccountChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleCloudAccountChange()
                }
            }
        }

        if settings.locationStorageMode.usesICloud, backend != nil {
            let recoveryDate = Date()
            freshUploadRetryCredit = FreshUploadRetryCredit(
                generation: UInt64(
                    defaults.string(
                        forKey: Self.freshUploadGenerationDefaultsKey
                    ) ?? ""
                ) ?? 0,
                creditGeneration: UInt64(
                    defaults.string(
                        forKey: Self.freshRetryCreditGenerationDefaultsKey
                    ) ?? ""
                ),
                rearmNotBefore: defaults.object(
                    forKey: Self.freshRetryCreditRearmDateDefaultsKey
                ) as? Date
            )
            // Migrate the short-lived development representation without ever
            // retaining its unbounded UUID array. One credit safely preserves
            // the fact that at least one local payload may still need upload.
            if defaults.stringArray(
                forKey: Self.legacyFreshUploadRecordIDsDefaultsKey
            )?.isEmpty == false {
                freshUploadRetryCredit.grantForNewPayload()
            }
            defaults.removeObject(
                forKey: Self.legacyFreshUploadRecordIDsDefaultsKey
            )
            persistFreshUploadRetryCredit()
            let restoredServerRetryNeedsIdentity = restoreDeferredRetryState(
                now: recoveryDate
            )
            if freshUploadRetryCredit.hasPendingCredit {
                if deferredRetryDemands.isEmpty {
                    // Recover the crash window after the fresh state was made
                    // durable but before its upload demand was persisted.
                    _ = enqueueTrackedDemand(.upload)
                    if let rearmDate =
                        freshUploadRetryCredit.rearmNotBefore,
                       rearmDate > recoveryDate {
                        deferredRetryDemands = .upload
                        automaticRetryNotBefore = rearmDate
                        automaticRetryEnforcesServerNotBefore = false
                        automaticRetryIsPaused = true
                        persistDeferredRetryState()
                    }
                } else if !restoredServerRetryNeedsIdentity {
                    // A crash may occur after the long local retry was written
                    // but before a fresh mutation pulled it forward. Recompute
                    // that cap before arming the recovered wake. Server dates
                    // and indefinite account pauses remain untouched.
                    accelerateDeferredRetryForFreshLocation(
                        now: recoveryDate,
                        schedulesRecovery: false
                    )
                }
            }
            // A durable unfinished demand is pending work, not a failure of
            // this launch. Publish a failure only after the current attempt
            // fails; app activation will immediately retry local deferrals.
            armAutomaticRetryWakeIfNeeded(now: recoveryDate)
            if restoredServerRetryNeedsIdentity {
                // The persisted deadline is account-scoped. Resolve the live
                // account first, then enforce it before private database I/O.
                _ = startWorker(now: recoveryDate)
            } else if freshUploadRetryCredit.hasPendingCredit,
               deferredRetryDemands.isEmpty {
                // The process may have ended after the point was committed but
                // before the in-flight CloudKit request recorded its outcome.
                // Replay that durable upload immediately on the next launch.
                _ = startWorker(now: recoveryDate)
            }
        } else {
            clearDeferredRetryState()
            clearFreshUploadRetryCredit()
        }
        if backend != nil, enablesSystemSideEffects {
            networkRecoveryMonitor = CloudNetworkRecoveryMonitor { [weak self] in
                self?.networkDidRecover()
            }
        }
    }

    /// A bounded foreground fallback covers delayed/missed CloudKit pushes.
    /// It never resumes a paused failure or bypasses a server Retry-After.
    func requestForegroundRefreshIfNeeded(now: Date = Date()) {
        guard backend != nil, settings.locationStorageMode.usesICloud,
              CloudAutomaticRefreshPolicy.shouldRefresh(
                now: now, lastPull: lastSuccessfulPullDate,
                lastAttempt: lastCloudAttemptDate, hasWorker: worker != nil,
                hasDeferredDemand: !deferredRetryDemands.isEmpty
              ) else { return }
        requestLifecycleRefresh()
    }

    private func networkDidRecover(now: Date = Date()) {
        guard settings.locationStorageMode.usesICloud else { return }
        if !deferredRetryDemands.isEmpty,
           let retryDate = CloudAutomaticRefreshPolicy.recoveredRetryDate(
            now: now, retryDate: automaticRetryNotBefore,
            enforcesServerNotBefore: automaticRetryEnforcesServerNotBefore,
            userPause: userRequestedRetryNotBefore, lastAttempt: lastCloudAttemptDate
           ) {
            automaticRetryNotBefore = retryDate
            persistDeferredRetryState()
            armAutomaticRetryWakeIfNeeded(now: now)
            #if os(iOS)
            if enablesSystemSideEffects {
                BackgroundScheduler.shared.scheduleNext()
            }
            #endif
        } else if deferredRetryDemands.isEmpty {
            requestForegroundRefreshIfNeeded(now: now)
        }
    }

    func noteLocalMutation(
        _ points: [LocationPoint],
        startSyncImmediately: Bool = true
    ) {
        guard settings.locationStorageMode.usesICloud,
              !points.isEmpty else { return }
        let now = Date()
        freshUploadRetryCredit.grantForNewPayload()
        // Persist before starting CloudKit. A crash may cause an idempotent
        // replay, but can never erase the only urgent retry credit.
        persistFreshUploadRetryCredit()
        _ = enqueueExternalDemand(
            .upload,
            resumesPausedRetry: false,
            awaitsCompletion: false,
            now: now
        )
        accelerateDeferredRetryForFreshLocation(
            now: now,
            schedulesRecovery: startSyncImmediately
        )
        if startSyncImmediately {
            _ = startWorker(now: now)
        }
    }

    func flushPendingChanges(
        onCloudTicketEnqueued: ((UInt64) -> Void)? = nil
    ) async {
        guard settings.locationStorageMode.usesICloud,
              !storageModeChangeIsPending else { return }
        while !Task.isCancelled {
            guard !storageModeChangeIsPending else { return }
            guard deferredRetryDemands.isEmpty else { return }
            let ticket = enqueueExternalDemand(
                .upload,
                resumesPausedRetry: false,
                awaitsCompletion: true
            )
            onCloudTicketEnqueued?(ticket)
            _ = startWorker()
            let batchSucceeded = await waitForDemandCompletion(
                ticket,
                abortsOnDeferredRetry: true
            )
            guard Self.shouldContinuePendingUploadFlush(
                batchSucceeded: batchSucceeded,
                hasPendingUpload: store.hasPendingUpload,
                hasDeferredRetry: !deferredRetryDemands.isEmpty,
                isCancelled: Task.isCancelled
            ) else { return }
            // Keep using the system-granted background window to drain the
            // next finite batch. No artificial sleep is inserted here, and
            // each worker still freezes at `maximumUploadsPerWorker` records.
        }
    }

    /// Resolves the current CloudKit account identity and binds the local scoped
    /// SQLite replica without waiting behind remote change pulls, uploads, or
    /// private-database Retry-After backoffs.
    @discardableResult
    func bindLocalAccountHistoryIfNeeded(
        allowDuringStorageModeChange: Bool = false
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard settings.locationStorageMode.usesICloud,
              (allowDuringStorageModeChange || !storageModeChangeIsPending),
              let backend else {
            return false
        }
        if store.activeCloudAccountScope != nil {
            return true
        }
        // Legacy v1 unscoped caches require remote record verification before
        // binding; defer to the ordinary verified sync path for that case.
        guard !store.requiresLegacyAccountVerification else {
            return false
        }

        let expectedAccountGeneration = accountChangeGeneration
        let clock = ContinuousClock()
        let overallDeadline = clock.now.advanced(by: .seconds(min(requestTimeout, 8)))
        func remainingSeconds() -> TimeInterval {
            let duration = clock.now.duration(to: overallDeadline)
            let comps = duration.components
            return Double(comps.seconds) + Double(comps.attoseconds) / 1e18
        }
        do {
            let statusBudget = remainingSeconds()
            guard statusBudget > 0.2 else { return false }
            let accountStatus = try await ICloudRequestDeadline.run(
                timeout: statusBudget,
                onLateFailure: { [weak self] error in
                    self?.publishLateServerRetryIfCurrentAccount(
                        error,
                        expectedAccountGeneration: expectedAccountGeneration,
                        accountScope: nil
                    )
                }
            ) { try await backend.accountStatus() }
            guard !Task.isCancelled,
                  expectedAccountGeneration == accountChangeGeneration,
                  accountStatus == .available else {
                return false
            }

            let identityBudget = remainingSeconds()
            guard identityBudget > 0.2 else { return false }
            let userRecordName = try await ICloudRequestDeadline.run(
                timeout: identityBudget,
                onLateFailure: { [weak self] error in
                    self?.publishLateServerRetryIfCurrentAccount(
                        error,
                        expectedAccountGeneration: expectedAccountGeneration,
                        accountScope: nil
                    )
                }
            ) { try await backend.userRecordName() }
            guard !Task.isCancelled,
                  expectedAccountGeneration == accountChangeGeneration else {
                return false
            }

            let resolvedContainerIdentifier = backend.containerIdentifier
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: resolvedContainerIdentifier,
                userRecordName: userRecordName,
                cloudEnvironment: Self.cloudEnvironment
            )
            reconcileDeferredRetryAccountScope(accountScope)
            let legacyAccountScope = Self.cloudEnvironment == "production"
                ? TrackStore.legacyAccountScopeIdentifier(
                    containerIdentifier: resolvedContainerIdentifier,
                    userRecordName: userRecordName
                )
                : nil
            let preloadedAccountSnapshot: TrackStore.PreparedPointSnapshot?
            if Self.shouldPreloadAccountSnapshot(
                activeAccountScope: store.activeCloudAccountScope,
                resolvedAccountScope: accountScope
            ) {
                preloadedAccountSnapshot = try await store
                    .preloadAccountPointsForBinding(
                        accountScope: accountScope,
                        legacyAccountScope: legacyAccountScope
                    )
            } else {
                preloadedAccountSnapshot = nil
            }
            guard !Task.isCancelled,
                  expectedAccountGeneration == accountChangeGeneration,
                  settings.locationStorageMode.usesICloud,
                  (allowDuringStorageModeChange || !storageModeChangeIsPending),
                  !store.requiresLegacyAccountVerification else {
                return store.activeCloudAccountScope != nil
            }
            _ = try store.bind(
                toCloudAccountScope: accountScope,
                legacyCloudAccountScope: legacyAccountScope,
                verifiedRemoteRecordIDs: [],
                preloadedAccountSnapshot: preloadedAccountSnapshot
            )
            return store.activeCloudAccountScope != nil
        } catch {
            return store.activeCloudAccountScope != nil
        }
    }

    @discardableResult
    func refreshNow(
        resumesPausedRetry: Bool = true,
        abortsOnDeferredRetry: Bool = false,
        onCloudTicketEnqueued: ((UInt64) -> Void)? = nil
    ) async -> Bool {
        // A structured background child may first reach this actor after its
        // lease expired. It cannot create a new ticket or shared worker then.
        guard !Task.isCancelled else { return false }
        guard settings.locationStorageMode.usesICloud,
              !storageModeChangeIsPending else {
            if !settings.locationStorageMode.usesICloud { status = .disabled }
            return false
        }
        let ticket = enqueueExternalDemand(
            [.upload, .pull],
            resumesPausedRetry: resumesPausedRetry,
            awaitsCompletion: true
        )
        onCloudTicketEnqueued?(ticket)
        _ = startWorker()
        return await waitForDemandCompletion(
            ticket,
            abortsOnDeferredRetry: abortsOnDeferredRetry
        )
    }

    /// Queues launch/activation maintenance without making the app lifecycle
    /// wait behind a CloudKit request that may ignore cancellation. The worker
    /// still acquires the shared arbiter before any private-database access.
    func requestLifecycleRefresh() {
        guard settings.locationStorageMode.usesICloud else {
            status = .disabled
            return
        }
        guard !storageModeChangeIsPending else { return }
        _ = enqueueExternalDemand(
            Self.lifecycleRefreshDemand,
            resumesPausedRetry: Self.lifecycleRefreshResumesPausedRetry,
            awaitsCompletion: Self.lifecycleRefreshAwaitsCompletion
        )
        _ = startWorker()
    }

    /// Unlike passive maintenance, opening/returning to the app may retry a
    /// previous local backoff or account pause. The shared account arbiter and
    /// server not-before dates still gate all CloudKit database requests.
    func requestAppActivationRefresh(now: Date = Date()) {
        guard settings.locationStorageMode.usesICloud,
              !storageModeChangeIsPending else {
            requestLifecycleRefresh()
            return
        }
        // An existing worker is already synchronizing. Activation must not
        // queue another full pass behind the same healthy request.
        guard worker == nil else { return }
        let resumesLocalRetry = CloudAutomaticRefreshPolicy
            .shouldRecoverOnAppActivation(
                now: now,
                lastActivation: lastAppActivationRefreshDate,
                userPause: userRequestedRetryNotBefore
            )
        if resumesLocalRetry { lastAppActivationRefreshDate = now }
        _ = enqueueExternalDemand(
            Self.lifecycleRefreshDemand,
            resumesPausedRetry: resumesLocalRetry,
            awaitsCompletion: Self.lifecycleRefreshAwaitsCompletion,
            now: now
        )
        _ = startWorker(now: now)
    }

    @discardableResult
    func refreshNowForUserInteraction() async -> Bool {
        if worker == nil,
           let pages = pendingRemoteChangePages,
           let flight = pages.inFlightPage,
           !flight.isCompleted {
            // An explicit Retry may replace a genuinely hung read. Keep the
            // already accepted pages and restart only the unfinished page.
            pages.discardInFlightPage()
        }
        if worker == nil {
            for query in pendingRemoteQueries.values
            where query.inFlightPage.map({ !$0.isCompleted }) ?? false {
                query.discardInFlightPage()
            }
        }
        return await runUserInitiatedOperation { [weak self] in
            guard let self else { return false }
            return await self.refreshNow()
        }
    }

    private func clearLocationZoneRecoveryState() {
        pendingZoneRecovery = nil
        locationZoneRecoveryTarget = nil
        requiresLocationZoneRecovery = false
    }

    @discardableResult
    func reestablishLocationZone(
        mode: LocationZoneRecoveryMode
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard settings.locationStorageMode.usesICloud,
              !storageModeChangeIsPending,
              worker == nil else {
            if !settings.locationStorageMode.usesICloud {
                clearLocationZoneRecoveryState()
                status = .disabled
            }
            return false
        }
        guard requiresLocationZoneRecovery,
              let target = locationZoneRecoveryTarget,
              target.accountChangeGeneration == accountChangeGeneration,
              store.activeCloudAccountScope == target.accountScope else {
            clearLocationZoneRecoveryState()
            return false
        }
        let currentReplicaGenerationData: Data?
        do {
            currentReplicaGenerationData = try store.cloudLocalReplicaGenerationData(
                accountScope: target.accountScope
            )
        } catch {
            clearLocationZoneRecoveryState()
            return false
        }
        guard currentReplicaGenerationData == target.replicaGenerationData else {
            clearLocationZoneRecoveryState()
            return false
        }
        let recoveryRequest = PendingZoneRecovery(
            mode: mode,
            expectedAccountScope: target.accountScope,
            expectedAccountGeneration: target.accountChangeGeneration,
            expectedReplicaGenerationData: currentReplicaGenerationData
        )
        let ticket = enqueueExternalDemand(
            [.upload, .pull],
            resumesPausedRetry: true,
            awaitsCompletion: true
        )
        pendingZoneRecovery = recoveryRequest
        guard startWorker() != nil else {
            pendingZoneRecovery = nil
            return await waitForDemandCompletion(ticket)
        }
        return await waitForDemandCompletion(ticket)
    }

    @discardableResult
    func reestablishLocationZoneForUserInteraction(
        mode: LocationZoneRecoveryMode
    ) async -> Bool {
        if worker == nil,
           let pages = pendingRemoteChangePages,
           let flight = pages.inFlightPage,
           !flight.isCompleted {
            pages.discardInFlightPage()
        }
        if worker == nil {
            for query in pendingRemoteQueries.values
            where query.inFlightPage.map({ !$0.isCompleted }) ?? false {
                query.discardInFlightPage()
            }
        }
        return await runUserInitiatedOperation { [weak self] in
            guard let self else { return false }
            return await self.reestablishLocationZone(mode: mode)
        }
    }

    @discardableResult
    func updateLocationStorageMode(
        _ newMode: LocationStorageMode,
        dailyGPX dailyGPXOverride: DailyGPXExportService? = nil
    ) async -> Bool {
        let oldMode = settings.locationStorageMode
        guard newMode != oldMode else { return true }
        guard !storageModeChangeIsPending else { return false }

        storageModeChangeIsPending = true
        let initialAccountGeneration = accountChangeGeneration
        let initialAccountScope = store.activeCloudAccountScope
        let needsReadOnlyTransitionPull = newMode == .localOnly
            || (oldMode == .iCloudOnly && newMode.retainsLocalCopy)
        storageModeChangeNeedsReadOnlyPull = needsReadOnlyTransitionPull
        let metadataTransitionLease = newMode == .localOnly
            && enablesSystemSideEffects
            ? MetadataCloudSyncService.shared.beginLocalOnlyTransition()
            : nil
        defer {
            if let metadataTransitionLease {
                MetadataCloudSyncService.shared.endLocalOnlyTransition(
                    metadataTransitionLease
                )
            }
            storageModeChangeIsPending = false
            storageModeChangeNeedsReadOnlyPull = false
            if settings.locationStorageMode.usesICloud {
                // A read-only transition may have consumed an upload demand
                // while the old cloud mode remained active after a failure.
                if needsReadOnlyTransitionPull && store.hasPendingUpload {
                    _ = enqueueTrackedDemand(.upload)
                }
                _ = startWorker()
            }
        }
        func abortForCloudAccountChange() -> Bool {
            status = .unavailable(
                L10n.format(
                    "更改保存位置失败：%@",
                    TrackStore.AccountScopeError.changed.localizedDescription
                )
            )
            if oldMode.usesICloud {
                _ = enqueueExternalDemand(
                    .all,
                    resumesPausedRetry: true,
                    awaitsCompletion: false
                )
            }
            return false
        }

        if newMode == .localOnly {
            // Cancellation cannot retract a CloudKit write already dispatched.
            // Keep the old mode visible until each such request has settled.
            invalidateActiveWorker()
            guard await waitForActiveCloudWritesToFinish() else { return false }
            if let metadataTransitionLease {
                guard await MetadataCloudSyncService.shared
                    .waitForInFlightSavesToSettle(metadataTransitionLease) else {
                    status = .unavailable(
                        L10n.text("写入信息仍在同步，请稍后再更改保存位置。")
                    )
                    return false
                }
            }
        }
        if oldMode.usesICloud,
           accountChangeGeneration != initialAccountGeneration
            || (initialAccountScope != nil
                && store.activeCloudAccountScope != initialAccountScope) {
            return abortForCloudAccountChange()
        }

        // iCloud-only keeps just an offline upload queue on disk. Before a
        // mode that promises a durable local copy is enabled, refresh the full
        // cloud history so the new local copy is complete.
        if oldMode == .iCloudOnly, newMode.retainsLocalCopy {
            guard await refreshForStorageModeTransition(
                pullOnly: true
            ) else {
                if accountChangeGeneration != initialAccountGeneration {
                    return abortForCloudAccountChange()
                }
                return false
            }
        }
        // A local+iCloud replica starts on an unbound staging file until
        // CloudKit confirms the active account. When persisted history exists
        // on disk, bind the local account replica (read-only, zero cloud
        // writes) before committing the mode switch so an empty staging
        // snapshot cannot overwrite locations-local or skip compacting the
        // account-scoped replica.
        if oldMode == .localAndICloud,
           store.requiresCloudAccountBindingBeforeStorageModeSwitch(to: newMode) {
            let bound = await bindLocalAccountHistoryIfNeeded(
                allowDuringStorageModeChange: true
            )
            guard bound, !Task.isCancelled else {
                if !Task.isCancelled,
                   accountChangeGeneration != initialAccountGeneration {
                    return abortForCloudAccountChange()
                }
                status = .unavailable(
                    L10n.text("尚未完成 iCloud 账户确认，请等待同步准备完成或联网后再更改保存位置。")
                )
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        if oldMode.usesICloud,
           accountChangeGeneration != initialAccountGeneration
            || (initialAccountScope != nil
                && store.activeCloudAccountScope != initialAccountScope)
            || (oldMode == .iCloudOnly && newMode.retainsLocalCopy
                && store.activeCloudAccountScope == nil) {
            return abortForCloudAccountChange()
        }
        let expectedAccountGeneration = accountChangeGeneration
        let expectedAccountScope = store.activeCloudAccountScope

        // A GPX export can already be writing to the old iCloud Drive URL.
        // Quiesce its file lane before publishing the new local-only choice;
        // rechecking the mode after export cannot undo a completed cloud write.
        let dailyGPX = dailyGPXOverride
            ?? (enablesSystemSideEffects ? DailyGPXExportService.shared : nil)
        if let dailyGPX {
            guard await dailyGPX.beginStorageModeTransition() else {
                status = .unavailable(
                    L10n.text("GPX 文件仍在写入，请稍后再更改保存位置。")
                )
                return false
            }
        }
        defer { dailyGPX?.endStorageModeTransition() }
        if let beforeCommitHook = beforeStorageModeCommitForTesting {
            beforeStorageModeCommitForTesting = nil
            await beforeCommitHook()
        }
        guard !Task.isCancelled else { return false }

        // The awaited ticket above belongs to a completed worker batch. New
        // recorder writes may already be queued, but autonomous workers stay
        // paused during this short storage transaction. Rebuild one demand
        // after the mode changes instead of waiting on unrelated later writes.
        invalidateActiveWorker()
        guard await waitForActiveLocalMergesToFinish() else { return false }
        guard !Task.isCancelled else { return false }
        // Re-verify account generation and cloud binding after all async waits
        // (including GPX export quiesce) so an intervening CKAccountChanged
        // cannot clear store.points and commit an empty local snapshot.
        if oldMode.usesICloud {
            guard accountChangeGeneration == expectedAccountGeneration,
                  store.activeCloudAccountScope == expectedAccountScope else {
                return abortForCloudAccountChange()
            }
        }
        discardPendingDemands(succeeded: false)

        do {
            try store.setStorageMode(newMode)
            settings.locationStorageMode = newMode
            verifiedLocationSetup = nil
            discardPendingRemoteChangePages()
            discardPendingRemoteQueries()
        } catch {
            status = .unavailable(
                L10n.format("更改保存位置失败：%@", error.localizedDescription)
            )
            if oldMode.usesICloud {
                _ = enqueueExternalDemand(
                    .all,
                    resumesPausedRetry: true,
                    awaitsCompletion: false
                )
            }
            return false
        }

        // A CloudKit Retry-After belongs to the account, not to the choice
        // between the two cloud-backed storage modes. Preserve that throttle
        // for cloud-to-cloud changes; clear it only when crossing the local-only
        // boundary.
        if !oldMode.usesICloud || !newMode.usesICloud {
            clearDeferredRetryState()
        }

        guard newMode.usesICloud else {
            volatileCloudChangeTokenDataByAccountScope.removeAll()
            clearFreshUploadRetryCredit()
            clearLocationZoneRecoveryState()
            status = .disabled
            return true
        }
        _ = enqueueExternalDemand(
            [.upload, .pull],
            resumesPausedRetry: true,
            awaitsCompletion: false
        )
        // The storage transaction is complete. The defer above starts this
        // reconciliation in the background so the picker can update at once.
        return true
    }

    private func refreshForStorageModeTransition(pullOnly: Bool) async -> Bool {
        let ticket = enqueueExternalDemand(
            pullOnly ? .pull : .all,
            resumesPausedRetry: true,
            awaitsCompletion: true
        )
        _ = startWorker(allowDuringStorageModeChange: true)
        return await waitForDemandCompletion(
            ticket,
            allowDuringStorageModeChange: true
        )
    }

    private func waitForActiveCloudWritesToFinish() async -> Bool {
        let deadline = Date().addingTimeInterval(max(requestTimeout, 30))
        while activeCloudWriteCount > 0 && !Task.isCancelled {
            if Date() >= deadline {
                status = .unavailable(
                    L10n.text("iCloud 正在完成已开始的写入，请稍后再更改保存位置。")
                )
                return false
            }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return false
            }
        }
        return activeCloudWriteCount == 0 && !Task.isCancelled
    }

    @discardableResult
    func updateLocationStorageModeForUserInteraction(
        _ newMode: LocationStorageMode
    ) async -> Bool {
        await runUserInitiatedOperation { [weak self] in
            guard let self else { return false }
            return await self.updateLocationStorageMode(newMode)
        }
    }

    /// Stops CloudKit work when iOS revokes background execution time. The
    /// consumed demand is restored by `drainDemands` and receives a bounded
    /// retry, so expiration cannot silently lose an upload or pull request.
    func cancelActiveSyncForBackgroundExpiration(
        serving tickets: Set<UInt64>
    ) {
        guard settings.locationStorageMode.usesICloud,
              Self.backgroundExpirationOwnsActiveWorker(
                tickets: tickets,
                activeBatchAfterGeneration: activeBatchAfterGeneration,
                activeBatchThroughGeneration: activeBatchThroughGeneration,
                pendingBatchAfterGeneration:
                    demandCompletions.lastTakenThroughGeneration,
                pendingBatchThroughGeneration:
                    demandCompletions.pendingThroughGeneration,
                hasWorker: worker != nil
              ) else { return }
        retainDemandForDeferredRetry(
            .all,
            accountScope: nil,
            retryDate: nextLocalFallbackRetryDate(),
            observedFreshGeneration:
                activeFreshRetryCreditGeneration,
            advancesLocalBackoff: true
        )
        invalidateActiveWorker()
        status = .unavailable(L10n.text("同步已暂停，将稍后重试"))
    }

    /// Ends the visible wait without discarding the upload/pull request. The
    /// operation is cancelled, while a durable retry remains available for a
    /// later automatic attempt or an explicit retry by the user.
    func cancelActiveSyncForUserInitiatedTimeout() {
        guard settings.locationStorageMode.usesICloud else {
            status = .disabled
            return
        }
        let timeoutMessage = timedOutSyncMessage()
        logger.error(
            "CloudKit sync timed out in phase \(self.activeSyncPhase?.rawValue ?? "unknown", privacy: .public)"
        )
        retainDemandForDeferredRetry(
            .all,
            accountScope: nil,
            retryDate: nextLocalFallbackRetryDate(),
            observedFreshGeneration:
                activeFreshRetryCreditGeneration,
            advancesLocalBackoff: true
        )
        invalidateActiveWorker()
        status = .unavailable(timeoutMessage)
    }

    /// An explicit stop is not a CloudKit failure and must not increase the
    /// automatic retry backoff. The coalesced demand remains durable.
    func stopActiveSyncForUserRequest() {
        userRequestStopGeneration &+= 1
        pendingZoneRecovery = nil
        guard settings.locationStorageMode.usesICloud else {
            clearLocationZoneRecoveryState()
            status = .disabled
            return
        }
        discardPendingRemoteChangePages()
        discardPendingRemoteQueries()
        // A fresh recorder sample must not undo an explicit Stop merely
        // because the previous network attempt started more than 30s ago.
        userRequestedRetryNotBefore = Date().addingTimeInterval(
            Self.fallbackAutomaticRetryInterval
        )
        retainDemandForDeferredRetry(
            .all,
            accountScope: nil,
            retryDate: nextLocalFallbackRetryDate(),
            observedFreshGeneration:
                activeFreshRetryCreditGeneration,
            advancesLocalBackoff: false
        )
        invalidateActiveWorker()
        status = .unavailable(
            L10n.text("同步已暂停，将稍后重试")
        )
    }

    var nextAutomaticRetryDate: Date? {
        guard settings.locationStorageMode.usesICloud,
              !deferredRetryDemands.isEmpty else { return nil }
        return automaticRetryNotBefore
    }

    var hasFreshLocationAwaitingUpload: Bool {
        settings.locationStorageMode.usesICloud
            && freshUploadRetryCredit.hasPendingCredit
    }

    /// User-facing status that includes the durable retry time. This prevents
    /// a valid CloudKit Retry-After from looking like an unresponsive button.
    var visibleStatusLabel: String {
        guard case .unavailable = status,
              let retryDate = nextAutomaticRetryDate,
              retryDate > Date() else {
            return status.label
        }
        return L10n.format(
            "暂不可用，%@ 自动重试",
            retryDate.formatted(date: .omitted, time: .shortened)
        )
    }

    /// A CloudKit server not-before date cannot be bypassed by tapping Retry.
    /// Surface the exact wait instead of silently accepting a no-op.
    var userInitiatedRetryWaitMessage: String? {
        let now = Date()
        guard let retryDate = automaticRetryNotBefore,
              Self.mustWaitForServerRetry(
                retryDate: retryDate,
                enforcesServerNotBefore: automaticRetryEnforcesServerNotBefore,
                now: now
              ) else { return nil }
        return L10n.format(
            "iCloud 要求稍后重试，将于 %@ 自动恢复同步。",
            retryDate.formatted(date: .omitted, time: .shortened)
        )
    }

    var blocksAutomaticPendingRecovery: Bool {
        !deferredRetryDemands.isEmpty
            && automaticRetryNotBefore == nil
            && automaticRetryIsPaused
    }

    var hasActiveSync: Bool {
        worker != nil
    }

    static func shouldDeferScheduledGPXCloudRefresh(
        storageUsesICloud: Bool,
        nextAutomaticRetryDate: Date?,
        blocksAutomaticPendingRecovery: Bool,
        now: Date
    ) -> Bool {
        guard storageUsesICloud else { return false }
        if blocksAutomaticPendingRecovery { return true }
        return nextAutomaticRetryDate.map { $0 > now } ?? false
    }

    static func backgroundExpirationOwnsActiveWorker(
        tickets: Set<UInt64>,
        activeBatchAfterGeneration: UInt64?,
        activeBatchThroughGeneration: UInt64?,
        pendingBatchAfterGeneration: UInt64 = 0,
        pendingBatchThroughGeneration: UInt64? = nil,
        hasWorker: Bool
    ) -> Bool {
        guard hasWorker,
              !tickets.isEmpty else { return false }
        if let activeBatchAfterGeneration,
           let activeBatchThroughGeneration {
            return tickets.contains { ticket in
                ticket > activeBatchAfterGeneration
                    && ticket <= activeBatchThroughGeneration
            }
        }
        // `startWorker` creates its task synchronously, then the MainActor may
        // deliver expiration before `drainDemands` has taken the batch. In that
        // narrow window the pending range is exactly the work this worker will
        // own, so cancelling it cannot touch an older active batch.
        guard let pendingBatchThroughGeneration else { return false }
        return tickets.contains { ticket in
            ticket > pendingBatchAfterGeneration
                && ticket <= pendingBatchThroughGeneration
        }
    }

    /// Runs only a time-gated deferred retry. Returning `false` means either
    /// there is no automatic retry or its server not-before date has not
    /// arrived; callers can then perform other background recovery work.
    @discardableResult
    func retryDeferredDemandsIfDue(
        now: Date = Date(),
        onCloudTicketEnqueued: ((UInt64) -> Void)? = nil
    ) async -> Bool {
        guard settings.locationStorageMode.usesICloud,
              !storageModeChangeIsPending,
              !deferredRetryDemands.isEmpty,
              let retryDate = automaticRetryNotBefore else { return false }
        guard retryDate <= now else {
            armAutomaticRetryWakeIfNeeded(now: now)
            return false
        }

        retryWakeTask?.cancel()
        retryWakeTask = nil
        retryWakeDate = nil
        automaticRetryNotBefore = nil
        automaticRetryEnforcesServerNotBefore = false
        automaticRetryIsPaused = false
        let ticket = enqueueTrackedDemand(
            deferredRetryDemands,
            awaitsCompletion: true
        )
        onCloudTicketEnqueued?(ticket)
        _ = startWorker(now: now)
        _ = await waitForDemandCompletion(ticket)
        return true
    }

    @discardableResult
    func refreshGPXIfDue(
        captureContext: GPXLocationCaptureContext? = nil,
        recoverOverdueCaptureOnActivation: Bool = false,
        onCloudTicketEnqueued: ((UInt64) -> Void)? = nil
    ) async -> Bool {
        guard enablesSystemSideEffects, !Task.isCancelled else { return false }
        #if os(iOS)
        let captureLocation: (@MainActor (GPXLocationCaptureContext) async -> Bool)?
        if LocalLocationCapture.isSupported {
            captureLocation = { context in
                await LocationRecorder.shared.requestAutomaticGPXLocationAndWait(in: context, timeout: 12)
            }
        } else {
            captureLocation = nil
        }
        #else
        let captureLocation: (@MainActor (GPXLocationCaptureContext) async -> Bool)? = nil
        #endif
        return await performScheduledGPXRefreshIfDue(
            dailyGPX: .shared, captureContext: captureContext,
            recoverOverdueCaptureOnActivation: recoverOverdueCaptureOnActivation,
            captureLocation: captureLocation, onCloudTicketEnqueued: onCloudTicketEnqueued
        )
    }

    /// The same scheduled execution path accepts isolated file and capture
    /// dependencies, so cancellation and history changes can be verified
    /// without enabling live account observers or touching shared services.
    @discardableResult
    func performScheduledGPXRefreshIfDue(
        dailyGPX: DailyGPXExportService,
        captureContext: GPXLocationCaptureContext? = nil,
        recoverOverdueCaptureOnActivation: Bool = false,
        now: () -> Date = { Date() },
        captureLocation: (@MainActor (GPXLocationCaptureContext) async -> Bool)? = nil,
        onCloudTicketEnqueued: ((UInt64) -> Void)? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let attemptDate = now()
        let expectedHistoryGeneration = store.locationCaptureHistoryGeneration
        let expectedAccountGeneration = accountChangeGeneration
        let expectedAutomaticGeneration = settings.automaticGPXActivationGeneration
        let expectedStorageMode = settings.locationStorageMode
        func contextIsCurrent() -> Bool {
            !Task.isCancelled
                && store.locationCaptureHistoryGeneration == expectedHistoryGeneration
                && accountChangeGeneration == expectedAccountGeneration
                && settings.automaticGPXActivationGeneration == expectedAutomaticGeneration
                && settings.locationStorageMode == expectedStorageMode
        }
        let canCaptureLocation = captureContext != nil && captureLocation != nil
        let plan = dailyGPX.scheduledRefreshPlan(
            now: attemptDate,
            canCaptureLocation: canCaptureLocation,
            ignoringRetryAfter: recoverOverdueCaptureOnActivation
        )
        guard !scheduledGPXRefreshIsInProgress, plan.isDue else { return false }

        scheduledGPXRefreshIsInProgress = true
        defer {
            scheduledGPXRefreshIsInProgress = false
            if contextIsCurrent(), deferredPostSyncGPXRefresh.consume() {
                scheduleGPXRefreshAfterCloudSync()
            }
            // A location can arrive after this refresh's CloudKit batch but
            // before the final GPX write returns. It was intentionally queued
            // without a competing worker; hand it off now instead of leaving
            // it for a much later BGTask opportunity. startWorker still honors
            // an authoritative CloudKit Retry-After or an account pause.
            if contextIsCurrent() {
                _ = startWorker()
            }
            #if os(iOS)
            if enablesSystemSideEffects {
                BackgroundScheduler.shared.scheduleNext()
            }
            #endif
        }

        let timedLocationIsDue = dailyGPX.timedLocationUpdateIsDue(
            now: attemptDate,
            ignoringRetryAfter: recoverOverdueCaptureOnActivation
        )
        var locationCaptureWasRequested = false
        var didPersistScheduledLocation = false
        if timedLocationIsDue, let captureContext, let captureLocation {
            locationCaptureWasRequested = true
            // A real one-shot sample lets a stationary user leave one anchor
            // per scheduled opportunity. Existing points may still be exported
            // after a failure, but that failure must keep a short retry pending.
            didPersistScheduledLocation = await captureLocation(captureContext)
            guard contextIsCurrent() else { return true }
        }
        let locationCaptureRequiresRetry = DailyGPXPlan
            .scheduledLocationCaptureRequiresRetry(
                wasRequested: locationCaptureWasRequested,
                didPersistNewPoint: didPersistScheduledLocation
            )
        if locationCaptureWasRequested, didPersistScheduledLocation {
            dailyGPX.recordScheduledLocationCaptureSucceeded(at: now())
        }
        // A due real capture must not suppress overnight catch-up. Let its
        // callback close the previous cadence first; if capture fails, the
        // last durable location can still supply the missed stationary times.
        switch dailyGPX.attemptStationaryCarryForwardIfDue(now: attemptDate) {
        case .saved(let stationaryPoint):
            noteLocalMutation([stationaryPoint])
        case .failed:
            if locationCaptureRequiresRetry {
                dailyGPX.recordScheduledLocationCaptureFailed(at: now())
            }
            return true
        case .notDue:
            break
        }

        // A fresh durable GPS point advances only the capture clock. Leave
        // file/Cloud retries deferred instead of restarting them every minute.
        if !plan.refreshesFiles {
            if locationCaptureRequiresRetry {
                dailyGPX.recordScheduledLocationCaptureFailed(at: now())
            }
            return true
        }

        let localExportDate = now()
        let hadPointsBeforeCloud = dailyGPX.hasExportablePoints(
            through: localExportDate
        )
        let cloudRefreshWasDeferred = Self
            .shouldDeferScheduledGPXCloudRefresh(
                storageUsesICloud: settings.locationStorageMode.usesICloud,
                nextAutomaticRetryDate: nextAutomaticRetryDate,
                blocksAutomaticPendingRecovery:
                    blocksAutomaticPendingRecovery,
                now: localExportDate
            )

        // Start CloudKit before awaiting GPX. File coordination and parsing
        // run on the GPX file actor, so neither path holds up the other. A
        // future server/local retry date remains authoritative: this scheduled
        // GPX task completes locally instead of polling until BGTask expiry.
        async let cloudRefreshResult = refreshCloudForScheduledGPX(
            deferred: cloudRefreshWasDeferred,
            onCloudTicketEnqueued: onCloudTicketEnqueued
        )
        let exportedBeforeCloud = await dailyGPX
            .exportPendingDatesAndCurrentDayInBackground(
                now: localExportDate,
                advancesSchedule: !locationCaptureRequiresRetry
            )
        guard contextIsCurrent() else { return true }

        let cloudRefreshOutcome = await cloudRefreshResult
        guard contextIsCurrent() else { return true }
        let cloudRefreshSucceeded = cloudRefreshOutcome == .succeeded
        let completionDate = now()
        let cloudRefreshIsDeferred = cloudRefreshWasDeferred
            || (!cloudRefreshSucceeded
                && Self.shouldDeferScheduledGPXCloudRefresh(
                    storageUsesICloud:
                        settings.locationStorageMode.usesICloud,
                    nextAutomaticRetryDate: nextAutomaticRetryDate,
                    blocksAutomaticPendingRecovery:
                        blocksAutomaticPendingRecovery,
                    now: completionDate
                ))
        let hasPointsAfterCloud = dailyGPX.hasExportablePoints(
            through: completionDate
        )
        // A successful first pass clears only the mutation revision it wrote.
        // Any durable marker still present here arrived during/after that pass.
        // It must win even when Cloud failed, deferred, or only the caller's
        // bounded wait timed out. A failed first pass keeps its own retryAfter
        // and is deliberately not retried immediately here.
        let exportedAfterCloud: Bool
        let needsAfterCloudExport = Self.scheduledGPXNeedsAfterCloudExport(
            hadPointsBeforeCloud: hadPointsBeforeCloud,
            hasPointsAfterCloud: hasPointsAfterCloud,
            firstExportSucceeded: exportedBeforeCloud,
            hasPendingMutationsAfterFirstExport:
                dailyGPX.hasPendingGPXMutations,
            cloudOutcome: cloudRefreshOutcome
        )
        if needsAfterCloudExport {
            exportedAfterCloud = await dailyGPX
                .exportPendingDatesAndCurrentDayInBackground(
                now: completionDate,
                advancesSchedule: !locationCaptureRequiresRetry
            )
            guard contextIsCurrent() else { return true }
        } else {
            exportedAfterCloud = false
        }

        if locationCaptureRequiresRetry {
            // Writing an unchanged file is not a successful scheduled location
            // sample. Retry soon instead of hiding the failure for 2/4 hours.
            dailyGPX.recordScheduledLocationCaptureFailed(at: completionDate)
        } else if !hasPointsAfterCloud,
                  Self.emptyScheduledGPXCheckMayComplete(
                    storageUsesICloud:
                        settings.locationStorageMode.usesICloud,
                    cloudOutcome: cloudRefreshOutcome,
                    cloudHasDurableDeferral: cloudRefreshIsDeferred
                  ) {
            // Throttle genuinely empty successful checks, but the plan ignores
            // this timestamp as soon as the first point of the day appears.
            // Cloud's durable retry remains separately scheduled. A timed-out
            // waiter also completes locally: its shared worker is still alive,
            // and a later remote mutation triggers the post-sync GPX pass.
            dailyGPX.recordScheduledRefreshCompleted(at: completionDate)
        } else if hasPointsAfterCloud {
            let requiredExportSucceeded = needsAfterCloudExport
                ? exportedAfterCloud
                : exportedBeforeCloud
            if !requiredExportSucceeded {
                dailyGPX.recordScheduledRefreshFailed(at: completionDate)
            }
        } else {
            dailyGPX.recordScheduledRefreshFailed(at: completionDate)
        }
        return true
    }

    private func refreshCloudForScheduledGPX(
        deferred: Bool,
        onCloudTicketEnqueued: ((UInt64) -> Void)?
    ) async -> ScheduledGPXCloudRefreshOutcome {
        guard !deferred else { return .deferred }
        let now = Date()
        guard !Self.shouldDeferScheduledGPXCloudRefresh(
            storageUsesICloud: settings.locationStorageMode.usesICloud,
            nextAutomaticRetryDate: nextAutomaticRetryDate,
            blocksAutomaticPendingRecovery: blocksAutomaticPendingRecovery,
            now: now
        ) else { return .deferred }
        // Keep the worker alive in the background, but bound this scheduled
        // caller's ticket. CloudKit can delay a request callback (and even its
        // cancellation callback) indefinitely; without an independent waiter
        // deadline, `scheduledGPXRefreshIsInProgress` could block every later
        // scheduled export. Cancelling refreshNow cancels only its completion
        // ticket, not the shared worker or its durable demand.
        return await withTaskGroup(
            of: ScheduledGPXCloudRefreshOutcome.self,
            returning: ScheduledGPXCloudRefreshOutcome.self
        ) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return .failed }
                let succeeded = await self.refreshNow(
                    resumesPausedRetry:
                        Self.scheduledGPXResumesPausedRetry,
                    abortsOnDeferredRetry:
                        Self.scheduledGPXAbortsOnDeferredRetry,
                    onCloudTicketEnqueued: onCloudTicketEnqueued
                )
                return succeeded ? .succeeded : .failed
            }
            group.addTask {
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(
                            Self.scheduledGPXCloudWaitTimeout
                                * 1_000_000_000
                        )
                    )
                } catch {
                    return .failed
                }
                return .timedOut
            }
            let firstResult = await group.next() ?? .failed
            group.cancelAll()
            return firstResult
        }
    }

    private func enqueueExternalDemand(
        _ demand: SyncDemand,
        resumesPausedRetry: Bool,
        awaitsCompletion: Bool,
        now: Date = Date()
    ) -> UInt64 {
        if resumesPausedRetry {
            userRequestedRetryNotBefore = nil
        }
        let ticket = enqueueTrackedDemand(
            demand,
            awaitsCompletion: awaitsCompletion
        )
        // An explicit refresh may retry a non-transient failure. Passive local
        // mutations only join the queue, and no caller can bypass a CloudKit
        // server not-before date.
        if let retryDate = automaticRetryNotBefore {
            if retryDate <= now {
                automaticRetryIsPaused = false
            } else if resumesPausedRetry,
                      Self.canResumeDeferredRetryManually(
                        retryDate: retryDate,
                        enforcesServerNotBefore:
                            automaticRetryEnforcesServerNotBefore,
                        now: now
                      ) {
                // Persist a due timestamp before starting the new attempt.
                // If the process exits mid-request, launch recovery can replay
                // the durable demand instead of leaving it paused forever.
                automaticRetryNotBefore = now
                automaticRetryEnforcesServerNotBefore = false
                automaticRetryIsPaused = false
                retryWakeTask?.cancel()
                retryWakeTask = nil
                retryWakeDate = nil
                persistDeferredRetryState()
            }
        } else if deferredRetryDemands.isEmpty || resumesPausedRetry {
            automaticRetryIsPaused = false
        }
        return ticket
    }

    /// A newly persisted location is a new reason to try an upload, not just
    /// another copy of the failed request. Pull forward only app-calculated
    /// retry dates. A CloudKit Retry-After and an indefinite permission/account
    /// pause remain authoritative. The cooldown and persisted rearm gate
    /// coalesce rapid recorder callbacks onto bounded absolute wake dates.
    private func accelerateDeferredRetryForFreshLocation(
        now: Date,
        schedulesRecovery: Bool = true
    ) {
        guard freshUploadRetryCredit.hasPendingCredit,
              !deferredRetryDemands.isEmpty else { return }
        deferredRetryDemands.formUnion(.upload)

        let previousRetryDate = automaticRetryNotBefore
        let decision = Self.freshLocationRetryDecision(
            retryDate: automaticRetryNotBefore,
            enforcesServerNotBefore:
                automaticRetryEnforcesServerNotBefore,
            isPaused: automaticRetryIsPaused,
            lastAttemptDate: lastCloudAttemptDate,
            retryCreditNotBefore:
                freshUploadRetryCredit.rearmNotBefore,
            userRequestedRetryNotBefore: userRequestedRetryNotBefore,
            now: now
        )
        automaticRetryNotBefore = decision.retryDate
        automaticRetryIsPaused = decision.isPaused
        if previousRetryDate != decision.retryDate {
            automaticRetryEnforcesServerNotBefore = false
            retryWakeTask?.cancel()
            retryWakeTask = nil
            retryWakeDate = nil
        }
        persistDeferredRetryState()
        if schedulesRecovery {
            armAutomaticRetryWakeIfNeeded(now: now)
            #if os(iOS)
            if enablesSystemSideEffects {
                BackgroundScheduler.shared.scheduleNext()
            }
            #endif
        }
    }

    @discardableResult
    private func enqueueTrackedDemand(
        _ demand: SyncDemand,
        awaitsCompletion: Bool = false
    ) -> UInt64 {
        demands.enqueue(demand)
        return demandCompletions.enqueue(
            awaitsCompletion: awaitsCompletion
        )
    }

    private func runUserInitiatedOperation(
        _ operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        userInteractionGeneration &+= 1
        let interactionGeneration = userInteractionGeneration
        let gate = ICloudInteractionDeadlineGate<Bool>()
        let operationTask = Task { @MainActor in
            guard !Task.isCancelled,
                  self.userInteractionGeneration == interactionGeneration else {
                gate.resolve(.completed(false))
                return
            }
            let succeeded = await operation()
            gate.resolve(.completed(succeeded))
        }
        gate.installCancellation {
            operationTask.cancel()
        }
        let deadlineTask = Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                try await self.workerProgressWatchdog.waitForInactivity(
                    timeout: .seconds(self.manualInactivityTimeout)
                )
            } catch {
                return
            }
            guard !Task.isCancelled, !gate.isResolved else { return }
            if let self,
               self.userInteractionGeneration == interactionGeneration,
               self.worker != nil,
               self.activeWorkerGeneration != nil,
               self.activeSyncPhase == .waitingForTurn {
                // The location pass has not started a CloudKit request: a
                // peer still owns the shared turn. End only the visible wait.
                // Resolving first clears the gate's cancellation callback,
                // so the original ticket and queued worker continue normally.
                gate.resolve(.completed(false))
                return
            }
            gate.cancelPendingOperation()
            if self?.userInteractionGeneration == interactionGeneration {
                self?.logger.error("CloudKit manual sync waited without progress")
                self?.cancelActiveSyncForUserInitiatedTimeout()
            }
            gate.resolve(.timedOut)
        }

        defer {
            deadlineTask.cancel()
            gate.cancelPendingOperation()
        }
        let outcome = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            Task { @MainActor in
                gate.cancelPendingOperation()
                gate.resolve(.completed(false))
            }
        })
        guard !Task.isCancelled else { return false }
        switch outcome {
        case .completed(let succeeded):
            return succeeded
        case .timedOut:
            return false
        }
    }

    private func waitForDemandCompletion(
        _ ticket: UInt64,
        abortsOnDeferredRetry: Bool = false,
        allowDuringStorageModeChange: Bool = false
    ) async -> Bool {
        defer {
            if Task.isCancelled {
                demandCompletions.cancel(ticket: ticket)
            }
        }

        while !Task.isCancelled {
            if let result = demandCompletions.takeResult(for: ticket) {
                return result
            }
            if abortsOnDeferredRetry, !deferredRetryDemands.isEmpty {
                demandCompletions.cancel(ticket: ticket)
                return false
            }
            _ = startWorker(
                allowDuringStorageModeChange: allowDuringStorageModeChange
            )
            do {
                // Poll the small MainActor-owned completion ledger instead of
                // awaiting Task.value. Waiting on a CloudKit task directly is
                // not cancellation-responsive when the framework delays the
                // task's cancellation callback.
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                break
            }
        }
        demandCompletions.cancel(ticket: ticket)
        return false
    }

    private func discardPendingDemands(succeeded: Bool) {
        guard !demands.isEmpty else { return }
        _ = demands.takePending()
        if let throughGeneration = demandCompletions.takePendingBatch() {
            demandCompletions.finishBatch(
                through: throughGeneration,
                succeeded: succeeded
            )
        }
    }

    private func waitForActiveLocalMergesToFinish() async -> Bool {
        while activeLocalMergeCount > 0, !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return false
            }
        }
        return activeLocalMergeCount == 0 && !Task.isCancelled
    }

    private func finishActiveLocalMerge() {
        activeLocalMergeCount = max(0, activeLocalMergeCount - 1)
        if activeLocalMergeCount == 0,
           worker == nil,
           !demands.isEmpty,
           !automaticRetryIsPaused,
           !storageModeChangeIsPending {
            _ = startWorker()
        }
    }

    private func invalidateActiveWorker(
        expectedGeneration: UInt64? = nil,
        cancel: Bool = true
    ) {
        if let expectedGeneration,
           activeWorkerGeneration != expectedGeneration {
            return
        }
        // Stop is synchronous even if the old interaction's cancellation
        // handler is still queued. Its timer must never cancel a new worker.
        userInteractionGeneration &+= 1
        if let throughGeneration = activeBatchThroughGeneration {
            demandCompletions.finishBatch(
                through: throughGeneration,
                succeeded: false
            )
        }
        let stalledWorker = worker
        workerProgressWatchdog.stop()
        worker = nil
        activeWorkerGeneration = nil
        activeBatchAfterGeneration = nil
        activeBatchThroughGeneration = nil
        activeFreshRetryCreditGeneration = nil
        activeSyncPhase = nil
        resetVisibleSyncWindow()
        if cancel {
            stalledWorker?.cancel()
        }
        activeCloudWorkerLease?.release()
        activeCloudWorkerLease = nil
    }

    private func resetVisibleSyncWindow() {
        visibleSyncWindowGeneration &+= 1
        workerTimeoutTask?.cancel()
        workerTimeoutTask = nil
        visibleSyncWindowExpired = false
    }

    private func scheduleWorkerTimeoutIfNeeded() {
        guard workerTimeoutTask == nil, !visibleSyncWindowExpired else { return }
        visibleSyncWindowGeneration &+= 1
        let generation = visibleSyncWindowGeneration
        let timeout = workerInactivityTimeout
        workerTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(
                        timeout * 1_000_000_000
                    )
                )
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.visibleSyncWindowGeneration == generation else {
                return
            }
            self.workerTimeoutTask = nil
            guard self.worker != nil else { return }
            // A large, healthy first snapshot can legitimately take longer
            // than the visible-progress window. This flag survives bounded
            // replacement workers, so a busy recorder cannot restart the
            // spinner every time another frozen upload page begins.
            self.visibleSyncWindowExpired = true
            self.status = .unavailable(
                L10n.text("同步仍在后台进行，完成后会自动更新。")
            )
        }
    }

    private func scheduleGPXRefreshAfterCloudSync() {
        guard enablesSystemSideEffects else { return }
        guard !scheduledGPXRefreshIsInProgress else {
            deferredPostSyncGPXRefresh.markPending()
            return
        }
        postSyncGPXRefreshTask?.cancel()
        postSyncGPXRefreshTask = Task { @MainActor [weak self] in
            do {
                // Let settings actions consume their completed sync ticket and
                // repaint before file coordination begins. GPX remains a
                // separate, durable follow-up because mutation markers were
                // persisted during the CloudKit merge.
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return
            }
            guard let self else { return }
            self.postSyncGPXRefreshTask = nil
            guard !self.storageModeChangeIsPending else { return }
            guard !self.scheduledGPXRefreshIsInProgress else {
                self.deferredPostSyncGPXRefresh.markPending()
                return
            }
            let dailyGPX = DailyGPXExportService.shared
            guard dailyGPX.postSyncRefreshIsDue() else { return }
            _ = await dailyGPX
                .exportPendingDatesAndCurrentDayInBackground()
        }
    }

    @discardableResult
    func startWorker(
        now: Date = Date(),
        allowDuringStorageModeChange: Bool = false
    ) -> Task<Void, Never>? {
        if let worker { return worker }
        guard !demands.isEmpty else { return nil }
        guard activeLocalMergeCount == 0 else { return nil }
        guard allowDuringStorageModeChange || !storageModeChangeIsPending else {
            return nil
        }

        if let pauseUntil = userRequestedRetryNotBefore, pauseUntil > now {
            automaticRetryNotBefore = Self.mergedAutomaticRetryDate(
                automaticRetryNotBefore, pauseUntil
            )
            automaticRetryIsPaused = true
            persistDeferredRetryState()
            armAutomaticRetryWakeIfNeeded(now: now)
            return nil
        }
        userRequestedRetryNotBefore = nil

        if let retryDate = automaticRetryNotBefore {
            guard retryDate <= now else {
                automaticRetryIsPaused = true
                armAutomaticRetryWakeIfNeeded(now: now)
                return nil
            }
            // Keep the on-disk date until the attempt succeeds or records a
            // replacement failure. If the process dies mid-request, launch
            // recovery sees the old (already due) date and safely retries.
            automaticRetryNotBefore = nil
            automaticRetryEnforcesServerNotBefore = false
            // A polling waiter can accept the deadline before its wake Task.
            // Resume here before cancelling that Task's pending resume.
            automaticRetryIsPaused = false
            retryWakeTask?.cancel()
            retryWakeTask = nil
            retryWakeDate = nil
        }
        guard !automaticRetryIsPaused else { return nil }

        lastCloudAttemptDate = now
        defaults.set(now, forKey: Self.lastCloudAttemptDefaultsKey)
        nextWorkerGeneration &+= 1
        let generation = nextWorkerGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainDemands(workerGeneration: generation)
        }
        activeWorkerGeneration = generation
        worker = task
        enterSyncPhase(.waitingForTurn)
        // A peer service can own the shared CloudKit turn for a healthy,
        // bounded request. Network inactivity begins only after our lease is
        // acquired; queue time is not a failed location request.
        scheduleWorkerTimeoutIfNeeded()
        return task
    }

    private func drainDemands(workerGeneration: UInt64) async {
        var batchThroughGeneration: UInt64?
        var batchFinished = false
        var cloudOperationLease: ICloudOperationArbiter.Lease?
        var ownedLease: ICloudWorkerLease?
        defer {
            ownedLease?.release()
            if let batchThroughGeneration, !batchFinished {
                demandCompletions.finishBatch(
                    through: batchThroughGeneration,
                    succeeded: false
                )
            }
            if activeWorkerGeneration == workerGeneration {
                workerProgressWatchdog.stop()
                activeCloudWorkerLease = nil
                let backgroundStatus = Status.unavailable(
                    L10n.text("同步仍在后台进行，完成后会自动更新。")
                )
                if status == .syncing || status == backgroundStatus {
                    status = settings.locationStorageMode.usesICloud
                        ? .idle
                        : .disabled
                }
                worker = nil
                activeWorkerGeneration = nil
                activeBatchAfterGeneration = nil
                activeBatchThroughGeneration = nil
                activeFreshRetryCreditGeneration = nil
                activeSyncPhase = nil
                let startsReplacement = !demands.isEmpty
                    && !automaticRetryIsPaused
                    && !storageModeChangeIsPending
                    && activeLocalMergeCount == 0
                if startsReplacement {
                    _ = startWorker()
                } else {
                    resetVisibleSyncWindow()
                }
                if let pages = pendingRemoteChangePages,
                   let flight = pages.inFlightPage,
                   flight.permitsResume,
                   !flight.hasRequestedResume,
                   wakeDeferredDemandAfterRemoteReadSuccess(
                    accountScope: pages.accountScope
                   ) {
                    flight.hasRequestedResume = true
                }
                for query in pendingRemoteQueries.values {
                    if let flight = query.inFlightPage,
                       flight.permitsResume,
                       !flight.hasRequestedResume,
                       wakeDeferredDemandAfterRemoteReadSuccess(
                        accountScope: query.accountScope
                       ) {
                        flight.hasRequestedResume = true
                    }
                }
            }
        }

        guard settings.locationStorageMode.usesICloud else {
            discardPendingDemands(succeeded: false)
            clearLocationZoneRecoveryState()
            status = .disabled
            return
        }

        guard let backend else {
            discardPendingDemands(succeeded: false)
            pendingZoneRecovery = nil
            status = .unavailable(L10n.text("本地体验版未启用 iCloud"))
            return
        }

        // Process one coalesced snapshot per worker. Demands arriving during
        // CloudKit I/O belong to the replacement worker, so a completed manual
        // action is never held open by future recorder writes.
        guard activeWorkerGeneration == workerGeneration,
              !Task.isCancelled,
              settings.locationStorageMode.usesICloud,
              !demands.isEmpty else { return }
        let demand = demands.takePending()
        let zoneRecovery = pendingZoneRecovery
        pendingZoneRecovery = nil
        let batchAfterGeneration = demandCompletions
            .lastTakenThroughGeneration
        batchThroughGeneration = demandCompletions.takePendingBatch()
        activeBatchAfterGeneration = batchThroughGeneration == nil
            ? nil
            : batchAfterGeneration
        activeBatchThroughGeneration = batchThroughGeneration
        let freshUploadGenerationAtBatchStart =
            freshUploadRetryCredit.generation == 0
            ? nil
            : freshUploadRetryCredit.generation
        let freshRetryCreditGenerationAtBatchStart =
            freshUploadRetryCredit.creditIsAvailable(at: Date())
            ? freshUploadRetryCredit.creditGeneration
            : nil
        activeFreshRetryCreditGeneration =
            freshRetryCreditGenerationAtBatchStart
        let shouldPull = demand.contains(.pull)
        let isReadOnlyStorageModePull = storageModeChangeNeedsReadOnlyPull
        let shouldUpload = demand.contains(.upload)
            && !isReadOnlyStorageModePull
        status = visibleSyncWindowExpired
            ? .unavailable(
                L10n.text("同步仍在后台进行，完成后会自动更新。")
            )
            : .syncing
        let expectedAccountGeneration = accountChangeGeneration
        var resolvedAccountScope: String?

        do {
                // A previous worker may have stopped waiting for a slow page
                // while the read-only CloudKit request kept running. Wait for
                // that exact request locally before acquiring the shared
                // arbiter or issuing another account/zone request. Never hold
                // the lease indefinitely for a framework callback that may
                // never arrive.
                if let pages = pendingRemoteChangePages {
                    try validateRemoteChangePages(pages)
                    resolvedAccountScope = pages.accountScope
                    if let flight = pages.inFlightPage,
                       !flight.isCompleted {
                        enterSyncPhase(.downloadingLocations)
                        do {
                            _ = try await waitForRetainedRemotePageFlight(flight)
                        } catch {
                            if Task.isCancelled { throw CancellationError() }
                            // Backend failures must reach the normal change
                            // stream catch after identity and zone checks.
                            // A still-pending timeout exits for later retry.
                            if !flight.isCompleted { throw error }
                        }
                    }
                    if let retryDate = operationArbiter.serverRetryNotBefore(
                        for: pages.accountScope
                    ) {
                        throw NSError(
                            domain: CKErrorDomain,
                            code: CKError.serviceUnavailable.rawValue,
                            userInfo: [
                                CKErrorRetryAfterKey:
                                    max(0, retryDate.timeIntervalSinceNow)
                            ]
                        )
                    }
                }
                switch await operationArbiter.acquire() {
                case .acquired(let lease):
                    cloudOperationLease = lease
                    let owner = ICloudWorkerLease(lease, arbiter: operationArbiter)
                    ownedLease = owner
                    guard !Task.isCancelled,
                          activeWorkerGeneration == workerGeneration else {
                        throw CancellationError()
                    }
                    activeCloudWorkerLease = owner
                    workerProgressWatchdog.start(
                        generation: workerGeneration,
                        timeout: .seconds(workerInactivityTimeout)
                    ) { [weak self] in
                        guard let self,
                              self.activeWorkerGeneration == workerGeneration else {
                            return
                        }
                        self.logger.error("CloudKit worker stalled without progress")
                        // Keep the durable retry and release the lease without
                        // acknowledging an unfinished CloudKit request.
                        self.cancelActiveSyncForUserInitiatedTimeout()
                    }
                case .deferred(let accountScope, let retryDate):
                    guard !Task.isCancelled,
                          activeWorkerGeneration == workerGeneration else {
                        throw CancellationError()
                    }
                    status = .unavailable(
                        L10n.format(
                            "iCloud 要求稍后重试，将于 %@ 自动恢复同步。",
                            retryDate.formatted(
                                date: .omitted,
                                time: .shortened
                            )
                        )
                    )
                    retainDemandForDeferredRetry(
                        demand,
                        accountScope: accountScope,
                        retryDate: retryDate,
                        observedFreshGeneration:
                            freshRetryCreditGenerationAtBatchStart,
                        enforcesServerNotBefore: true
                    )
                    return
                case .cancelled:
                    throw CancellationError()
                }
                try Task.checkCancellation()
                enterSyncPhase(.checkingAccount)
                let accountStatus = try await ICloudRequestDeadline.run(
                    timeout: requestTimeout,
                    onLateFailure: { [weak self] error in
                        self?.publishLateServerRetryIfCurrentAccount(
                            error,
                            expectedAccountGeneration: expectedAccountGeneration,
                            accountScope: nil
                        )
                    }
                ) { try await backend.accountStatus() }
                try Task.checkCancellation()
                workerProgressWatchdog.recordProgress(generation: workerGeneration)
                guard expectedAccountGeneration == accountChangeGeneration else {
                    throw CancellationError()
                }
                guard accountStatus == .available else {
                    status = .unavailable(L10n.text("iCloud 账户不可用"))
                    retainDemandForDeferredRetry(
                        demand,
                        accountScope: nil,
                        retryDate: deferredRetryDate(
                            after: Date(),
                            accountStatus: accountStatus
                        ),
                        observedFreshGeneration:
                            freshRetryCreditGenerationAtBatchStart,
                        advancesLocalBackoff: true
                    )
                    return
                }

                enterSyncPhase(.identifyingAccount)
                let userRecordName = try await ICloudRequestDeadline.run(
                    timeout: requestTimeout,
                    onLateFailure: { [weak self] error in
                        self?.publishLateServerRetryIfCurrentAccount(
                            error,
                            expectedAccountGeneration: expectedAccountGeneration,
                            accountScope: nil
                        )
                    }
                ) { try await backend.userRecordName() }
                try Task.checkCancellation()
                workerProgressWatchdog.recordProgress(generation: workerGeneration)
                guard expectedAccountGeneration == accountChangeGeneration else {
                    throw CancellationError()
                }

                let resolvedContainerIdentifier = backend.containerIdentifier
                let accountScope = TrackStore.accountScopeIdentifier(
                    containerIdentifier: resolvedContainerIdentifier,
                    userRecordName: userRecordName,
                    cloudEnvironment: Self.cloudEnvironment
                )
                resolvedAccountScope = accountScope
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
                    status = .unavailable(
                        L10n.format(
                            "iCloud 要求稍后重试，将于 %@ 自动恢复同步。",
                            retryDate.formatted(
                                date: .omitted,
                                time: .shortened
                            )
                        )
                    )
                    retainDemandForDeferredRetry(
                        demand,
                        accountScope: accountScope,
                        retryDate: retryDate,
                        observedFreshGeneration:
                            freshRetryCreditGenerationAtBatchStart,
                        enforcesServerNotBefore: true
                    )
                    return
                case .invalidLease:
                    throw CancellationError()
                }
                reconcileDeferredRetryAccountScope(accountScope)
                let legacyAccountScope = Self.cloudEnvironment == "production"
                    ? TrackStore.legacyAccountScopeIdentifier(
                        containerIdentifier: resolvedContainerIdentifier,
                        userRecordName: userRecordName
                    )
                    : nil
                let preloadedAccountSnapshot: TrackStore.PreparedPointSnapshot?
                if Self.shouldPreloadAccountSnapshot(
                    activeAccountScope: store.activeCloudAccountScope,
                    resolvedAccountScope: accountScope
                ) {
                    enterSyncPhase(.preparingLocalData)
                    preloadedAccountSnapshot = try await store
                        .preloadAccountPointsForBinding(
                            accountScope: accountScope,
                            legacyAccountScope: legacyAccountScope
                        )
                } else {
                    // Every replacement worker resolves identity again, but a
                    // stable account is already bound to the live SQLite file.
                    // Avoid re-reading and sorting the entire multi-year replica.
                    preloadedAccountSnapshot = nil
                }
                try Task.checkCancellation()
                guard expectedAccountGeneration == accountChangeGeneration else {
                    throw CancellationError()
                }
                let requiresLegacyAccountVerification =
                    store.requiresLegacyAccountVerification
                let bootstrapRemote: [LocationPoint]?
                if requiresLegacyAccountVerification {
                    // The legacy cache has no account identity. Reconcile first
                    // so TrackStore can prove ownership before migrating any
                    // pending records into this account's upload queue.
                    enterSyncPhase(.readingLegacyLocations)
                    bootstrapRemote = try await fetchAllPoints(
                        from: backend, accountScope: accountScope
                    )
                    try Task.checkCancellation()
                } else {
                    bootstrapRemote = nil
                }
                let bindingOutcome = try store.bind(
                    toCloudAccountScope: accountScope,
                    legacyCloudAccountScope: legacyAccountScope,
                    verifiedRemoteRecordIDs: Set(bootstrapRemote?.map(\.id) ?? []),
                    preloadedAccountSnapshot: preloadedAccountSnapshot
                )

                if let zoneRecovery {
                    guard !isReadOnlyStorageModePull,
                          zoneRecovery.expectedAccountGeneration == accountChangeGeneration,
                          zoneRecovery.expectedAccountScope == accountScope else {
                        clearLocationZoneRecoveryState()
                        verifiedLocationSetup = nil
                        discardPendingRemoteChangePages()
                        discardPendingRemoteQueries()
                        throw TrackStore.AccountScopeError.changed
                    }
                    let boundReplicaGenerationData = try store
                        .cloudLocalReplicaGenerationData(
                            accountScope: accountScope
                        )
                    guard zoneRecovery.expectedReplicaGenerationData == boundReplicaGenerationData else {
                        clearLocationZoneRecoveryState()
                        verifiedLocationSetup = nil
                        discardPendingRemoteChangePages()
                        discardPendingRemoteQueries()
                        throw TrackStore.AccountScopeError.localReplicaChanged
                    }
                } else if let target = locationZoneRecoveryTarget,
                          target.accountScope != accountScope
                              || target.accountChangeGeneration != accountChangeGeneration {
                    clearLocationZoneRecoveryState()
                }
                let zoneRecoveryMode = zoneRecovery?.mode

                let legacyPointsForLocalCopy: [LocationPoint]
                if isReadOnlyStorageModePull {
                    // Do not create zones, subscriptions, migration records or
                    // points while leaving iCloud-only or moving to local-only.
                    // An unfinished legacy migration still needs its old
                    // default-zone points in the local copy, and a missing or
                    // user-deleted v2 zone must not trap the user in iCloud-only.
                    enterSyncPhase(.checkingLegacyMigration)
                    if try await hasRemoteLegacyMigrationMarker(
                        in: backend,
                        accountScope: accountScope,
                        treatMissingZoneAsAbsent: true
                    ) {
                        legacyPointsForLocalCopy = []
                    } else {
                        enterSyncPhase(.readingLegacyLocations)
                        legacyPointsForLocalCopy = try await fetchAllPoints(
                            from: backend, accountScope: accountScope
                        )
                    }
                } else {
                    legacyPointsForLocalCopy = []
                    let replicaGenerationData = try store
                        .cloudLocalReplicaGenerationData(
                            accountScope: accountScope
                        )
                    if requiresLegacyAccountVerification || zoneRecoveryMode != nil {
                        // An unowned legacy cache or explicit zone recovery
                        // always takes the full verification path before any
                        // setup is reused.
                        verifiedLocationSetup = nil
                    }
                    if requiresLegacyAccountVerification
                        || zoneRecoveryMode != nil
                        || !hasVerifiedLocationSetup(
                            accountScope: accountScope,
                            replicaGenerationData: replicaGenerationData
                        ) {
                        let fullyVerified = try await verifyLocationSetup(
                            in: backend,
                            bootstrapRemote: bootstrapRemote,
                            accountScope: accountScope,
                            recoveryMode: zoneRecoveryMode
                        )
                        if fullyVerified && !requiresLegacyAccountVerification {
                            let currentReplicaGenerationData = zoneRecoveryMode != nil
                                ? try store.cloudLocalReplicaGenerationData(
                                    accountScope: accountScope
                                )
                                : replicaGenerationData
                            try rememberVerifiedLocationSetup(
                                accountScope: accountScope,
                                replicaGenerationData: currentReplicaGenerationData,
                                workerGeneration: workerGeneration
                            )
                        }
                    }
                }
                try Task.checkCancellation()
                guard expectedAccountGeneration == accountChangeGeneration else {
                    throw CancellationError()
                }

                // Always reconcile the remote change stream before uploading.
                // This prevents an offline edit from blindly reviving a record
                // that another device deleted or replacing a newer revision.
                enterSyncPhase(.downloadingLocations)
                try await fetchIncrementalChanges(
                    from: backend,
                    accountScope: accountScope,
                    readOnlyStorageModePull: isReadOnlyStorageModePull
                )
                if !legacyPointsForLocalCopy.isEmpty {
                    let existingIDs = Set(store.points.map(\.id))
                    try store.mergeRemote(
                        legacyPointsForLocalCopy.filter {
                            !existingIDs.contains($0.id)
                        },
                        accountScope: accountScope
                    )
                }

                // Freeze the upload boundary after remote reconciliation.
                // Reading this finite snapshot off the main actor keeps a
                // large offline queue from blocking Settings, while later
                // refinements are deliberately left for the next worker.
                if shouldUpload {
                    enterSyncPhase(.uploadingLocations)
                    let uploadSnapshot = try await store
                        .pendingUploadEntriesInBackground(
                            limit: Self.maximumUploadsPerWorker,
                            accountScope: accountScope
                        )
                    try await uploadPending(
                        uploadSnapshot,
                        to: backend,
                        accountScope: accountScope
                    )
                    acknowledgeFreshUploadRetryCredit(
                        afterSuccessfulBatchObserved:
                            freshUploadGenerationAtBatchStart
                    )
                    let replacementDemand = Self.replacementDemand(
                        hasPendingUploadAfterFrozenBatch: store.hasPendingUpload
                    )
                    if !replacementDemand.isEmpty {
                        _ = enqueueTrackedDemand(replacementDemand)
                    }
                }
                try Task.checkCancellation()
                guard activeWorkerGeneration == workerGeneration,
                      expectedAccountGeneration == accountChangeGeneration else {
                    throw CancellationError()
                }
                if shouldPull { lastSuccessfulPullDate = Date() }
                clearLocationZoneRecoveryState()
                status = .success(Date())
                markDemandCompleted(demand)
                if let batchThroughGeneration {
                    demandCompletions.finishBatch(
                        through: batchThroughGeneration,
                        succeeded: true
                    )
                }
                batchFinished = true
                if shouldPull || bindingOutcome != .unchanged {
                    scheduleGPXRefreshAfterCloudSync()
                }
            } catch is CancellationError {
                guard activeWorkerGeneration == workerGeneration,
                      settings.locationStorageMode.usesICloud,
                      expectedAccountGeneration == accountChangeGeneration else {
                    return
                }
                status = .unavailable(L10n.text("同步已暂停，将稍后重试"))
                retainDemandForDeferredRetry(
                    demand,
                    accountScope: resolvedAccountScope,
                    retryDate: nextLocalFallbackRetryDate(),
                    observedFreshGeneration:
                        freshRetryCreditGenerationAtBatchStart,
                    advancesLocalBackoff: true
                )
                return
            } catch let error where Self.isCloudOperationCancellation(error) {
                publishLateServerRetryIfCurrentAccount(
                    error,
                    expectedAccountGeneration: expectedAccountGeneration,
                    accountScope: resolvedAccountScope
                )
                guard activeWorkerGeneration == workerGeneration,
                      settings.locationStorageMode.usesICloud,
                      expectedAccountGeneration == accountChangeGeneration else {
                    return
                }
                // CloudKit can cancel an individual operation when the
                // account, network, or a newer request changes underneath it.
                // This is transient and already has a durable retry demand;
                // never expose CloudKit's random operation identifier as a
                // user-facing sync failure.
                status = .unavailable(
                    L10n.text("同步暂时中断，将自动重试")
                )
                let enforcesServerNotBefore =
                    Self.retryAfterInterval(for: error) != nil
                retainDemandForDeferredRetry(
                    demand,
                    accountScope: resolvedAccountScope,
                    retryDate: deferredRetryDate(
                        after: Date(),
                        error: error
                    ),
                    observedFreshGeneration:
                        freshRetryCreditGenerationAtBatchStart,
                    enforcesServerNotBefore: enforcesServerNotBefore,
                    advancesLocalBackoff: !enforcesServerNotBefore
                )
                return
            } catch {
                publishLateServerRetryIfCurrentAccount(
                    error,
                    expectedAccountGeneration: expectedAccountGeneration,
                    accountScope: resolvedAccountScope
                )
                if Self.isUserDeletedRecordZoneError(
                    error, zoneID: Self.locationZoneID
                ) {
                    if let resolvedAccountScope {
                        recordUserDeletedLocationZone(
                            accountScope: resolvedAccountScope
                        )
                    }
                    verifiedLocationSetup = nil
                } else if Self.isMissingRecordZoneError(
                    error, zoneID: Self.locationZoneID
                ) {
                    verifiedLocationSetup = nil
                }
                guard activeWorkerGeneration == workerGeneration,
                      settings.locationStorageMode.usesICloud,
                      expectedAccountGeneration == accountChangeGeneration else {
                    return
                }
                logger.error("CloudKit sync failed: \(String(describing: error), privacy: .private)")
                let needsZoneRecovery: Bool
                if case SyncIntegrityError.previouslyEstablishedZoneMissing = error {
                    needsZoneRecovery = true
                } else if Self.isUserDeletedRecordZoneError(
                    error, zoneID: Self.locationZoneID
                ), Self.retryAfterInterval(for: error) == nil {
                    needsZoneRecovery = true
                } else {
                    needsZoneRecovery = false
                }
                if needsZoneRecovery,
                   let resolvedAccountScope,
                   store.activeCloudAccountScope == resolvedAccountScope {
                    do {
                        let replicaGenerationData = try store
                            .cloudLocalReplicaGenerationData(
                                accountScope: resolvedAccountScope
                            )
                        locationZoneRecoveryTarget = LocationZoneRecoveryTarget(
                            accountScope: resolvedAccountScope,
                            accountChangeGeneration: expectedAccountGeneration,
                            replicaGenerationData: replicaGenerationData
                        )
                        requiresLocationZoneRecovery = true
                    } catch {
                        // Fail closed if the local replica identity cannot be verified.
                    }
                }
                status = .unavailable(Self.userFacingMessage(for: error))
                let enforcesServerNotBefore =
                    Self.retryAfterInterval(for: error) != nil
                retainDemandForDeferredRetry(
                    demand,
                    accountScope: resolvedAccountScope,
                    retryDate: deferredRetryDate(
                        after: Date(),
                        error: error
                    ),
                    observedFreshGeneration:
                        freshRetryCreditGenerationAtBatchStart,
                    enforcesServerNotBefore: enforcesServerNotBefore,
                    advancesLocalBackoff:
                        !enforcesServerNotBefore
                        && Self.isAutomaticallyRetryableCloudError(error)
                )
                return
            }
    }

    private func publishLateServerRetryIfCurrentAccount(
        _ error: Error,
        expectedAccountGeneration: UInt64,
        accountScope: String?
    ) {
        guard let retryDate = Self.retryAfterDateForCurrentAccount(
            error,
            expectedAccountGeneration: expectedAccountGeneration,
            currentAccountGeneration: accountChangeGeneration,
            now: Date()
        ) else { return }
        operationArbiter.deferServerRequests(
            until: retryDate,
            for: accountScope
        )
    }

    private func handleCloudAccountChange() {
        operationArbiter.serviceObservedAccountChange()
        accountChangeGeneration &+= 1
        clearLocationZoneRecoveryState()
        verifiedLocationSetup = nil
        volatileCloudChangeTokenDataByAccountScope.removeAll()
        discardPendingRemoteChangePages()
        discardPendingRemoteQueries()
        clearDeferredRetryState()
        store.suspendCloudAccountBinding()
        automaticRetryIsPaused = false
        invalidateActiveWorker()
        guard settings.locationStorageMode.usesICloud else { return }
        _ = enqueueTrackedDemand([.upload, .pull])
        _ = startWorker()
    }

    @discardableResult
    private func restoreDeferredRetryState(now: Date = Date()) -> Bool {
        let rawDemand = defaults.integer(
            forKey: Self.deferredRetryDemandDefaultsKey
        )
        let restoredDemand = SyncDemand(rawValue: rawDemand)
            .intersection(.all)
        guard !restoredDemand.isEmpty else {
            clearDeferredRetryState()
            return false
        }

        deferredRetryDemands = restoredDemand
        let restoredRetryDate = defaults.object(
            forKey: Self.deferredRetryDateDefaultsKey
        ) as? Date
        let restoredServerNotBefore =
            restoredRetryDate != nil
            && defaults.bool(
                forKey: Self.deferredRetryServerNotBeforeDefaultsKey
            )
        let restoredAccountScope = defaults.string(
            forKey: Self.deferredRetryAccountDefaultsKey
        )
        let retryPlan = Self.restoredDeferredRetryPlan(
            retryDate: restoredRetryDate,
            accountScope: restoredAccountScope,
            enforcesServerNotBefore: restoredServerNotBefore,
            now: now
        )
        deferredRetryAccountScope = retryPlan.activeAccountScope
        automaticRetryFailureCount = min(
            max(
                defaults.integer(
                    forKey: Self.deferredRetryFailureCountDefaultsKey
                ),
                0
            ),
            Self.fallbackAutomaticRetryIntervals.count - 1
        )
        lastCloudAttemptDate = defaults.object(
            forKey: Self.lastCloudAttemptDefaultsKey
        ) as? Date
        if let ledgerAccountScope = retryPlan.ledgerAccountScope,
           let ledgerRetryDate = retryPlan.ledgerRetryDate {
            // Migrate the legacy single slot into the exact-account ledger
            // without making it the cold-start identity gate.
            operationArbiter.deferServerRequests(
                until: ledgerRetryDate,
                for: ledgerAccountScope
            )
        }
        automaticRetryNotBefore = retryPlan.activeRetryDate
        automaticRetryEnforcesServerNotBefore =
            retryPlan.activeEnforcesServerNotBefore
        automaticRetryIsPaused = retryPlan.isPaused
        _ = enqueueTrackedDemand(restoredDemand)
        return retryPlan.startsIdentityProbe
    }

    private func persistDeferredRetryState() {
        guard !deferredRetryDemands.isEmpty else {
            clearDeferredRetryState()
            return
        }
        defaults.set(
            deferredRetryDemands.rawValue,
            forKey: Self.deferredRetryDemandDefaultsKey
        )
        if let automaticRetryNotBefore {
            defaults.set(
                automaticRetryNotBefore,
                forKey: Self.deferredRetryDateDefaultsKey
            )
        } else {
            defaults.removeObject(forKey: Self.deferredRetryDateDefaultsKey)
        }
        if automaticRetryNotBefore != nil,
           automaticRetryEnforcesServerNotBefore {
            defaults.set(
                true,
                forKey: Self.deferredRetryServerNotBeforeDefaultsKey
            )
        } else {
            defaults.removeObject(
                forKey: Self.deferredRetryServerNotBeforeDefaultsKey
            )
        }
        defaults.set(
            automaticRetryFailureCount,
            forKey: Self.deferredRetryFailureCountDefaultsKey
        )
        if let deferredRetryAccountScope {
            defaults.set(
                deferredRetryAccountScope,
                forKey: Self.deferredRetryAccountDefaultsKey
            )
        } else {
            defaults.removeObject(forKey: Self.deferredRetryAccountDefaultsKey)
        }
        if let lastCloudAttemptDate {
            defaults.set(
                lastCloudAttemptDate,
                forKey: Self.lastCloudAttemptDefaultsKey
            )
        } else {
            defaults.removeObject(forKey: Self.lastCloudAttemptDefaultsKey)
        }
    }

    private func clearDeferredRetryState() {
        userRequestedRetryNotBefore = nil
        retryWakeTask?.cancel()
        retryWakeTask = nil
        retryWakeDate = nil
        deferredRetryDemands = []
        automaticRetryNotBefore = nil
        automaticRetryEnforcesServerNotBefore = false
        automaticRetryFailureCount = 0
        lastCloudAttemptDate = nil
        deferredRetryAccountScope = nil
        automaticRetryIsPaused = false
        defaults.removeObject(forKey: Self.deferredRetryDemandDefaultsKey)
        defaults.removeObject(forKey: Self.deferredRetryDateDefaultsKey)
        defaults.removeObject(forKey: Self.deferredRetryAccountDefaultsKey)
        defaults.removeObject(
            forKey: Self.deferredRetryServerNotBeforeDefaultsKey
        )
        defaults.removeObject(
            forKey: Self.deferredRetryFailureCountDefaultsKey
        )
        defaults.removeObject(forKey: Self.lastCloudAttemptDefaultsKey)
    }

    private func persistFreshUploadRetryCredit() {
        if freshUploadRetryCredit.generation == 0 {
            defaults.removeObject(
                forKey: Self.freshUploadGenerationDefaultsKey
            )
        } else {
            defaults.set(
                String(freshUploadRetryCredit.generation),
                forKey: Self.freshUploadGenerationDefaultsKey
            )
        }
        if let creditGeneration = freshUploadRetryCredit.creditGeneration {
            defaults.set(
                String(creditGeneration),
                forKey: Self.freshRetryCreditGenerationDefaultsKey
            )
        } else {
            defaults.removeObject(
                forKey: Self.freshRetryCreditGenerationDefaultsKey
            )
        }
        if let rearmDate = freshUploadRetryCredit.rearmNotBefore {
            defaults.set(
                rearmDate,
                forKey: Self.freshRetryCreditRearmDateDefaultsKey
            )
        } else {
            defaults.removeObject(
                forKey: Self.freshRetryCreditRearmDateDefaultsKey
            )
        }
        defaults.removeObject(
            forKey: Self.legacyFreshUploadRecordIDsDefaultsKey
        )
    }

    private func acknowledgeFreshUploadRetryCredit(
        afterSuccessfulBatchObserved generation: UInt64?
    ) {
        guard freshUploadRetryCredit.acknowledgeSuccessfulUpload(
            of: generation
        ) else { return }
        persistFreshUploadRetryCredit()
    }

    private func clearFreshUploadRetryCredit() {
        freshUploadRetryCredit.reset()
        persistFreshUploadRetryCredit()
    }

    private func reconcileDeferredRetryAccountScope(_ accountScope: String) {
        guard !deferredRetryDemands.isEmpty else { return }
        guard let previousScope = deferredRetryAccountScope else {
            // Do not rewrite the still-durable on-disk retry date while this
            // attempt is in flight. A crash can safely replay the due demand.
            deferredRetryAccountScope = accountScope
            return
        }
        guard previousScope != accountScope else { return }

        // A persisted throttle belongs only to the account that received it.
        // The current demand is already detached from the retry metadata and
        // will reconcile the newly resolved account normally.
        clearDeferredRetryState()
    }

    private func retainDemandForDeferredRetry(
        _ demand: SyncDemand,
        accountScope: String?,
        retryDate: Date?,
        observedFreshGeneration: UInt64? = nil,
        enforcesServerNotBefore: Bool = false,
        advancesLocalBackoff: Bool = false
    ) {
        let decisionDate = Date()
        var freshRetryCreditChanged = false
        _ = enqueueTrackedDemand(demand)
        // Persist the entire coalesced queue, including demand that arrived
        // while this network batch was in flight—not only the consumed batch.
        deferredRetryDemands.formUnion(demands.pending)
        if let accountScope {
            deferredRetryAccountScope = accountScope
        } else if enforcesServerNotBefore {
            // A Retry-After observed before userRecordID has no durable owner.
            // Never let a previous account scope silently claim it.
            deferredRetryAccountScope = nil
        }
        if enforcesServerNotBefore {
            automaticRetryNotBefore = Self.mergedAutomaticRetryDate(
                automaticRetryNotBefore,
                retryDate
            )
            automaticRetryEnforcesServerNotBefore = retryDate != nil
            if let retryDate {
                operationArbiter.deferServerRequests(
                    until: retryDate,
                    for: accountScope
                )
            }
        } else if !automaticRetryEnforcesServerNotBefore {
            automaticRetryNotBefore = Self.mergedAutomaticRetryDate(
                automaticRetryNotBefore,
                retryDate
            )
            if advancesLocalBackoff {
                let transition = Self.freshLocationFailureRetryTransition(
                    retryCredit: freshUploadRetryCredit,
                    observedFreshGeneration: observedFreshGeneration,
                    retryDate: automaticRetryNotBefore,
                    enforcesServerNotBefore: false,
                    isPaused: true,
                    lastAttemptDate: lastCloudAttemptDate,
                    now: decisionDate
                )
                freshRetryCreditChanged =
                    transition.retryCredit != freshUploadRetryCredit
                freshUploadRetryCredit = transition.retryCredit
                if let decision = transition.decision {
                    automaticRetryNotBefore = decision.retryDate
                }
            }
        }
        if advancesLocalBackoff, retryDate != nil {
            automaticRetryFailureCount = min(
                automaticRetryFailureCount + 1,
                Self.fallbackAutomaticRetryIntervals.count - 1
            )
        }
        automaticRetryIsPaused = automaticRetryNotBefore.map {
            $0 > decisionDate
        } ?? true
        // Persist the retry date before spending the credit. If the process
        // exits between these writes, launch recovery may make one extra
        // idempotent attempt but cannot lose the pending upload.
        persistDeferredRetryState()
        if freshRetryCreditChanged {
            persistFreshUploadRetryCredit()
        }
        armAutomaticRetryWakeIfNeeded()
        #if os(iOS)
        if enablesSystemSideEffects {
            BackgroundScheduler.shared.scheduleNext()
        }
        #endif
    }

    private func markDemandCompleted(_ demand: SyncDemand) {
        guard !deferredRetryDemands.isEmpty else { return }
        deferredRetryDemands.subtract(demand)
        if deferredRetryDemands.isEmpty {
            clearDeferredRetryState()
        } else {
            persistDeferredRetryState()
        }
    }

    private func armAutomaticRetryWakeIfNeeded(now: Date = Date()) {
        guard settings.locationStorageMode.usesICloud,
              !deferredRetryDemands.isEmpty,
              let retryDate = automaticRetryNotBefore else {
            retryWakeTask?.cancel()
            retryWakeTask = nil
            retryWakeDate = nil
            return
        }

        guard retryDate > now else {
            automaticRetryIsPaused = false
            _ = startWorker(now: now)
            return
        }
        if retryWakeTask != nil, retryWakeDate == retryDate { return }

        retryWakeTask?.cancel()
        retryWakeDate = retryDate
        let expectedAccountGeneration = accountChangeGeneration
        // A bounded sleep avoids UInt64 overflow from malformed server data
        // and periodically re-evaluates wall-clock changes on very long waits.
        let delay = min(retryDate.timeIntervalSince(now), 24 * 60 * 60)
        let nanoseconds = UInt64(max(delay, 0) * 1_000_000_000)
        retryWakeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self,
                  self.accountChangeGeneration == expectedAccountGeneration,
                  self.retryWakeDate == retryDate else { return }
            self.retryWakeTask = nil
            self.retryWakeDate = nil
            _ = await self.retryDeferredDemandsIfDue()
        }
    }

    static func mergedAutomaticRetryDate(
        _ existing: Date?,
        _ candidate: Date?
    ) -> Date? {
        switch (existing, candidate) {
        case (.none, .none): nil
        case (.some(let date), .none), (.none, .some(let date)): date
        case (.some(let existing), .some(let candidate)):
            max(existing, candidate)
        }
    }

    static func freshLocationRetryDecision(
        retryDate: Date?,
        enforcesServerNotBefore: Bool,
        isPaused: Bool,
        lastAttemptDate: Date?,
        retryCreditNotBefore: Date? = nil,
        userRequestedRetryNotBefore: Date? = nil,
        now: Date
    ) -> FreshLocationRetryDecision {
        guard let retryDate else {
            // A pause with no date represents an account, permission, quota,
            // or configuration problem. Recorder callbacks cannot fix it.
            return FreshLocationRetryDecision(
                retryDate: nil,
                isPaused: isPaused
            )
        }
        guard retryDate > now else {
            return FreshLocationRetryDecision(
                retryDate: retryDate,
                isPaused: false
            )
        }
        guard !enforcesServerNotBefore else {
            return FreshLocationRetryDecision(
                retryDate: retryDate,
                isPaused: true
            )
        }

        let cooldownEnd: Date
        if let lastAttemptDate {
            // A backward wall-clock change must never manufacture a long wait.
            cooldownEnd = min(lastAttemptDate, now).addingTimeInterval(
                freshLocationRetryCooldown
            )
        } else {
            cooldownEnd = now
        }
        let creditReadyDate = max(
            max(now, cooldownEnd),
            retryCreditNotBefore ?? now
        )
        // Never move an already-earlier local retry later merely because the
        // next fresh token has not rearmed yet.
        let acceleratedDate = max(
            min(retryDate, creditReadyDate),
            userRequestedRetryNotBefore ?? now
        )
        return FreshLocationRetryDecision(
            retryDate: acceleratedDate,
            isPaused: acceleratedDate > now
        )
    }

    /// A token accelerates one attempt, never an attempt plus another fast
    /// retry. If the failed worker observed the current, mature generation,
    /// spend it and leave that failure's ordinary retry date untouched. A
    /// newer in-flight mutation or a token still behind its rearm gate remains
    /// pending and may only pull a long local retry toward its eligible date.
    /// Server Retry-After and indefinite pauses remain authoritative.
    static func freshLocationFailureRetryTransition(
        retryCredit: FreshUploadRetryCredit,
        observedFreshGeneration: UInt64? = nil,
        retryDate: Date?,
        enforcesServerNotBefore: Bool,
        isPaused: Bool,
        lastAttemptDate: Date?,
        now: Date
    ) -> FreshLocationFailureRetryTransition {
        guard retryCredit.hasPendingCredit,
              let retryDate,
              retryDate > now,
              !enforcesServerNotBefore else {
            return FreshLocationFailureRetryTransition(
                retryCredit: retryCredit,
                decision: nil,
                didConsumeCredit: false
            )
        }

        if let observedFreshGeneration {
            if retryCredit.creditGeneration == observedFreshGeneration {
                var consumedCredit = retryCredit
                _ = consumedCredit.consume(
                    at: now,
                    rearmInterval: freshRetryCreditRearmInterval
                )
                return FreshLocationFailureRetryTransition(
                    retryCredit: consumedCredit,
                    decision: nil,
                    didConsumeCredit: true
                )
            }

            var deferredCredit = retryCredit
            deferredCredit.deferPendingCreditAfterAttempt(
                at: now,
                rearmInterval: freshRetryCreditRearmInterval
            )
            return FreshLocationFailureRetryTransition(
                retryCredit: deferredCredit,
                decision: freshLocationRetryDecision(
                    retryDate: retryDate,
                    enforcesServerNotBefore: false,
                    isPaused: isPaused,
                    lastAttemptDate: lastAttemptDate,
                    retryCreditNotBefore: deferredCredit.rearmNotBefore,
                    now: now
                ),
                didConsumeCredit: false
            )
        }

        return FreshLocationFailureRetryTransition(
            retryCredit: retryCredit,
            decision: freshLocationRetryDecision(
                retryDate: retryDate,
                enforcesServerNotBefore: false,
                isPaused: isPaused,
                lastAttemptDate: lastAttemptDate,
                retryCreditNotBefore: retryCredit.rearmNotBefore,
                now: now
            ),
            didConsumeCredit: false
        )
    }

    static func canResumeDeferredRetryManually(
        retryDate: Date,
        enforcesServerNotBefore: Bool,
        now: Date
    ) -> Bool {
        retryDate > now && !enforcesServerNotBefore
    }

    static func mustWaitForServerRetry(
        retryDate: Date,
        enforcesServerNotBefore: Bool,
        now: Date
    ) -> Bool {
        retryDate > now && enforcesServerNotBefore
    }

    static func fallbackRetryInterval(failureCount: Int) -> TimeInterval {
        let boundedIndex = min(
            max(failureCount, 0),
            fallbackAutomaticRetryIntervals.count - 1
        )
        return fallbackAutomaticRetryIntervals[boundedIndex]
    }

    private func nextLocalFallbackRetryDate(
        after failureDate: Date = Date()
    ) -> Date {
        failureDate.addingTimeInterval(
            Self.fallbackRetryInterval(
                failureCount: automaticRetryFailureCount
            )
        )
    }

    private func deferredRetryDate(
        after failureDate: Date,
        error: Error
    ) -> Date? {
        if Self.retryAfterInterval(for: error) != nil {
            return Self.deferredRetryDate(after: failureDate, error: error)
        }
        guard Self.isAutomaticallyRetryableCloudError(error) else {
            return nil
        }
        return nextLocalFallbackRetryDate(after: failureDate)
    }

    private func deferredRetryDate(
        after failureDate: Date,
        accountStatus: CKAccountStatus
    ) -> Date? {
        switch accountStatus {
        case .couldNotDetermine, .temporarilyUnavailable:
            nextLocalFallbackRetryDate(after: failureDate)
        case .available, .restricted, .noAccount:
            nil
        @unknown default:
            nil
        }
    }

    static func retryAfterInterval(for error: Error?) -> TimeInterval? {
        guard let error else { return nil }
        var visited: Set<ObjectIdentifier> = []
        return retryAfterInterval(
            in: error as NSError,
            visited: &visited
        )
    }

    /// CloudKit batch dictionaries do not define a useful failure ordering.
    /// Preserve caller order for ordinary errors, but never let one item hide
    /// a longer server Retry-After returned by another item.
    static func preferredCloudFailure<Value>(
        in orderedResults: [Result<Value, Error>],
        ignoring: (Error) -> Bool = { _ in false }
    ) -> Error? {
        var firstFailure: Error?
        var strongestServerFailure: (
            interval: TimeInterval,
            error: Error
        )?

        for case .failure(let error) in orderedResults {
            if let interval = retryAfterInterval(for: error) {
                if strongestServerFailure == nil
                    || interval > strongestServerFailure!.interval {
                    strongestServerFailure = (interval, error)
                }
                continue
            }
            guard !ignoring(error) else { continue }
            if firstFailure == nil { firstFailure = error }
        }
        return strongestServerFailure?.error ?? firstFailure
    }

    static func isUnknownItemError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CKErrorDomain
            && nsError.code == CKError.unknownItem.rawValue
    }

    private static func cloudRecordIDIsOrderedBefore(
        _ lhs: CKRecord.ID,
        _ rhs: CKRecord.ID
    ) -> Bool {
        if lhs.zoneID.ownerName != rhs.zoneID.ownerName {
            return lhs.zoneID.ownerName < rhs.zoneID.ownerName
        }
        if lhs.zoneID.zoneName != rhs.zoneID.zoneName {
            return lhs.zoneID.zoneName < rhs.zoneID.zoneName
        }
        return lhs.recordName < rhs.recordName
    }

    private static func retryAfterInterval(
        in error: NSError,
        visited: inout Set<ObjectIdentifier>
    ) -> TimeInterval? {
        guard visited.insert(ObjectIdentifier(error)).inserted else {
            return nil
        }
        var intervals: [TimeInterval] = []
        if let number = error.userInfo[CKErrorRetryAfterKey] as? NSNumber {
            let interval = number.doubleValue
            if interval.isFinite, interval >= 0 {
                intervals.append(interval)
            }
        }
        for nestedError in nestedErrors(in: error) {
            if let interval = retryAfterInterval(
                in: nestedError,
                visited: &visited
            ) {
                intervals.append(interval)
            }
        }
        return intervals.max()
    }

    private static func nestedErrors(in error: NSError) -> [NSError] {
        var output: [NSError] = []
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            output.append(underlying)
        }
        if let partialErrors = error.userInfo[CKPartialErrorsByItemIDKey]
            as? NSDictionary {
            output.append(contentsOf: partialErrors.allValues.compactMap {
                $0 as? NSError
            })
        }
        return output
    }

    static func isMissingRecordZoneError(
        _ error: Error,
        zoneID: CKRecordZone.ID
    ) -> Bool {
        recordZoneErrorDisposition(error, zoneID: zoneID) == .missing
    }

    static func isUserDeletedRecordZoneError(
        _ error: Error,
        zoneID: CKRecordZone.ID
    ) -> Bool {
        recordZoneErrorDisposition(error, zoneID: zoneID) == .userDeleted
    }

    private enum RecordZoneErrorDisposition {
        case missing
        case userDeleted
        case unrelated
    }

    private static func recordZoneErrorDisposition(
        _ error: Error,
        zoneID: CKRecordZone.ID
    ) -> RecordZoneErrorDisposition {
        var visited: Set<ObjectIdentifier> = []
        return recordZoneErrorDisposition(
            error as NSError,
            zoneID: zoneID,
            visited: &visited
        )
    }

    private static func recordZoneErrorDisposition(
        _ error: NSError,
        zoneID: CKRecordZone.ID,
        visited: inout Set<ObjectIdentifier>
    ) -> RecordZoneErrorDisposition {
        guard visited.insert(ObjectIdentifier(error)).inserted else {
            return .unrelated
        }

        if error.domain == CKErrorDomain,
           let code = CKError.Code(rawValue: error.code) {
            if code == .userDeletedZone {
                return .userDeleted
            }
            if code == .zoneNotFound {
                let wasUserReset = (error.userInfo[
                    CKErrorUserDidResetEncryptedDataKey
                ] as? NSNumber)?.boolValue ?? false
                return wasUserReset ? .userDeleted : .missing
            }
            if code == .unknownItem {
                return .missing
            }
        }

        var foundMissing = false
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            switch recordZoneErrorDisposition(
                underlying,
                zoneID: zoneID,
                visited: &visited
            ) {
            case .userDeleted:
                return .userDeleted
            case .missing:
                foundMissing = true
            case .unrelated:
                break
            }
        }

        guard let partialErrors = error.userInfo[CKPartialErrorsByItemIDKey]
            as? NSDictionary else {
            return foundMissing ? .missing : .unrelated
        }
        for (itemID, itemError) in partialErrors {
            guard let itemZoneID = itemID as? CKRecordZone.ID,
                  itemZoneID == zoneID,
                  let nestedError = itemError as? NSError else {
                continue
            }
            switch recordZoneErrorDisposition(
                nestedError,
                zoneID: zoneID,
                visited: &visited
            ) {
            case .userDeleted:
                return .userDeleted
            case .missing:
                foundMissing = true
            case .unrelated:
                break
            }
        }
        return foundMissing ? .missing : .unrelated
    }

    static func isAutomaticallyRetryableCloudError(_ error: Error) -> Bool {
        if let integrityError = error as? SyncIntegrityError {
            switch integrityError {
            case .invalidChangeToken, .stalledChangeToken,
                 .stalledQueryCursor:
                return true
            case .invalidLocationRecord, .missingCloudKitResult,
                 .previouslyEstablishedZoneMissing, .localCacheClearFailed:
                break
            }
        }
        if let accountError = error as? TrackStore.AccountScopeError {
            switch accountError {
            case .concurrentLocalMutation, .localReplicaChanged:
                return true
            case .changed, .localCacheUnavailable:
                break
            }
        }
        if retryAfterInterval(for: error) != nil { return true }
        var visited: Set<ObjectIdentifier> = []
        return isAutomaticallyRetryableCloudError(
            error as NSError,
            visited: &visited
        )
    }

    /// Subscription setup is optional, but a CloudKit Retry-After is a
    /// container-wide server instruction. Only failures without that deadline
    /// may degrade to ordinary pull/upload in the same worker.
    static func mayContinueAfterSubscriptionFailure(_ error: Error) -> Bool {
        retryAfterInterval(for: error) == nil
    }

    private static func isAutomaticallyRetryableCloudError(
        _ error: NSError,
        visited: inout Set<ObjectIdentifier>
    ) -> Bool {
        guard visited.insert(ObjectIdentifier(error)).inserted else {
            return false
        }
        if error.domain == CKErrorDomain,
           let code = CKError.Code(rawValue: error.code) {
            switch code {
            case .internalError,
                 .networkUnavailable,
                 .networkFailure,
                 .serviceUnavailable,
                 .requestRateLimited,
                 .serverRecordChanged,
                 .operationCancelled,
                 .batchRequestFailed,
                 .zoneBusy,
                 .serverResponseLost:
                return true
            default:
                break
            }
        }
        return nestedErrors(in: error).contains {
            isAutomaticallyRetryableCloudError($0, visited: &visited)
        }
    }

    static func isCloudOperationCancellation(_ error: Error) -> Bool {
        var visited: Set<ObjectIdentifier> = []
        return isCloudOperationCancellation(
            error as NSError,
            visited: &visited
        )
    }

    private static func isCloudOperationCancellation(
        _ error: NSError,
        visited: inout Set<ObjectIdentifier>
    ) -> Bool {
        guard visited.insert(ObjectIdentifier(error)).inserted else {
            return false
        }
        if error.domain == CKErrorDomain,
           error.code == CKError.operationCancelled.rawValue {
            return true
        }
        return nestedErrors(in: error).contains {
            isCloudOperationCancellation($0, visited: &visited)
        }
    }

    static func deferredRetryDate(
        after failureDate: Date,
        error: Error
    ) -> Date? {
        if let serverDelay = retryAfterInterval(for: error) {
            let loopPreventionFloor = serverDelay == 0
                ? minimumAutomaticRetryInterval
                : 0
            return automaticRetryDate(
                after: failureDate,
                configuredInterval: loopPreventionFloor,
                error: error
            )
        }
        guard isAutomaticallyRetryableCloudError(error) else { return nil }
        return failureDate.addingTimeInterval(fallbackAutomaticRetryInterval)
    }

    static func retryAfterDateForCurrentAccount(
        _ error: Error,
        expectedAccountGeneration: UInt64,
        currentAccountGeneration: UInt64,
        now: Date
    ) -> Date? {
        guard expectedAccountGeneration == currentAccountGeneration,
              retryAfterInterval(for: error) != nil else { return nil }
        return deferredRetryDate(after: now, error: error)
    }

    static func deferredRetryDate(
        after failureDate: Date,
        accountStatus: CKAccountStatus
    ) -> Date? {
        switch accountStatus {
        case .couldNotDetermine, .temporarilyUnavailable:
            failureDate.addingTimeInterval(fallbackAutomaticRetryInterval)
        case .available, .restricted, .noAccount:
            nil
        @unknown default:
            nil
        }
    }

    static func automaticRetryDate(
        after attemptDate: Date,
        configuredInterval: TimeInterval,
        error: Error?
    ) -> Date {
        return attemptDate.addingTimeInterval(max(
            max(configuredInterval, 0),
            retryAfterInterval(for: error) ?? 0
        ))
    }

    static func userFacingMessage(for error: Error) -> String {
        if let accountError = error as? TrackStore.AccountScopeError {
            switch accountError {
            case .concurrentLocalMutation:
                return L10n.text("同步期间记录了新的本机地点，将自动重试")
            case .localReplicaChanged:
                return L10n.text("本机地点已更新，将自动重新同步")
            case .changed, .localCacheUnavailable:
                break
            }
        }
        let nsError = error as NSError
        if nsError.localizedDescription.localizedCaseInsensitiveContains("not marked indexable") {
            return L10n.text("同步失败：iCloud 服务配置暂不可用，请稍后重试")
        }
        if isUserDeletedRecordZoneError(error, zoneID: locationZoneID) {
            return L10n.text("检测到 iCloud 地点数据已被清除，已停止自动回传本地缓存")
        }
        if isMissingRecordZoneError(error, zoneID: locationZoneID) {
            return L10n.text("iCloud 同步空间尚未就绪，请点击重试同步")
        }
        guard nsError.domain == CKErrorDomain,
              let code = CKError.Code(rawValue: nsError.code) else {
            return L10n.format("同步失败：%@", error.localizedDescription)
        }

        switch code {
        case .notAuthenticated:
            return L10n.text("同步失败：请先在系统设置中登录 iCloud")
        case .networkUnavailable, .networkFailure:
            return L10n.text("同步失败：网络暂时不可用，请稍后重试")
        case .quotaExceeded:
            return L10n.text("同步失败：iCloud 存储空间不足")
        case .requestRateLimited, .serviceUnavailable, .zoneBusy:
            return L10n.text("同步暂时不可用，iCloud 稍后会恢复")
        case .operationCancelled:
            return L10n.text("同步暂时中断，将自动重试")
        case .permissionFailure:
            return L10n.text("同步失败：当前 Apple 账户无法使用此应用的 iCloud 同步。")
        case .serverRejectedRequest:
            return L10n.text("同步失败：iCloud 暂时无法完成请求，请稍后重试。")
        default:
            return L10n.format("同步失败：%@", error.localizedDescription)
        }
    }

    /// Only the network call belongs inside this boundary. Local merges,
    /// upload acknowledgements and tokens remain in the owning worker, which
    /// cannot continue after cancellation. Bulk responses can contain a late
    /// per-record Retry-After even when their outer async call succeeded.
    private func performCloudRequest<Value>(
        accountScope: String,
        isWrite: Bool = false,
        responseFailure: @escaping @MainActor (Value) -> Error? = { _ in nil },
        onLateSuccess: @escaping @MainActor (Value) -> Void = { _ in },
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if let retryDate = operationArbiter.serverRetryNotBefore(for: accountScope) {
            throw NSError(
                domain: CKErrorDomain,
                code: CKError.serviceUnavailable.rawValue,
                userInfo: [CKErrorRetryAfterKey: max(0, retryDate.timeIntervalSinceNow)]
            )
        }
        let expectedAccountGeneration = accountChangeGeneration
        let expectedWorkerGeneration = activeWorkerGeneration
        let value = try await ICloudRequestDeadline.run(
            timeout: requestTimeout,
            onLateFailure: { [weak self] error in
                if Self.isUserDeletedRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) {
                    self?.recordUserDeletedLocationZone(
                        accountScope: accountScope
                    )
                }
                self?.publishLateServerRetryIfCurrentAccount(
                    error,
                    expectedAccountGeneration: expectedAccountGeneration,
                    accountScope: accountScope
                )
            },
            onLateSuccess: { [weak self] value in
                guard let self else { return }
                if let error = responseFailure(value),
                   Self.isUserDeletedRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                   ) {
                    self.recordUserDeletedLocationZone(
                        accountScope: accountScope
                    )
                }
                guard self.accountChangeGeneration == expectedAccountGeneration else {
                    return
                }
                if let error = responseFailure(value) {
                    self.publishLateServerRetryIfCurrentAccount(
                        error,
                        expectedAccountGeneration: expectedAccountGeneration,
                        accountScope: accountScope
                    )
                }
                onLateSuccess(value)
            },
            operation: {
                if isWrite {
                    guard !self.storageModeChangeNeedsReadOnlyPull else {
                        throw CancellationError()
                    }
                    self.activeCloudWriteCount += 1
                    defer { self.activeCloudWriteCount -= 1 }
                    return try await operation()
                }
                return try await operation()
            }
        )
        try Task.checkCancellation()
        if let expectedWorkerGeneration,
           expectedAccountGeneration == accountChangeGeneration {
            workerProgressWatchdog.recordProgress(generation: expectedWorkerGeneration)
        }
        return value
    }

    private func preserveLateZoneEstablishment(accountScope: String) {
        guard store.activeCloudAccountScope == accountScope else { return }
        do {
            // This is an idempotent safety marker, never an acknowledgement
            // of points. Keep evidence of a created zone even after Stop so
            // a later user deletion cannot revive the old local cache.
            try store.markCloudZoneEstablished(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
            clearRecordedUserDeletedLocationZone(accountScope: accountScope)
        } catch {
            logger.error("Could not retain the late CloudKit zone marker: \(String(describing: error), privacy: .private)")
        }
    }

    private func recordUserDeletedLocationZone(accountScope: String) {
        guard !accountScope.isEmpty else { return }
        verifiedLocationSetup = nil
        var scopes = Set(
            defaults.stringArray(
                forKey: Self.userDeletedLocationZoneScopesDefaultsKey
            ) ?? []
        )
        if scopes.insert(accountScope).inserted {
            defaults.set(
                scopes.sorted(),
                forKey: Self.userDeletedLocationZoneScopesDefaultsKey
            )
        }
        if store.activeCloudAccountScope == accountScope {
            try? store.markCloudZoneEstablished(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
        }
    }

    private func hasRecordedUserDeletedLocationZone(
        accountScope: String
    ) -> Bool {
        guard !accountScope.isEmpty else { return false }
        return (defaults.stringArray(
            forKey: Self.userDeletedLocationZoneScopesDefaultsKey
        ) ?? []).contains(accountScope)
    }

    private func clearRecordedUserDeletedLocationZone(accountScope: String) {
        guard !accountScope.isEmpty else { return }
        var scopes = Set(
            defaults.stringArray(
                forKey: Self.userDeletedLocationZoneScopesDefaultsKey
            ) ?? []
        )
        guard scopes.remove(accountScope) != nil else { return }
        if scopes.isEmpty {
            defaults.removeObject(
                forKey: Self.userDeletedLocationZoneScopesDefaultsKey
            )
        } else {
            defaults.set(
                scopes.sorted(),
                forKey: Self.userDeletedLocationZoneScopesDefaultsKey
            )
        }
    }

    private func uploadPending(
        _ frozenEntries: [PendingLocationUpload],
        to database: any CloudSyncBackend,
        accountScope: String
    ) async throws {
        try Task.checkCancellation()
        let pendingEntries = frozenEntries
        guard !pendingEntries.isEmpty else { return }

        let pending = pendingEntries.map(\.point)
        let recordIDs = pending.map {
            CKRecord.ID(
                recordName: $0.id.uuidString,
                zoneID: Self.locationZoneID
            )
        }
        let existingResults = try await performCloudRequest(
            accountScope: accountScope,
            responseFailure: { Self.preferredCloudFailure(in: Array($0.values)) }
        ) { try await database.records(for: recordIDs) }
        let orderedExistingResults = recordIDs.compactMap {
            existingResults[$0]
        }
        if let failure = Self.preferredCloudFailure(
            in: orderedExistingResults,
            ignoring: Self.isUnknownItemError
        ) {
            throw failure
        }
        guard orderedExistingResults.count == recordIDs.count else {
            throw SyncIntegrityError.missingCloudKitResult
        }
        try Task.checkCancellation()
        var records: [CKRecord] = []
        var acknowledgedWithoutSave: [LocationPoint] = []
        var remoteWinners: [LocationPoint] = []
        var remoteDeletions: Set<UUID> = []

        for entry in pendingEntries {
            let point = entry.point
            let recordID = CKRecord.ID(
                recordName: point.id.uuidString,
                zoneID: Self.locationZoneID
            )
            guard let existingResult = existingResults[recordID] else {
                throw SyncIntegrityError.missingCloudKitResult
            }
            switch existingResult {
            case .success(let existingRecord):
                let summary = Self.decodingSummary(
                    for: [(recordID, .success(existingRecord))]
                )
                guard summary.invalidRecordCount == 0,
                      summary.failedRecordCount == 0,
                      let remotePoint = summary.points.first else {
                    throw SyncIntegrityError.invalidLocationRecord
                }
                if point.cloudPayloadVersion == remotePoint.cloudPayloadVersion {
                    acknowledgedWithoutSave.append(point)
                } else if TrackStore.shouldUpload(local: point, over: remotePoint) {
                    records.append(Self.makeRecord(
                        point,
                        zoneID: Self.locationZoneID,
                        existingRecord: existingRecord
                    ))
                } else {
                    remoteWinners.append(remotePoint)
                }
            case .failure(let error as CKError) where error.code == .unknownItem:
                if entry.hasRemoteRecord {
                    // This UUID was acknowledged before, so absence now is
                    // a real remote deletion rather than a new local point.
                    remoteDeletions.insert(point.id)
                } else {
                    records.append(Self.makeRecord(point, zoneID: Self.locationZoneID))
                }
            case .failure(let error):
                throw error
            }
        }

        if !remoteWinners.isEmpty || !remoteDeletions.isEmpty {
            try store.mergeRemote(
                remoteWinners,
                deletedRecordIDs: remoteDeletions,
                accountScope: accountScope
            )
        }
        if !acknowledgedWithoutSave.isEmpty {
            try store.markUploaded(
                snapshots: acknowledgedWithoutSave,
                accountScope: accountScope
            )
        }
        guard !records.isEmpty else { return }

        let result = try await performCloudRequest(
            accountScope: accountScope,
            isWrite: true,
            responseFailure: { Self.preferredCloudFailure(in: Array($0.saveResults.values)) }
        ) {
            try await database.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
        }

        var pendingByID: [UUID: LocationPoint] = [:]
        for point in pending {
            pendingByID[point.id] = point
        }
        var uploadedSnapshots: [LocationPoint] = []
        var orderedSaveResults: [Result<CKRecord, Error>] = []
        var hasMissingSaveResult = false
        for record in records {
            let recordID = record.recordID
            guard let saveResult = result.saveResults[recordID] else {
                hasMissingSaveResult = true
                continue
            }
            orderedSaveResults.append(saveResult)
            switch saveResult {
            case .success:
                guard let id = UUID(uuidString: recordID.recordName),
                      let snapshot = pendingByID[id] else { continue }
                uploadedSnapshots.append(snapshot)
            case .failure:
                break
            }
        }
        let preferredFailure = Self.preferredCloudFailure(
            in: orderedSaveResults
        )
        if Task.isCancelled {
            if let preferredFailure { throw preferredFailure }
            throw CancellationError()
        }
        // A refinement may replace a point with the same UUID while the
        // CloudKit request is suspended. Only acknowledge the exact payload
        // that was sent; a newer version stays pending for the next worker.
        try store.markUploaded(
            snapshots: uploadedSnapshots,
            accountScope: accountScope
        )
        if let preferredFailure { throw preferredFailure }
        if hasMissingSaveResult {
            throw SyncIntegrityError.missingCloudKitResult
        }
    }

    private func hasVerifiedLocationSetup(
        accountScope: String,
        replicaGenerationData: Data?
    ) -> Bool {
        guard let verifiedLocationSetup else { return false }
        let matches = verifiedLocationSetup.matches(
            accountScope: accountScope,
            cloudEnvironment: Self.cloudEnvironment,
            accountChangeGeneration: accountChangeGeneration,
            storageMode: settings.locationStorageMode,
            replicaGenerationData: replicaGenerationData,
            now: verifiedSetupClock()
        )
        if !matches { self.verifiedLocationSetup = nil }
        return matches
    }

    private func rememberVerifiedLocationSetup(
        accountScope: String,
        replicaGenerationData: Data?,
        workerGeneration: UInt64?
    ) throws {
        guard let workerGeneration,
              !Task.isCancelled,
              activeWorkerGeneration == workerGeneration,
              store.activeCloudAccountScope == accountScope,
              try store.cloudLocalReplicaGenerationData(
                accountScope: accountScope
              ) == replicaGenerationData else { return }
        verifiedLocationSetup = VerifiedLocationSetup(
            accountScope: accountScope,
            cloudEnvironment: Self.cloudEnvironment,
            accountChangeGeneration: accountChangeGeneration,
            storageMode: settings.locationStorageMode,
            replicaGenerationData: replicaGenerationData,
            verifiedAt: verifiedSetupClock()
        )
    }

    /// Only a complete, current-account setup is reusable. Subscription
    /// errors without Retry-After may fall back to ordinary pull, but that
    /// degraded pass must try to restore push notifications next time.
    private func verifyLocationSetup(
        in database: any CloudSyncBackend,
        bootstrapRemote: [LocationPoint]?,
        accountScope: String,
        recoveryMode: LocationZoneRecoveryMode? = nil
    ) async throws -> Bool {
        enterSyncPhase(.checkingCloudStorage)
        try await ensureLocationZone(
            in: database,
            accountScope: accountScope,
            recoveryMode: recoveryMode
        )
        try Task.checkCancellation()

        enterSyncPhase(.checkingLegacyMigration)
        try await migrateLegacyDefaultZoneIfNeeded(
            in: database,
            bootstrapRemote: bootstrapRemote,
            accountScope: accountScope,
            skipLegacyDefaultZoneImport: recoveryMode != nil
        )
        try Task.checkCancellation()

        do {
            enterSyncPhase(.settingUpChangeNotifications)
            try await ensureLocationChangesSubscription(
                in: database,
                accountScope: accountScope
            )
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The push subscription is optional unless CloudKit supplied a
            // container-wide Retry-After. Keep the existing pull fallback.
            if !Self.mayContinueAfterSubscriptionFailure(error) {
                throw error
            }
            logger.error(
                "CloudKit push subscription unavailable; ordinary sync will continue: \(String(describing: error), privacy: .private)"
            )
            return false
        }
    }

    private func applyLocationZoneRecoveryTransition(
        mode: LocationZoneRecoveryMode,
        accountScope: String
    ) throws {
        switch mode {
        case .clearLocalCacheAndReenable:
            do {
                try store.clearCurrentCloudAccountCacheForZoneRecovery(
                    accountScope: accountScope,
                    environment: Self.cloudEnvironment,
                    skipLegacyDefaultZoneImport: true
                )
            } catch TrackStore.AccountScopeError.changed {
                throw TrackStore.AccountScopeError.changed
            } catch {
                throw SyncIntegrityError.localCacheClearFailed
            }
            clearFreshUploadRetryCredit()
        case .keepLocalDataAndReenable:
            try store.clearCloudZoneRecoveryState(
                accountScope: accountScope,
                environment: Self.cloudEnvironment,
                skipLegacyDefaultZoneImport: true,
                requeueLocalPointsForUpload: true
            )
        }
        clearRecordedUserDeletedLocationZone(accountScope: accountScope)
        volatileCloudChangeTokenDataByAccountScope[accountScope] = nil
        verifiedLocationSetup = nil
        discardPendingRemoteChangePages()
        discardPendingRemoteQueries()
    }

    private func ensureLocationZone(
        in database: any CloudSyncBackend,
        accountScope: String,
        recoveryMode: LocationZoneRecoveryMode? = nil
    ) async throws {
        if let recoveryMode,
           store.isPersistenceBlocked || store.isLoadingHistory {
            if recoveryMode == .clearLocalCacheAndReenable {
                throw SyncIntegrityError.localCacheClearFailed
            }
            if store.isPersistenceBlocked {
                throw TrackStore.AccountScopeError.localCacheUnavailable(
                    store.persistenceError ?? L10n.text("地点存储已暂停")
                )
            }
            throw TrackStore.AccountScopeError.localCacheUnavailable(
                L10n.text("地点历史仍在载入，请稍后重试")
            )
        }
        do {
            let results = try await performCloudRequest(
                accountScope: accountScope,
                responseFailure: { Self.preferredCloudFailure(in: Array($0.values)) },
                onLateSuccess: { [weak self] results in
                    if case .success? = results[Self.locationZoneID] {
                        self?.preserveLateZoneEstablishment(accountScope: accountScope)
                    }
                }
            ) { try await database.recordZones(for: [Self.locationZoneID]) }
            guard let result = results[Self.locationZoneID] else {
                throw SyncIntegrityError.missingCloudKitResult
            }
            switch result {
            case .success:
                try Task.checkCancellation()
                if let recoveryMode {
                    try applyLocationZoneRecoveryTransition(
                        mode: recoveryMode,
                        accountScope: accountScope
                    )
                } else {
                    clearRecordedUserDeletedLocationZone(accountScope: accountScope)
                }
                try store.markCloudZoneEstablished(
                    accountScope: accountScope,
                    environment: Self.cloudEnvironment
                )
                if recoveryMode != nil {
                    clearLocationZoneRecoveryState()
                }
                return
            case .failure(let error):
                if Self.retryAfterInterval(for: error) != nil {
                    throw error
                }
                if Self.isUserDeletedRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) {
                    if recoveryMode == nil {
                        recordUserDeletedLocationZone(accountScope: accountScope)
                        throw SyncIntegrityError.previouslyEstablishedZoneMissing
                    }
                } else {
                    guard Self.isMissingRecordZoneError(
                        error,
                        zoneID: Self.locationZoneID
                    ) else {
                        throw error
                    }
                }
            }
        } catch {
            if Self.retryAfterInterval(for: error) != nil {
                throw error
            }
            if Self.isUserDeletedRecordZoneError(
                error,
                zoneID: Self.locationZoneID
            ) {
                if recoveryMode == nil {
                    recordUserDeletedLocationZone(accountScope: accountScope)
                    throw SyncIntegrityError.previouslyEstablishedZoneMissing
                }
            } else {
                guard Self.isMissingRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) else {
                    throw error
                }
            }
        }
        try Task.checkCancellation()

        if recoveryMode == nil {
            let zoneWasEstablished = try store.hasEstablishedCloudZone(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
            let zoneWasUserDeleted = hasRecordedUserDeletedLocationZone(
                accountScope: accountScope
            )
            let migrationWasCompleted = try store.hasCompletedLegacyCloudMigration(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
            let remoteZoneSentinelExists = try await hasMetadataRecord(
                named: Self.zoneEstablishedSentinelRecordName,
                zoneID: CKRecordZone.default().zoneID,
                in: database,
                accountScope: accountScope
            )
            try Task.checkCancellation()
            if zoneWasEstablished || zoneWasUserDeleted || migrationWasCompleted || remoteZoneSentinelExists {
                // A previously established zone disappearing usually means the
                // user cleared this app's iCloud data. Do not silently recreate it
                // and resurrect a local cache into the cloud.
                throw SyncIntegrityError.previouslyEstablishedZoneMissing
            }
        }

        let zone = CKRecordZone(zoneID: Self.locationZoneID)
        let result = try await performCloudRequest(
            accountScope: accountScope,
            isWrite: true,
            responseFailure: { Self.preferredCloudFailure(in: Array($0.saveResults.values)) },
            onLateSuccess: { [weak self] result in
                if case .success? = result.saveResults[Self.locationZoneID] {
                    self?.preserveLateZoneEstablishment(accountScope: accountScope)
                }
            }
        ) { try await database.saveRecordZone(zone) }
        guard let saveResult = result.saveResults[Self.locationZoneID] else {
            throw SyncIntegrityError.missingCloudKitResult
        }
        _ = try saveResult.get()
        try Task.checkCancellation()
        if let recoveryMode {
            try applyLocationZoneRecoveryTransition(
                mode: recoveryMode,
                accountScope: accountScope
            )
        }
        // Persist this before any point is uploaded. If the user deletes the
        // zone after an interrupted migration, the next launch must not
        // silently recreate it from an old local cache.
        try store.markCloudZoneEstablished(
            accountScope: accountScope,
            environment: Self.cloudEnvironment
        )
        if recoveryMode != nil {
            clearLocationZoneRecoveryState()
        }
        try Task.checkCancellation()
    }

    private func migrateLegacyDefaultZoneIfNeeded(
        in database: any CloudSyncBackend,
        bootstrapRemote: [LocationPoint]?,
        accountScope: String,
        skipLegacyDefaultZoneImport: Bool = false
    ) async throws {
        let localMigrationComplete = try store.hasCompletedLegacyCloudMigration(
            accountScope: accountScope,
            environment: Self.cloudEnvironment
        )
        let pendingRecoverySkipLegacyImport = try store
            .hasPendingRecoverySkipLegacyDefaultZoneImport(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
        let shouldSkipLegacyDefaultZoneImport =
            skipLegacyDefaultZoneImport || pendingRecoverySkipLegacyImport
        enterSyncPhase(.checkingLegacyMigration)
        let remoteMigrationMarkerExists =
            try await hasRemoteLegacyMigrationMarker(in: database, accountScope: accountScope)
        try Task.checkCancellation()
        if remoteMigrationMarkerExists {
            try await saveDefaultZoneEstablishedSentinel(in: database, accountScope: accountScope)
            try Task.checkCancellation()
            if !localMigrationComplete || pendingRecoverySkipLegacyImport {
                try store.markLegacyCloudMigrationCompleted(
                    accountScope: accountScope,
                    environment: Self.cloudEnvironment
                )
            }
            discardPendingRemoteQueries()
            return
        }
        if localMigrationComplete {
            try await saveRemoteLegacyMigrationMarker(in: database, accountScope: accountScope)
            try Task.checkCancellation()
            try await saveDefaultZoneEstablishedSentinel(in: database, accountScope: accountScope)
            try Task.checkCancellation()
            if pendingRecoverySkipLegacyImport {
                try store.markLegacyCloudMigrationCompleted(
                    accountScope: accountScope,
                    environment: Self.cloudEnvironment
                )
            }
            discardPendingRemoteQueries()
            return
        }

        // The old default zone cannot provide a change token. Import it once,
        // upload the complete verified union idempotently, then leave the old
        // records untouched as a recovery copy.
        let legacyPoints: [LocationPoint]
        if shouldSkipLegacyDefaultZoneImport {
            legacyPoints = []
        } else {
            enterSyncPhase(.readingLegacyLocations)
            legacyPoints = if let bootstrapRemote {
                bootstrapRemote
            } else {
                try await fetchAllPoints(from: database, accountScope: accountScope)
            }
        }
        try Task.checkCancellation()
        let localPoints = store.points
        if legacyPoints.isEmpty, localPoints.isEmpty {
            // A fresh device with no legacy/default-zone data has nothing to
            // migrate. Scanning the whole v2 zone here would download every
            // point once, only for the change stream below to download it all
            // again from its initial token. Finish the migration marker and
            // let the normal change stream build the first local snapshot.
            enterSyncPhase(.migratingLegacyLocations)
            try await saveRemoteLegacyMigrationMarker(
                in: database,
                accountScope: accountScope
            )
            try Task.checkCancellation()
            try await saveDefaultZoneEstablishedSentinel(
                in: database,
                accountScope: accountScope
            )
            try Task.checkCancellation()
            try store.markLegacyCloudMigrationCompleted(
                accountScope: accountScope,
                environment: Self.cloudEnvironment
            )
            discardPendingRemoteQueries()
            return
        }
        enterSyncPhase(.readingExistingCloudLocations)
        let existingV2Points = try await fetchAllPoints(
            from: database,
            accountScope: accountScope,
            inZoneWith: Self.locationZoneID
        )
        try Task.checkCancellation()
        async let preparedMigration = Task.detached(priority: .userInitiated) {
            var migrationByID: [UUID: LocationPoint] = [:]
            migrationByID.reserveCapacity(
                legacyPoints.count + existingV2Points.count + localPoints.count
            )
            for point in legacyPoints { migrationByID[point.id] = point }
            // Existing v2 data is authoritative over the legacy snapshot. This
            // prevents a second device's one-time migration from rolling back
            // a refinement that has already reached the new zone.
            for point in existingV2Points { migrationByID[point.id] = point }
            for point in localPoints
            where point.needsUpload || migrationByID[point.id] == nil {
                migrationByID[point.id] = point
            }
            let existingV2IDs = Set(existingV2Points.map(\.id))
            return migrationByID.values
                .filter { !existingV2IDs.contains($0.id) }
                .sorted {
                    if $0.timestamp == $1.timestamp {
                        return $0.id.uuidString < $1.id.uuidString
                    }
                    return $0.timestamp < $1.timestamp
                }
        }.value
        async let loadedPending = store.pendingUploadInBackground(
            limit: Int.max,
            accountScope: accountScope
        )
        let migrationPoints = await preparedMigration
        let pendingSnapshots = try await loadedPending
        let pendingByVersion = await Task.detached(priority: .userInitiated) {
            Dictionary(
                pendingSnapshots.map { ($0.cloudPayloadVersion, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        }.value

        enterSyncPhase(.migratingLegacyLocations)
        for start in stride(from: 0, to: migrationPoints.count, by: 200) {
            try Task.checkCancellation()
            let end = min(start + 200, migrationPoints.count)
            let records = migrationPoints[start..<end].map {
                Self.makeRecord($0, zoneID: Self.locationZoneID)
            }
            let result = try await performCloudRequest(
                accountScope: accountScope,
                isWrite: true,
                responseFailure: { Self.preferredCloudFailure(in: Array($0.saveResults.values)) }
            ) {
                try await database.modifyRecords(
                    saving: records,
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: false
                )
            }
            var orderedSaveResults: [Result<CKRecord, Error>] = []
            var successfulRecordIDs: Set<CKRecord.ID> = []
            var hasMissingSaveResult = false
            for record in records {
                guard let saveResult = result.saveResults[record.recordID] else {
                    hasMissingSaveResult = true
                    continue
                }
                orderedSaveResults.append(saveResult)
                if case .success = saveResult {
                    successfulRecordIDs.insert(record.recordID)
                }
            }
            let preferredFailure = Self.preferredCloudFailure(
                in: orderedSaveResults
            )
            if Task.isCancelled {
                if let preferredFailure { throw preferredFailure }
                throw CancellationError()
            }
            // Acknowledge at most one CloudKit batch at a time. This keeps
            // SQLite work bounded and yields the UI between large legacy
            // migrations instead of one unbounded MainActor transaction.
            let acknowledged: [LocationPoint] = zip(
                migrationPoints[start..<end],
                records
            ).compactMap { pair -> LocationPoint? in
                let (point, record) = pair
                guard successfulRecordIDs.contains(record.recordID) else {
                    return nil
                }
                return pendingByVersion[point.cloudPayloadVersion]
            }
            if !acknowledged.isEmpty {
                try store.markUploaded(
                    snapshots: acknowledged,
                    accountScope: accountScope
                )
            }
            if let preferredFailure { throw preferredFailure }
            if hasMissingSaveResult {
                throw SyncIntegrityError.missingCloudKitResult
            }
            await Task.yield()
        }
        try Task.checkCancellation()

        // A fixed record in the v2 zone makes this migration truly one-time
        // across iPhone, iPad and Mac. It deliberately reuses the existing
        // LocationPoint schema so Production needs no new record type/fields.
        try await saveRemoteLegacyMigrationMarker(in: database, accountScope: accountScope)
        try Task.checkCancellation()
        try await saveDefaultZoneEstablishedSentinel(in: database, accountScope: accountScope)
        try Task.checkCancellation()
        try store.markLegacyCloudMigrationCompleted(
            accountScope: accountScope,
            environment: Self.cloudEnvironment
        )
        discardPendingRemoteQueries()
    }

    private func hasRemoteLegacyMigrationMarker(
        in database: any CloudSyncBackend,
        accountScope: String,
        treatMissingZoneAsAbsent: Bool = false
    ) async throws -> Bool {
        try await hasMetadataRecord(
            named: Self.legacyMigrationMarkerRecordName,
            zoneID: Self.locationZoneID,
            in: database,
            accountScope: accountScope,
            treatMissingZoneAsAbsent: treatMissingZoneAsAbsent
        )
    }

    private func hasMetadataRecord(
        named recordName: String,
        zoneID: CKRecordZone.ID,
        in database: any CloudSyncBackend,
        accountScope: String,
        treatMissingZoneAsAbsent: Bool = false
    ) async throws -> Bool {
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        func isUserDeletedZoneError(_ error: Error) -> Bool {
            if Self.isUserDeletedRecordZoneError(error, zoneID: zoneID) {
                return true
            }
            if let ckError = error as? CKError,
               ckError.code == .partialFailure,
               let itemError = ckError.partialErrorsByItemID?[recordID] {
                return Self.isUserDeletedRecordZoneError(
                    itemError,
                    zoneID: zoneID
                )
            }
            return false
        }
        func isMissingZoneError(_ error: Error) -> Bool {
            if Self.isMissingRecordZoneError(error, zoneID: zoneID) {
                return true
            }
            if let ckError = error as? CKError,
               ckError.code == .partialFailure,
               let itemError = ckError.partialErrorsByItemID?[recordID] {
                return Self.retryAfterInterval(for: itemError) == nil
                    && Self.isMissingRecordZoneError(
                        itemError,
                        zoneID: zoneID
                    )
            }
            return false
        }
        func shouldTreatZoneErrorAsAbsent(_ error: Error) -> Bool {
            let isUserDeleted = isUserDeletedZoneError(error)
            if zoneID == Self.locationZoneID, isUserDeleted {
                recordUserDeletedLocationZone(accountScope: accountScope)
            }
            guard treatMissingZoneAsAbsent,
                  Self.retryAfterInterval(for: error) == nil else {
                return false
            }
            return isUserDeleted || isMissingZoneError(error)
        }
        let results: [CKRecord.ID: Result<CKRecord, Error>]
        do {
            results = try await performCloudRequest(
                accountScope: accountScope,
                responseFailure: { Self.preferredCloudFailure(in: Array($0.values)) }
            ) { try await database.records(for: [recordID]) }
        } catch {
            if shouldTreatZoneErrorAsAbsent(error) {
                return false
            }
            throw error
        }
        guard let result = results[recordID] else {
            throw SyncIntegrityError.missingCloudKitResult
        }
        switch result {
        case .success:
            return true
        case .failure(let error as CKError)
            where error.code == .unknownItem
                && Self.retryAfterInterval(for: error) == nil:
            return false
        case .failure(let error):
            if shouldTreatZoneErrorAsAbsent(error) {
                return false
            }
            throw error
        }
    }

    private func saveRemoteLegacyMigrationMarker(
        in database: any CloudSyncBackend,
        accountScope: String
    ) async throws {
        try await saveMetadataRecord(
            named: Self.legacyMigrationMarkerRecordName,
            zoneID: Self.locationZoneID,
            in: database,
            accountScope: accountScope
        )
    }

    private func saveDefaultZoneEstablishedSentinel(
        in database: any CloudSyncBackend,
        accountScope: String
    ) async throws {
        let sentinelExists = try await hasMetadataRecord(
            named: Self.zoneEstablishedSentinelRecordName,
            zoneID: CKRecordZone.default().zoneID,
            in: database,
            accountScope: accountScope
        )
        try Task.checkCancellation()
        if sentinelExists {
            return
        }
        try await saveMetadataRecord(
            named: Self.zoneEstablishedSentinelRecordName,
            zoneID: CKRecordZone.default().zoneID,
            in: database,
            accountScope: accountScope
        )
    }

    private func saveMetadataRecord(
        named recordName: String,
        zoneID: CKRecordZone.ID,
        in database: any CloudSyncBackend,
        accountScope: String
    ) async throws {
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        let record = CKRecord(recordType: "LocationPoint", recordID: recordID)
        record["timestamp"] = Date(timeIntervalSince1970: 0) as CKRecordValue
        record["latitude"] = 0.0 as CKRecordValue
        record["longitude"] = 0.0 as CKRecordValue
        record["altitude"] = 0.0 as CKRecordValue
        record["accuracy"] = 0.0 as CKRecordValue
        record["source"] = LocationPoint.Source.cloud.rawValue as CKRecordValue
        let result = try await performCloudRequest(
            accountScope: accountScope,
            isWrite: true,
            responseFailure: { Self.preferredCloudFailure(in: Array($0.saveResults.values)) }
        ) {
            try await database.modifyRecords(
                saving: [record],
                deleting: [],
                savePolicy: .changedKeys,
                atomically: true
            )
        }
        guard let saveResult = result.saveResults[recordID] else {
            throw SyncIntegrityError.missingCloudKitResult
        }
        _ = try saveResult.get()
    }

    private func validateRemoteChangePages(
        _ pages: RemoteChangePageAccumulator
    ) throws {
        do {
            guard settings.locationStorageMode == pages.storageMode,
                  store.activeCloudAccountScope == pages.accountScope,
                  try store.cloudLocalReplicaGenerationData(
                    accountScope: pages.accountScope
                  ) == pages.replicaGenerationData else {
                throw TrackStore.AccountScopeError.localReplicaChanged
            }
        } catch {
            discardPendingRemoteChangePages()
            throw error
        }
    }

    private func discardPendingRemoteChangePages() {
        pendingRemoteChangePages?.discardInFlightPage()
        pendingRemoteChangePages = nil
    }

    private static func remoteQueryKey(for zoneID: CKRecordZone.ID?) -> String {
        guard let zoneID else { return "default-zone" }
        return "\(zoneID.ownerName):\(zoneID.zoneName)"
    }

    private func remoteQueryReplicaGenerationData(
        accountScope: String
    ) throws -> Data? {
        // Legacy-account verification can query before TrackStore binds the
        // resolved account. The generation is checked as soon as it is bound.
        guard store.activeCloudAccountScope == accountScope else { return nil }
        return try store.cloudLocalReplicaGenerationData(accountScope: accountScope)
    }

    private func validateRemoteQuery(_ query: RemoteQueryAccumulator) throws {
        do {
            let boundScope = store.activeCloudAccountScope
            guard pendingRemoteQueries[query.zoneKey] === query,
                  settings.locationStorageMode == query.storageMode,
                  accountChangeGeneration == query.accountChangeGeneration,
                  boundScope == query.boundAccountScopeAtStart
                    || boundScope == query.accountScope,
                  try remoteQueryReplicaGenerationData(
                    accountScope: query.accountScope
                  ) == query.replicaGenerationData else {
                throw TrackStore.AccountScopeError.localReplicaChanged
            }
        } catch {
            discardPendingRemoteQueries()
            throw error
        }
    }

    private func discardPendingRemoteQueries() {
        for query in pendingRemoteQueries.values {
            query.discardInFlightPage()
        }
        pendingRemoteQueries.removeAll()
    }

    private func remoteQueryFlightDidComplete(
        _ flight: RemoteQueryFlight,
        result: Result<CloudSyncQueryPage, Error>,
        query: RemoteQueryAccumulator
    ) {
        guard pendingRemoteQueries[query.zoneKey] === query,
              query.inFlightPage === flight else { return }
        do {
            try validateRemoteQuery(query)
        } catch {
            return
        }
        switch result {
        case .success(let page):
            if let error = Self.preferredCloudFailure(
                in: page.matchResults.map(\.1)
            ) {
                query.inFlightPage = nil
                publishLateServerRetryIfCurrentAccount(
                    error,
                    expectedAccountGeneration: query.accountChangeGeneration,
                    accountScope: query.accountScope
                )
            } else {
                flight.permitsResume = true
                if !flight.hasRequestedResume,
                   wakeDeferredDemandAfterRemoteReadSuccess(
                    accountScope: query.accountScope
                   ) {
                    flight.hasRequestedResume = true
                }
            }
        case .failure(let error):
            query.inFlightPage = nil
            publishLateServerRetryIfCurrentAccount(
                error,
                expectedAccountGeneration: query.accountChangeGeneration,
                accountScope: query.accountScope
            )
        }
    }

    private func waitForRetainedRemoteQueryFlight(
        _ flight: RemoteQueryFlight
    ) async throws -> CloudSyncQueryPage {
        let page = try await ICloudRequestDeadline.run(timeout: requestTimeout) {
            try await flight.value()
        }
        try Task.checkCancellation()
        if let activeWorkerGeneration {
            workerProgressWatchdog.recordProgress(generation: activeWorkerGeneration)
        }
        return page
    }

    /// A completed read is new progress. Resume the durable demand promptly
    /// instead of waiting out a local exponential backoff caused only by the
    /// old worker's deadline. An explicit Stop discards the staged read.
    @discardableResult
    private func wakeDeferredDemandAfterRemoteReadSuccess(
        accountScope: String
    ) -> Bool {
        guard worker == nil,
              settings.locationStorageMode.usesICloud,
              !deferredRetryDemands.isEmpty,
              !demands.isEmpty,
              !automaticRetryEnforcesServerNotBefore,
              userRequestedRetryNotBefore == nil,
              !storageModeChangeIsPending,
              activeLocalMergeCount == 0,
              operationArbiter.serverRetryNotBefore(for: accountScope) == nil else {
            return false
        }
        automaticRetryNotBefore = Date()
        automaticRetryIsPaused = false
        retryWakeTask?.cancel()
        retryWakeTask = nil
        retryWakeDate = nil
        persistDeferredRetryState()
        return startWorker() != nil
    }

    private func remotePageFlightDidComplete(
        _ flight: RemotePageFlight,
        result: Result<CloudSyncChangePage, Error>,
        pages: RemoteChangePageAccumulator,
        backend: any CloudSyncBackend,
        expectedAccountGeneration: UInt64
    ) {
        guard pendingRemoteChangePages === pages,
              pages.inFlightPage === flight,
              accountChangeGeneration == expectedAccountGeneration else { return }
        do {
            try validateRemoteChangePages(pages)
        } catch {
            return
        }
        switch result {
        case .success(let page):
            if let failure = Self.preferredCloudFailure(
                in: Array(page.modificationResultsByID.values)
            ) {
                if Self.isUserDeletedRecordZoneError(
                    failure, zoneID: Self.locationZoneID
                ) {
                    recordUserDeletedLocationZone(
                        accountScope: pages.accountScope
                    )
                    verifiedLocationSetup = nil
                } else if Self.isMissingRecordZoneError(
                    failure, zoneID: Self.locationZoneID
                ) {
                    verifiedLocationSetup = nil
                }
                publishLateServerRetryIfCurrentAccount(
                    failure,
                    expectedAccountGeneration: expectedAccountGeneration,
                    accountScope: pages.accountScope
                )
                if !Self.remotePageFailureNeedsWorkerRecovery(failure) {
                    // Retry starts a new request. Replaying a completed
                    // transport failure would waste another retry interval.
                    pages.inFlightPage = nil
                }
            } else if let tokenData = page.tokenData,
                      backend.isValidChangeTokenData(tokenData),
                      !page.moreComing || tokenData != flight.startingTokenData {
                flight.permitsResume = true
                if !flight.hasRequestedResume,
                   wakeDeferredDemandAfterRemoteReadSuccess(
                    accountScope: pages.accountScope
                   ) {
                    flight.hasRequestedResume = true
                }
            }
        case .failure(let error):
            // Register a server throttle even if a replacement worker is
            // waiting locally. It must not issue account/zone requests after
            // this callback until CloudKit's not-before date.
            if Self.isUserDeletedRecordZoneError(
                error, zoneID: Self.locationZoneID
            ) {
                recordUserDeletedLocationZone(
                    accountScope: pages.accountScope
                )
                verifiedLocationSetup = nil
            } else if Self.isMissingRecordZoneError(
                error, zoneID: Self.locationZoneID
            ) {
                verifiedLocationSetup = nil
            }
            publishLateServerRetryIfCurrentAccount(
                error,
                expectedAccountGeneration: expectedAccountGeneration,
                accountScope: pages.accountScope
            )
            if !Self.remotePageFailureNeedsWorkerRecovery(error) {
                pages.inFlightPage = nil
            }
        }
    }

    private static func remotePageFailureNeedsWorkerRecovery(_ error: Error) -> Bool {
        guard retryAfterInterval(for: error) == nil else { return false }
        // These responses change how the current worker handles its durable
        // checkpoint or cloud zone, so retain them until that path consumes them.
        return (error as? CKError)?.code == .changeTokenExpired
            || isUserDeletedRecordZoneError(error, zoneID: locationZoneID)
            || isMissingRecordZoneError(error, zoneID: locationZoneID)
    }

    private func waitForRetainedRemotePageFlight(
        _ flight: RemotePageFlight
    ) async throws -> CloudSyncChangePage {
        let page = try await ICloudRequestDeadline.run(timeout: requestTimeout) {
            try await flight.value()
        }
        try Task.checkCancellation()
        if let activeWorkerGeneration {
            workerProgressWatchdog.recordProgress(generation: activeWorkerGeneration)
        }
        return page
    }

    private func fetchIncrementalChanges(
        from database: any CloudSyncBackend,
        accountScope: String,
        readOnlyStorageModePull: Bool = false
    ) async throws {
        let persistedTokenData = try store.cloudChangeTokenData(
            accountScope: accountScope,
            environment: Self.cloudEnvironment
        )
        let tokenData = persistedTokenData
            ?? volatileCloudChangeTokenDataByAccountScope[accountScope]
        let replicaGenerationData = try store.cloudLocalReplicaGenerationData(
            accountScope: accountScope
        )
        let storageMode = settings.locationStorageMode
        var pages: RemoteChangePageAccumulator
        if let pendingRemoteChangePages,
           pendingRemoteChangePages.belongsTo(
            accountScope: accountScope,
            cloudEnvironment: Self.cloudEnvironment,
            storageMode: storageMode,
            replicaGenerationData: replicaGenerationData,
            originTokenData: tokenData
           ) {
            pages = pendingRemoteChangePages
            logger.info(
                "Resuming CloudKit zone pull after \(pages.pageCount, privacy: .public) pages"
            )
        } else {
            discardPendingRemoteChangePages()
            pages = RemoteChangePageAccumulator(
                accountScope: accountScope,
                cloudEnvironment: Self.cloudEnvironment,
                storageMode: storageMode,
                replicaGenerationData: replicaGenerationData,
                originTokenData: tokenData,
                nextTokenData: tokenData,
                isFullSnapshot: tokenData.map {
                    !database.isValidChangeTokenData($0)
                } ?? true
            )
            pendingRemoteChangePages = pages
        }
        let owningWorkerGeneration = activeWorkerGeneration

        while true {
            try Task.checkCancellation()
            try validateRemoteChangePages(pages)
            do {
                enterSyncPhase(.downloadingLocations)
                // Only tokens returned by this server can enter the staged
                // continuation. A corrupt stored checkpoint restarts with a
                // full snapshot, as before; a corrupt staged token fails
                // closed instead of silently replaying the same first page.
                let requestTokenData: Data?
                if let nextTokenData = pages.nextTokenData,
                   database.isValidChangeTokenData(nextTokenData) {
                    requestTokenData = nextTokenData
                } else if pages.pageCount == 0 {
                    requestTokenData = nil
                } else {
                    discardPendingRemoteChangePages()
                    throw SyncIntegrityError.invalidChangeToken
                }
                let flight: RemotePageFlight
                if let existing = pages.inFlightPage,
                   existing.startingTokenData == requestTokenData {
                    flight = existing
                } else {
                    pages.discardInFlightPage()
                    if let retryDate = operationArbiter.serverRetryNotBefore(
                        for: accountScope
                    ) {
                        throw NSError(
                            domain: CKErrorDomain,
                            code: CKError.serviceUnavailable.rawValue,
                            userInfo: [
                                CKErrorRetryAfterKey:
                                    max(0, retryDate.timeIntervalSinceNow)
                            ]
                        )
                    }
                    let expectedAccountGeneration = accountChangeGeneration
                    flight = RemotePageFlight(
                        backend: database,
                        startingTokenData: requestTokenData,
                        limit: 200,
                        onCompletion: { [weak self, weak pages] flight, result in
                            guard let self, let pages else { return }
                            self.remotePageFlightDidComplete(
                                flight,
                                result: result,
                                pages: pages,
                                backend: database,
                                expectedAccountGeneration:
                                    expectedAccountGeneration
                            )
                        }
                    )
                    pages.inFlightPage = flight
                }
                let page = try await waitForRetainedRemotePageFlight(flight)
                let orderedModifications = page.modificationResultsByID
                    .sorted {
                        Self.cloudRecordIDIsOrderedBefore($0.key, $1.key)
                    }
                if let failure = Self.preferredCloudFailure(
                    in: orderedModifications.map(\.value)
                ) {
                    throw failure
                }
                try Task.checkCancellation()
                try validateRemoteChangePages(pages)

                var rawResults: [(CKRecord.ID, Result<CKRecord, Error>)] = []
                rawResults.reserveCapacity(page.modificationResultsByID.count)
                for (recordID, result) in orderedModifications {
                    switch result {
                    case .success(let record):
                        guard record.recordType == "LocationPoint" else {
                            continue
                        }
                        rawResults.append((recordID, .success(record)))
                    case .failure(let error):
                        throw error
                    }
                }

                let summary = Self.decodingSummary(for: rawResults)
                guard summary.invalidRecordCount == 0,
                      summary.failedRecordCount == 0 else {
                    throw SyncIntegrityError.invalidLocationRecord
                }
                let pageDeletedIDs: Set<UUID> = Set(page.deletions.compactMap { deletion in
                    guard deletion.recordType == "LocationPoint" else { return nil }
                    return UUID(uuidString: deletion.recordID.recordName)
                })
                guard let pageTokenData = page.tokenData,
                      database.isValidChangeTokenData(pageTokenData) else {
                    throw SyncIntegrityError.invalidChangeToken
                }
                if page.moreComing,
                   pages.nextTokenData == pageTokenData {
                    // CloudKit says another page exists, but returning the
                    // exact request checkpoint cannot advance this loop.
                    // Break it with a bounded retry instead of refreshing
                    // the inactivity watchdog forever.
                    throw SyncIntegrityError.stalledChangeToken
                }
                pages.append(
                    points: summary.points,
                    deletedIDs: pageDeletedIDs,
                    nextTokenData: pageTokenData
                )
                pages.inFlightPage = nil
                pendingRemoteChangePages = pages
                if pages.pageCount == 1 || pages.pageCount.isMultiple(of: 20) {
                    logger.info(
                        "CloudKit zone pull received \(pages.pageCount, privacy: .public) pages and \(pages.modificationsByID.count, privacy: .public) current points"
                    )
                }
                guard page.moreComing else {
                    enterSyncPhase(.savingDownloadedLocations)
                    // Publish and rebuild the UI indexes once per complete
                    // change batch—not once for every 200-record page. The
                    // final point set and checkpoint still share one SQLite
                    // transaction, so a crash can replay but never skip data.
                    let remoteMutations = Array(pages.modificationsByID.values)
                    let fullSnapshotGPXMutations =
                        enablesSystemSideEffects && pages.isFullSnapshot
                        ? try await DailyGPXExportService.shared
                            .remoteMutationsMissingFromExistingGPXInBackground(
                                remoteMutations
                            )
                        : []
                    try Task.checkCancellation()
                    try validateRemoteChangePages(pages)

                    activeLocalMergeCount += 1
                    let appliedRemoteMutations: [LocationPoint]
                    do {
                        appliedRemoteMutations = try await store
                            .mergeRemoteInBackground(
                                remoteMutations,
                                deletedRecordIDs: pages.deletedIDs,
                                additionalGPXMutations: fullSnapshotGPXMutations,
                                changeTokenData: pageTokenData,
                                changeTokenEnvironment: Self.cloudEnvironment,
                                isFullSnapshot: pages.isFullSnapshot,
                                accountScope: accountScope
                            )
                    } catch {
                        finishActiveLocalMerge()
                        throw error
                    }
                    finishActiveLocalMerge()
                    if !settings.locationStorageMode.retainsLocalCopy {
                        // iCloud-only deliberately omits remote rows from the
                        // on-disk cache, but its in-memory snapshot is complete.
                        // Keep the checkpoint for this process so every new
                        // location does not replay the entire zone again. A cold
                        // launch still starts with a full snapshot as intended.
                        volatileCloudChangeTokenDataByAccountScope[accountScope] =
                            pageTokenData
                    }
                    let mutationsToMark = pages.isFullSnapshot
                        ? fullSnapshotGPXMutations
                        : appliedRemoteMutations
                    if enablesSystemSideEffects && !mutationsToMark.isEmpty {
                        // This marker schedules an immediate write. The
                        // SQLite journal committed with the token is the
                        // durable recovery source if this process exits here.
                        _ = DailyGPXExportService.shared.noteLocationMutations(
                            mutationsToMark,
                            exportImmediately: false
                        )
                    }
                    try Task.checkCancellation()
                    guard activeWorkerGeneration == owningWorkerGeneration else {
                        throw CancellationError()
                    }
                    discardPendingRemoteChangePages()
                    logger.info(
                        "CloudKit zone pull merged after \(pages.pageCount, privacy: .public) pages"
                    )
                    return
                }
            } catch let error as CKError
                where error.code == .changeTokenExpired
                    && Self.retryAfterInterval(for: error) == nil
                    && !pages.didResetExpiredToken {
                // A token from a deleted or replaced zone cannot justify
                // reusing the previous setup while replaying from the start.
                verifiedLocationSetup = nil
                try store.clearCloudChangeToken(
                    accountScope: accountScope,
                    environment: Self.cloudEnvironment
                )
                volatileCloudChangeTokenDataByAccountScope[accountScope] = nil
                pages = RemoteChangePageAccumulator(
                    accountScope: accountScope,
                    cloudEnvironment: Self.cloudEnvironment,
                    storageMode: storageMode,
                    replicaGenerationData: replicaGenerationData,
                    originTokenData: nil,
                    nextTokenData: nil,
                    isFullSnapshot: true,
                    didResetExpiredToken: true
                )
                discardPendingRemoteChangePages()
                pendingRemoteChangePages = pages
                if !readOnlyStorageModePull {
                    // Revalidate in this same worker before a full replay.
                    // This retains the existing one-time migration recovery
                    // behavior, including its remote deletion safeguards.
                    do {
                        let replicaGenerationData = try store
                            .cloudLocalReplicaGenerationData(
                                accountScope: accountScope
                            )
                        let fullyVerified = try await verifyLocationSetup(
                            in: database,
                            bootstrapRemote: nil,
                            accountScope: accountScope
                        )
                        if fullyVerified {
                            try rememberVerifiedLocationSetup(
                                accountScope: accountScope,
                                replicaGenerationData: replicaGenerationData,
                                workerGeneration: owningWorkerGeneration
                            )
                        }
                    } catch {
                        discardPendingRemoteChangePages()
                        throw error
                    }
                }
            } catch let error as CKError
                where error.code == .changeTokenExpired {
                // A second expiry in this pass must not preserve a staged
                // continuation whose checkpoint CloudKit has rejected.
                verifiedLocationSetup = nil
                discardPendingRemoteChangePages()
                throw error
            } catch TrackStore.AccountScopeError.localReplicaChanged {
                discardPendingRemoteChangePages()
                throw TrackStore.AccountScopeError.localReplicaChanged
            } catch {
                if !(error is CancellationError),
                   pages.inFlightPage?.isCompleted == true {
                    pages.inFlightPage = nil
                }
                if Self.isUserDeletedRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) {
                    recordUserDeletedLocationZone(accountScope: accountScope)
                }
                if Self.retryAfterInterval(for: error) != nil {
                    throw error
                }
                if Self.isUserDeletedRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) || Self.isMissingRecordZoneError(
                    error,
                    zoneID: Self.locationZoneID
                ) {
                    verifiedLocationSetup = nil
                    discardPendingRemoteChangePages()
                    if readOnlyStorageModePull {
                        volatileCloudChangeTokenDataByAccountScope[accountScope] = nil
                        return
                    }
                    throw SyncIntegrityError.previouslyEstablishedZoneMissing
                }
                throw error
            }
        }
    }

    static func encodeChangeToken(_ token: CKServerChangeToken) throws -> Data {
        try NSKeyedArchiver.archivedData(
            withRootObject: token,
            requiringSecureCoding: true
        )
    }

    static func decodeChangeToken(_ data: Data) -> CKServerChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: CKServerChangeToken.self,
            from: data
        )
    }

    private enum SyncIntegrityError: LocalizedError {
        case invalidLocationRecord
        case invalidChangeToken
        case stalledChangeToken
        case stalledQueryCursor
        case missingCloudKitResult
        case previouslyEstablishedZoneMissing
        case localCacheClearFailed

        var errorDescription: String? {
            switch self {
            case .invalidLocationRecord:
                L10n.text("iCloud 中存在损坏的地点记录，已停止推进同步进度")
            case .invalidChangeToken:
                L10n.text("iCloud 同步进度无效，稍后将安全重试")
            case .stalledChangeToken:
                L10n.text("iCloud 未推进同步进度，稍后将自动重试")
            case .stalledQueryCursor:
                L10n.text("iCloud 未推进同步进度，稍后将自动重试")
            case .missingCloudKitResult:
                L10n.text("iCloud 未返回完整的保存结果，稍后将安全重试")
            case .previouslyEstablishedZoneMissing:
                L10n.text("检测到 iCloud 地点数据已被清除，已停止自动回传本地缓存")
            case .localCacheClearFailed:
                L10n.text("无法清除本机缓存，未能重新启用 iCloud 同步")
            }
        }
    }

    private func fetchAllPoints(
        from database: any CloudSyncBackend,
        accountScope: String,
        inZoneWith zoneID: CKRecordZone.ID? = nil
    ) async throws -> [LocationPoint] {
        enterSyncPhase(
            zoneID == nil ? .readingLegacyLocations : .readingExistingCloudLocations
        )
        let zoneKey = Self.remoteQueryKey(for: zoneID)
        let replicaGenerationData = try remoteQueryReplicaGenerationData(
            accountScope: accountScope
        )
        let query: RemoteQueryAccumulator
        if let pending = pendingRemoteQueries[zoneKey],
           pending.belongsTo(
            zoneKey: zoneKey,
            accountScope: accountScope,
            cloudEnvironment: Self.cloudEnvironment,
            storageMode: settings.locationStorageMode,
            accountChangeGeneration: accountChangeGeneration,
            replicaGenerationData: replicaGenerationData
           ) {
            query = pending
            logger.info(
                "Resuming CloudKit point query after \(query.pageCount, privacy: .public) pages; v2 zone: \(zoneID != nil, privacy: .public)"
            )
        } else {
            // A complete default-zone snapshot remains useful while a slow
            // v2 query is in progress. Only a changed identity invalidates
            // both zones; replacing this zone leaves the other untouched.
            if pendingRemoteQueries.values.contains(where: {
                $0.accountScope != accountScope
                    || $0.cloudEnvironment != Self.cloudEnvironment
                    || $0.storageMode != settings.locationStorageMode
                    || $0.accountChangeGeneration != accountChangeGeneration
                    || $0.replicaGenerationData != replicaGenerationData
            }) {
                discardPendingRemoteQueries()
            } else {
                pendingRemoteQueries[zoneKey]?.discardInFlightPage()
                pendingRemoteQueries.removeValue(forKey: zoneKey)
            }
            query = RemoteQueryAccumulator(
                zoneKey: zoneKey,
                accountScope: accountScope,
                cloudEnvironment: Self.cloudEnvironment,
                storageMode: settings.locationStorageMode,
                accountChangeGeneration: accountChangeGeneration,
                boundAccountScopeAtStart: store.activeCloudAccountScope,
                replicaGenerationData: replicaGenerationData
            )
            pendingRemoteQueries[zoneKey] = query
        }

        while !query.isComplete {
            try Task.checkCancellation()
            try validateRemoteQuery(query)
            let cursorData = query.nextCursorData
            let flight: RemoteQueryFlight
            if let existing = query.inFlightPage,
               existing.startingCursorData == cursorData {
                flight = existing
            } else {
                query.discardInFlightPage()
                if let retryDate = operationArbiter.serverRetryNotBefore(
                    for: accountScope
                ) {
                    throw NSError(
                        domain: CKErrorDomain,
                        code: CKError.serviceUnavailable.rawValue,
                        userInfo: [
                            CKErrorRetryAfterKey:
                                max(0, retryDate.timeIntervalSinceNow)
                        ]
                    )
                }
                flight = RemoteQueryFlight(
                    backend: database,
                    zoneID: zoneID,
                    startingCursorData: cursorData,
                    limit: 200,
                    onCompletion: { [weak self, weak query] flight, result in
                        guard let self, let query else { return }
                        self.remoteQueryFlightDidComplete(
                            flight,
                            result: result,
                            query: query
                        )
                    }
                )
                query.inFlightPage = flight
            }
            let page = try await waitForRetainedRemoteQueryFlight(flight)
            if let cursorData, page.cursorData == cursorData {
                discardPendingRemoteQueries()
                throw SyncIntegrityError.stalledQueryCursor
            }
            let pagePoints: [LocationPoint]
            do {
                pagePoints = try decodeStrictly(page.matchResults)
            } catch {
                query.discardInFlightPage()
                throw error
            }
            try Task.checkCancellation()
            try validateRemoteQuery(query)
            query.append(pagePoints, nextCursorData: page.cursorData)
            if query.pageCount == 1 || query.pageCount.isMultiple(of: 20) {
                logger.info(
                    "CloudKit point query received \(query.pageCount, privacy: .public) pages; v2 zone: \(zoneID != nil, privacy: .public), points: \(query.points.count, privacy: .public)"
                )
            }
        }
        try Task.checkCancellation()
        try validateRemoteQuery(query)
        return query.points
    }

    private func decodeStrictly(
        _ results: [(CKRecord.ID, Result<CKRecord, Error>)]
    ) throws -> [LocationPoint] {
        let orderedResults = results.sorted {
            Self.cloudRecordIDIsOrderedBefore($0.0, $1.0)
        }
        if let failure = Self.preferredCloudFailure(
            in: orderedResults.map(\.1)
        ) {
            logger.error(
                "CloudKit location page contained a failed item: \(String(describing: failure), privacy: .private)"
            )
            throw failure
        }
        let summary = Self.decodingSummary(for: orderedResults)
        if summary.invalidRecordCount > 0 || summary.failedRecordCount > 0 {
            logger.error(
                "Rejected incomplete CloudKit location page: invalid=\(summary.invalidRecordCount, privacy: .public), failed=\(summary.failedRecordCount, privacy: .public)"
            )
            throw SyncIntegrityError.invalidLocationRecord
        }
        return summary.points
    }

    struct RecordDecodingSummary {
        let points: [LocationPoint]
        let invalidRecordCount: Int
        let failedRecordCount: Int
    }

    // Old releases require a numeric accuracy. Preserve that wire format
    // while distinguishing an unmeasured value in the existing source field.
    private static let missingAccuracySourcePrefix = LocationCloudSchema.missingAccuracySourcePrefix

    static func decodingSummary(
        for results: [(CKRecord.ID, Result<CKRecord, Error>)]
    ) -> RecordDecodingSummary {
        var output: [LocationPoint] = []
        output.reserveCapacity(results.count)
        var invalidRecordCount = 0
        var failedRecordCount = 0

        for (recordID, result) in results {
            guard case .success(let record) = result else {
                failedRecordCount += 1
                continue
            }
            if recordID.recordName == legacyMigrationMarkerRecordName
                || recordID.recordName == zoneEstablishedSentinelRecordName {
                continue
            }
            guard let id = UUID(uuidString: record.recordID.recordName),
                  let timestamp = record["timestamp"] as? Date,
                  let latitude = record["latitude"] as? Double,
                  let longitude = record["longitude"] as? Double,
                  let accuracy = record["accuracy"] as? Double else {
                invalidRecordCount += 1
                continue
            }
            let altitude = record["altitude"] as? Double
            let rawSource = record["source"] as? String ?? LocationPoint.Source.cloud.rawValue
            let hasMissingAccuracy = rawSource.hasPrefix(missingAccuracySourcePrefix)
            let source = hasMissingAccuracy
                ? String(rawSource.dropFirst(missingAccuracySourcePrefix.count))
                : rawSource
            guard (record["altitude"] == nil || altitude != nil),
                  !hasMissingAccuracy || (accuracy == 0 && LocationPoint.Source(rawValue: source) != nil) else {
                invalidRecordCount += 1
                continue
            }
            let point = LocationPoint(
                id: id,
                timestamp: timestamp,
                latitude: latitude,
                longitude: longitude,
                altitude: altitude,
                horizontalAccuracy: hasMissingAccuracy ? nil : accuracy,
                source: LocationPoint.Source(rawValue: source) ?? .cloud,
                needsUpload: false
            )
            guard point.hasValidCoordinate,
                  point.altitude.isFinite,
                  point.horizontalAccuracy.isFinite,
                  point.horizontalAccuracy >= 0 else {
                invalidRecordCount += 1
                continue
            }
            output.append(point)
        }
        return RecordDecodingSummary(
            points: output,
            invalidRecordCount: invalidRecordCount,
            failedRecordCount: failedRecordCount
        )
    }

    static func makeRecord(
        _ point: LocationPoint,
        zoneID: CKRecordZone.ID,
        existingRecord: CKRecord? = nil
    ) -> CKRecord {
        LocationCloudSchema.makeRecord(point, zoneID: zoneID, existingRecord: existingRecord)
    }

    static var requiredLocationSubscriptionConfiguration: LocationSubscriptionConfiguration {
        LocationSubscriptionConfiguration(
            isDatabaseSubscription: false,
            recordType: nil,
            sendsContentAvailable: true,
            zoneName: locationZoneName
        )
    }

    static func locationSubscriptionConfiguration(
        for subscription: CKSubscription
    ) -> LocationSubscriptionConfiguration {
        LocationSubscriptionConfiguration(
            isDatabaseSubscription: subscription is CKDatabaseSubscription,
            recordType: (subscription as? CKQuerySubscription)?.recordType,
            sendsContentAvailable: subscription.notificationInfo?
                .shouldSendContentAvailable ?? false,
            zoneName: (subscription as? CKRecordZoneSubscription)?.zoneID.zoneName
        )
    }

    static func locationSubscriptionAction(
        existingConfiguration: LocationSubscriptionConfiguration?
    ) -> LocationSubscriptionAction {
        guard let existingConfiguration else { return .create }
        return existingConfiguration == requiredLocationSubscriptionConfiguration
            ? .keep
            : .replace
    }

    static func makeLocationChangesSubscription() -> CKRecordZoneSubscription {
        let subscription = CKRecordZoneSubscription(
            zoneID: locationZoneID,
            subscriptionID: locationChangesSubscriptionID
        )
        let notificationInfo = CKSubscription.NotificationInfo()
        notificationInfo.shouldSendContentAvailable = true
        subscription.notificationInfo = notificationInfo
        return subscription
    }

    static func remoteNotificationDescriptor(
        from userInfo: [AnyHashable: Any]
    ) -> RemoteNotificationDescriptor {
        guard let notification = CKNotification(
            fromRemoteNotificationDictionary: userInfo
        ) else {
            return RemoteNotificationDescriptor(
                subscriptionID: nil,
                isPrivateDatabaseChange: false
            )
        }
        let zoneNotification = notification as? CKRecordZoneNotification
        return RemoteNotificationDescriptor(
            subscriptionID: notification.subscriptionID,
            isPrivateDatabaseChange: zoneNotification?.databaseScope == .private
        )
    }

    static func shouldHandleRemoteNotification(
        descriptor: RemoteNotificationDescriptor
    ) -> Bool {
        descriptor.subscriptionID == locationChangesSubscriptionID
            && descriptor.isPrivateDatabaseChange
    }

    func handleRemoteNotification(
        userInfo: [AnyHashable: Any]
    ) async -> RemoteNotificationOutcome {
        guard settings.locationStorageMode.usesICloud else {
            return .ignored
        }
        let descriptor = Self.remoteNotificationDescriptor(from: userInfo)
        guard Self.shouldHandleRemoteNotification(descriptor: descriptor) else {
            return .ignored
        }

        let before = store.changeRevision
        guard await refreshNow() else { return .failed }
        let after = store.changeRevision
        return before == after ? .noData : .newData
    }

    private func ensureLocationChangesSubscription(
        in database: any CloudSyncBackend,
        accountScope: String
    ) async throws {
        let existing: LocationSubscriptionConfiguration?
        do {
            existing = try await performCloudRequest(accountScope: accountScope) {
                try await database.subscriptionConfiguration()
            }
        } catch let error as CKError
            where error.code == .unknownItem
                && Self.retryAfterInterval(for: error) == nil {
            existing = nil
        }
        try Task.checkCancellation()

        switch Self.locationSubscriptionAction(existingConfiguration: existing) {
        case .keep:
            return
        case .replace:
            try await performCloudRequest(accountScope: accountScope, isWrite: true) {
                try await database.deleteSubscription()
            }
            try Task.checkCancellation()
        case .create:
            break
        }

        try await performCloudRequest(accountScope: accountScope, isWrite: true) {
            try await database.saveSubscription()
        }
    }

}
