import Foundation

/// The system-task lifetime is independent of whether an awaited framework
/// callback cooperates with Swift task cancellation.
@MainActor
final class BackgroundTaskExpirationLease {
    private(set) var isActive = true
    private(set) var cloudTickets: Set<UInt64> = []
    private var operation: Task<Void, Never>?
    private let complete: (Bool) -> Void

    init(complete: @escaping (Bool) -> Void = { _ in }) {
        self.complete = complete
    }

    func install(_ operation: Task<Void, Never>) {
        guard isActive else {
            operation.cancel()
            return
        }
        self.operation = operation
    }

    func installCloudTicket(_ ticket: UInt64) {
        guard isActive else { return }
        cloudTickets.insert(ticket)
    }

    func run(_ work: () async -> Void) async {
        guard isActive, !Task.isCancelled else {
            finish(success: false)
            return
        }
        defer { finish(success: !Task.isCancelled) }
        await work()
    }

    func finish(success: Bool = true) {
        guard isActive else { return }
        isActive = false
        cloudTickets.removeAll()
        operation = nil
        complete(success)
    }

    @discardableResult
    func expire() -> Bool {
        guard isActive else { return false }
        isActive = false
        operation?.cancel()
        operation = nil
        complete(false)
        return true
    }
}

#if os(iOS)
import BackgroundTasks
import OSLog

@MainActor
final class BackgroundScheduler {
    typealias ExpirationLease = BackgroundTaskExpirationLease

    static let shared = BackgroundScheduler()
    static let identifier = AppIdentity.backgroundRefreshTaskID
    static let launchHandlerQueue = DispatchQueue.main

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? AppIdentity.namespace,
        category: "BackgroundScheduler"
    )

    private var registered = false
    private var submittedEarliestDate: Date?
    private let defaults = UserDefaults.standard
    private let pendingRecoveryDateKey = "nextPendingUploadRecoveryDate"

    private init() {}

    static func pendingUploadRecoveryDate(
        existingDate: Date?,
        hasFreshLocation: Bool,
        cloudRetryDate: Date?,
        now: Date
    ) -> Date {
        var recoveryDate = existingDate
            ?? now.addingTimeInterval(15 * 60)
        if hasFreshLocation {
            recoveryDate = min(
                recoveryDate,
                now.addingTimeInterval(
                    CloudSyncService.freshLocationRetryCooldown
                )
            )
        }
        if let cloudRetryDate {
            // This may be an authoritative server Retry-After. Scheduling an
            // earlier BGTask must never become a way to bypass that date.
            recoveryDate = max(recoveryDate, cloudRetryDate)
        }
        return recoveryDate
    }

    static func shouldDrainPendingUploadInGrantedWindow(
        blocksAutomaticPendingRecovery: Bool,
        nextAutomaticRetryDate: Date?,
        hasPendingUpload: Bool
    ) -> Bool {
        !blocksAutomaticPendingRecovery
            && nextAutomaticRetryDate == nil
            && hasPendingUpload
    }

    static func shouldReplaceSubmittedRequest(
        submittedEarliestDate: Date?,
        candidateDate: Date,
        cloudRetryDate: Date?
    ) -> Bool {
        guard let submittedEarliestDate else { return true }
        if submittedEarliestDate > candidateDate {
            return true
        }

        let cloudRetryControlsCandidate = cloudRetryDate.map {
            abs($0.timeIntervalSince(candidateDate)) < 1
        } ?? false
        return cloudRetryControlsCandidate
            && candidateDate.timeIntervalSince(submittedEarliestDate) > 30
    }

    func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.identifier,
            // `register()` is MainActor-isolated, so its launch handler also
            // carries MainActor isolation. Asking BGTaskScheduler to invoke it
            // on a default background queue trips Swift's runtime isolation
            // check before the closure body starts. The handler only starts an
            // async operation, so keep its system entry point on the main queue.
            using: Self.launchHandlerQueue
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let expirationLease = ExpirationLease { success in
                refreshTask.expirationHandler = nil
                refreshTask.setTaskCompleted(success: success)
            }
            let operation = Task { @MainActor in
                await expirationLease.run {
                    self.submittedEarliestDate = nil
                    // A background launch can occur before StoreKit's ordinary
                    // startup task has restored the lifetime/trial entitlement.
                    // Resolve it before deciding that GPX work is unavailable.
                    await PurchaseManager.shared.refreshEntitlements()
                    await TrackStore.shared.awaitInitialLocalLoadIfNeeded()
                    let cloud = CloudSyncService.shared
                    if !Task.isCancelled,
                       AppSettings.shared.locationStorageMode.usesICloud,
                       TrackStore.shared.activeCloudAccountScope == nil,
                       LocationRecorder.shared.isRecording
                        || AppSettings.shared.automaticGPXExportEnabled
                        || TrackStore.shared.hasPendingUpload {
                        // A cold background launch starts in an unbound staging
                        // replica until CloudKit confirms the current account.
                        // Bind local scoped history first without waiting on
                        // full remote pulls/uploads so local stationary
                        // catch-up and GPX refresh are never starved by slow
                        // network calls or database Retry-After backoffs.
                        if TrackStore.shared.requiresLegacyAccountVerification {
                            _ = await cloud.refreshNow(
                                resumesPausedRetry: false,
                                abortsOnDeferredRetry: true,
                                onCloudTicketEnqueued: {
                                    expirationLease.installCloudTicket($0)
                                }
                            )
                        } else {
                            _ = await cloud.bindLocalAccountHistoryIfNeeded()
                        }
                    }
                    let hasPendingInitialCapture = LocationRecorder.shared.isRecording
                        && LocationRecorder.shared.hasPendingInitialLowPowerCapture
                    if !Task.isCancelled, hasPendingInitialCapture {
                        // Trigger an eligible pending initial anchor capture
                        // immediately instead of letting slow remote iCloud
                        // pulls starve the bounded BGAppRefreshTask window.
                        LocationRecorder.shared.attemptPendingInitialLowPowerCaptureInBackgroundIfNeeded()
                    }
                    let gpxAlreadyDue = DailyGPXExportService.shared.scheduledRefreshPlan(
                        canCaptureLocation: LocalLocationCapture.isSupported
                    ).isDue
                    if !Task.isCancelled,
                       !gpxAlreadyDue,
                       !hasPendingInitialCapture,
                       LocationRecorder.shared.isRecording,
                       AppSettings.shared.locationStorageMode.usesICloud,
                       !AppSettings.shared.locationStorageMode.retainsLocalCopy,
                       !TrackStore.shared.hasCompleteHistoryForGPX,
                       TrackStore.shared.latestPoint(notAfter: Date()) == nil {
                        // iCloud-only mode evicts acknowledged local rows; when
                        // neither local GPX/capture nor initial anchor capture
                        // is pending, pull the remote snapshot so stationary
                        // catch-up can discover its anchor.
                        _ = await cloud.refreshNow(
                            resumesPausedRetry: false,
                            abortsOnDeferredRetry: true,
                            onCloudTicketEnqueued: {
                                expirationLease.installCloudTicket($0)
                            }
                        )
                    }
                    if !Task.isCancelled, LocationRecorder.shared.isRecording {
                        LocationRecorder.shared.backfillPendingStationaryIntervalsIfHistoryReady()
                        LocationRecorder.shared.syncLowPowerDepartureGeofenceIfNeeded()
                    }
                    let gpxWasDue = DailyGPXExportService.shared.scheduledRefreshPlan(
                        canCaptureLocation: LocalLocationCapture.isSupported
                    ).isDue
                    if !Task.isCancelled, gpxWasDue {
                        self.defaults.removeObject(forKey: self.pendingRecoveryDateKey)
                        await cloud.refreshGPXIfDue(
                            captureContext: .background,
                            onCloudTicketEnqueued: {
                                expirationLease.installCloudTicket($0)
                            }
                        )
                        if !Task.isCancelled,
                           Self.shouldDrainPendingUploadInGrantedWindow(
                            blocksAutomaticPendingRecovery:
                                cloud.blocksAutomaticPendingRecovery,
                            nextAutomaticRetryDate:
                                cloud.nextAutomaticRetryDate,
                            hasPendingUpload:
                                TrackStore.shared.hasPendingUpload
                           ) {
                            await cloud.flushPendingChanges(
                                onCloudTicketEnqueued: {
                                    expirationLease.installCloudTicket($0)
                                }
                            )
                        }
                    } else if !Task.isCancelled {
                        let deferredRetryRan = await cloud
                            .retryDeferredDemandsIfDue(
                                onCloudTicketEnqueued: {
                                    expirationLease.installCloudTicket($0)
                                }
                            )
                        if deferredRetryRan {
                            self.defaults.removeObject(
                                forKey: self.pendingRecoveryDateKey
                            )
                        }
                        if !Task.isCancelled,
                           Self.shouldDrainPendingUploadInGrantedWindow(
                            blocksAutomaticPendingRecovery:
                                cloud.blocksAutomaticPendingRecovery,
                            nextAutomaticRetryDate:
                                cloud.nextAutomaticRetryDate,
                            hasPendingUpload:
                                TrackStore.shared.hasPendingUpload
                           ) {
                            self.defaults.removeObject(
                                forKey: self.pendingRecoveryDateKey
                            )
                            await cloud.flushPendingChanges(
                                onCloudTicketEnqueued: {
                                    expirationLease.installCloudTicket($0)
                                }
                            )
                        }
                    }
                    if !Task.isCancelled {
                        self.scheduleNext()
                    }
                }
            }
            expirationLease.install(operation)
            refreshTask.expirationHandler = Self.makeExpirationHandler(
                for: expirationLease
            )
        }
    }

    /// iOS can invoke an expiration handler on an unspecified queue. Form it
    /// outside MainActor so the system callback has no inherited executor
    /// precondition; app state is reached only through the explicit hop below.
    nonisolated static func makeExpirationHandler(
        for lease: ExpirationLease
    ) -> @Sendable () -> Void {
        {
            Task { @MainActor in
                // Cancellation happens only inside this lease. If the original
                // BGTask already finished, a delayed expiration callback is a
                // no-op and cannot cancel a newer foreground/background worker.
                let cloudTickets = lease.cloudTickets
                guard lease.expire() else { return }
                CloudSyncService.shared
                    .cancelActiveSyncForBackgroundExpiration(
                        serving: cloudTickets
                    )
                // The consumed BGTask request must always be replaced. This is
                // required even when Cloud already finished and expiration
                // only cancelled an in-flight GPX file operation.
                BackgroundScheduler.shared.scheduleNext()
            }
        }
    }

    func scheduleNext() {
        var candidateDates: [Date] = []
        let cloud = CloudSyncService.shared
        let cloudRetryDate = cloud.nextAutomaticRetryDate
        if TrackStore.shared.hasPendingUpload,
           !cloud.blocksAutomaticPendingRecovery {
            // This is an internal recovery cadence, not a user-facing sync
            // interval. iOS may run the request later than this date.
            let recoveryDate = Self.pendingUploadRecoveryDate(
                existingDate: defaults.object(
                    forKey: pendingRecoveryDateKey
                ) as? Date,
                hasFreshLocation: cloud.hasFreshLocationAwaitingUpload,
                cloudRetryDate: cloudRetryDate,
                now: Date()
            )
            defaults.set(recoveryDate, forKey: pendingRecoveryDateKey)
            candidateDates.append(recoveryDate)
        } else {
            defaults.removeObject(forKey: pendingRecoveryDateKey)
        }
        if let cloudRetryDate {
            candidateDates.append(cloudRetryDate)
        }
        if let dailyDate = DailyGPXExportService.shared.nextScheduledExportDate {
            candidateDates.append(dailyDate)
        } else if (!PurchaseManager.shared.isAccessResolved
                   && (AppSettings.shared.automaticGPXExportEnabled
                       || LocationRecorder.persistedRecordingEnabled))
               || (LocationRecorder.shared.isRecording
                   && (!TrackStore.shared.hasCompleteHistoryForGPX
                       || LocationRecorder.shared.hasPendingInitialLowPowerCapture)) {
            // A cold launch can occur before StoreKit resolves, local SQLite
            // finishes loading, or iCloud-only history restores its remote
            // anchor. Keep one bounded recovery task instead of cancelling
            // background catch-up prematurely.
            let recoverySeconds = min(
                max(AppSettings.shared.lowPowerStationaryUpdateIntervalSeconds, 60),
                15 * 60
            )
            candidateDates.append(Date(timeIntervalSinceNow: TimeInterval(recoverySeconds)))
        }
        guard let earliestDate = candidateDates.min() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            submittedEarliestDate = nil
            return
        }

        if !Self.shouldReplaceSubmittedRequest(
            submittedEarliestDate: submittedEarliestDate,
            candidateDate: earliestDate,
            cloudRetryDate: cloudRetryDate
        ) {
            return
        }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
        // The system request is gone before the replacement is submitted.
        // Drop the in-memory mirror at the same boundary so a submit failure
        // cannot make a later pass believe the cancelled request still exists.
        submittedEarliestDate = nil
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        // This is the earliest acceptable run date, not a deadline. iOS may
        // launch later; foreground activation always performs the overdue work.
        request.earliestBeginDate = earliestDate
        do {
            try BGTaskScheduler.shared.submit(request)
            submittedEarliestDate = earliestDate
        } catch {
            logger.error("Unable to schedule background refresh: \(error.localizedDescription, privacy: .public)")
        }
    }
}
#endif
