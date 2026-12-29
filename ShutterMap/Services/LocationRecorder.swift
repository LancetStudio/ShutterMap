import Foundation

struct LowPowerRecordingActivationTransition: Equatable {
    let isRecording: Bool
    let monitoring: LowPowerMonitoringActivationPolicy.State

    static func state(
        isEnabled: Bool,
        currentStart: Date?,
        isPending: Bool,
        authorization: GPXLocationAuthorization,
        availability: BackgroundLocationAvailability,
        now: Date
    ) -> Self {
        let isRecording = isEnabled
            && AllDayLowPowerRecordingPolicy.canRunInBackground(
                with: authorization,
                availability: availability
            )
        // An enabled switch awaiting usable background access starts a new
        // stationary interval only when that access returns.
        let monitoring = LowPowerMonitoringActivationPolicy.state(
            currentStart: currentStart,
            isPending: isEnabled && (isPending || !isRecording),
            isRecording: isRecording,
            now: now
        )
        return .init(isRecording: isRecording, monitoring: monitoring)
    }
}

/// A continuous session keeps its original start while duration edits adjust
/// only its deadline. The first stored observation must be fresh for this
/// session, even when Core Location initially delivers a cached location.
struct ContinuousRecordingCaptureState: Equatable, Sendable {
    private(set) var startedAt: Date?
    private(set) var hasPersistedInitialObservation = false

    static func permits(duration: TimeInterval) -> Bool {
        LocationRecordingDurationPolicy.permits(duration: duration)
    }

    var standardUpdateDistanceFilterMeters: Double? {
        hasPersistedInitialObservation
            ? PreciseLocationCaptureState.continuousRecordingDistanceFilterMeters : nil
    }

    mutating func begin(at now: Date, duration: TimeInterval) -> Date? {
        guard startedAt == nil, now.timeIntervalSince1970.isFinite,
              Self.permits(duration: duration) else { return nil }
        startedAt = now
        hasPersistedInitialObservation = false
        return now.addingTimeInterval(duration)
    }

    mutating func restore(startedAt persistedStart: Date?, at now: Date) {
        if let persistedStart, persistedStart.timeIntervalSince1970.isFinite,
           persistedStart <= now {
            startedAt = persistedStart
        } else {
            startedAt = now
        }
        hasPersistedInitialObservation = false
    }

    func endDate(for duration: TimeInterval) -> Date? {
        guard let startedAt, Self.permits(duration: duration) else { return nil }
        return startedAt.addingTimeInterval(duration)
    }

    @discardableResult
    mutating func didPersist(_ points: [LocationPoint], at now: Date) -> Bool {
        guard !hasPersistedInitialObservation, let startedAt,
              LocationUpdateBatch.persistedPreciseOneShotSucceeded(
                persistedPoints: points, requestedAt: startedAt, responseAt: now
              ) else { return false }
        hasPersistedInitialObservation = true
        return true
    }

    mutating func cancel() {
        startedAt = nil
        hasPersistedInitialObservation = false
    }
}

#if os(iOS)
@preconcurrency import CoreLocation
import UIKit

/// Cancellation may arrive off the main actor before its cleanup task runs.
private final class LocationRequestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Retains only categories for one explicit request, never coordinates or a
/// location history. Failed captures can report what actually arrived instead
/// of presenting every failure as an absence of GPS data.
private struct OneShotLocationObservations {
    var callbackCount = 0
    var sampleCount = 0
    var oldSampleCount = 0
    var futureSampleCount = 0
    var invalidSampleCount = 0
    var bestFreshAccuracy: Double?
    var latestFreshTimestamp: Date?
    var isPaused = false

    mutating func observe(_ samples: [LocationUpdateSample], requestedAt: Date, responseAt: Date) {
        callbackCount += 1
        sampleCount += samples.count
        for sample in samples {
            guard sample.timestamp.timeIntervalSince1970.isFinite else {
                invalidSampleCount += 1
                continue
            }
            if sample.timestamp > responseAt.addingTimeInterval(
                LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
            ) {
                futureSampleCount += 1
                continue
            }
            guard LocationUpdateBatch.acceptsPreciseTimestamp(
                sample.timestamp, requestedAt: requestedAt, responseAt: responseAt
            ) else {
                oldSampleCount += 1
                continue
            }
            guard sample.latitude.isFinite, sample.longitude.isFinite,
                  (-90...90).contains(sample.latitude), (-180...180).contains(sample.longitude),
                  sample.altitude.isFinite, sample.horizontalAccuracy.isFinite,
                  sample.horizontalAccuracy >= 0 else {
                invalidSampleCount += 1
                continue
            }
            bestFreshAccuracy = min(bestFreshAccuracy ?? sample.horizontalAccuracy, sample.horizontalAccuracy)
            latestFreshTimestamp = max(latestFreshTimestamp ?? sample.timestamp, sample.timestamp)
        }
    }

    func timeoutMessage(at now: Date) -> String {
        if let bestFreshAccuracy,
           bestFreshAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
           let latestFreshTimestamp,
           now.timeIntervalSince(latestFreshTimestamp) > LocationCaptureAccuracyPolicy.maximumCurrentObservationAge {
            return L10n.text("定位超时：系统仅返回了较早的位置，请重试。")
        }
        if let bestFreshAccuracy {
            return bestFreshAccuracy > LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters
                ? L10n.text("定位超时：系统返回的新位置精度不足，请重试。")
                : L10n.text("定位超时：已收到新位置，但未能确认保存，请重试。")
        }
        if isPaused { return L10n.text("定位超时：系统暂停了定位更新，请重试。") }
        if callbackCount == 0 { return L10n.text("定位超时：未收到系统定位回调，请重试。") }
        if sampleCount == 0 { return L10n.text("定位超时：系统未返回位置数据，请重试。") }
        if futureSampleCount > 0 { return L10n.text("定位超时：系统返回的位置时间异常，请重试。") }
        if invalidSampleCount > 0 { return L10n.text("定位超时：系统返回的位置数据无效，请重试。") }
        if oldSampleCount > 0 { return L10n.text("定位超时：系统仅返回了较早的位置，请重试。") }
        return L10n.text("定位超时，未取得可用的新位置，请重试。")
    }
}

@MainActor
private struct LocationRecorderRuntime {
    let supportsLocationCapture: Bool
    var defaults: UserDefaults = .standard
    var hasFullAccess: () -> Bool = { PurchaseManager.shared.hasFullAccess }
    var isForeground: () -> Bool = { UIApplication.shared.applicationState == .active }
    var now: () -> Date = { Date() }
    var automaticGPXEnabled: () -> Bool = { AppSettings.shared.automaticGPXExportEnabled }
    var stationaryIntervalSeconds: () -> Int = { AppSettings.shared.lowPowerStationaryUpdateIntervalSeconds }
    var backgroundRefreshStatus: () -> UIBackgroundRefreshStatus = {
        UIApplication.shared.backgroundRefreshStatus
    }
    var isLowPowerModeEnabled: () -> Bool = {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    var regionMonitoringAvailable: () -> Bool = {
        CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self)
    }
    var scheduleBackgroundWork: () -> Void = { BackgroundScheduler.shared.scheduleNext() }
    var exportStoppedRecording: () -> Void = {
        _ = DailyGPXExportService.shared.scheduleImmediateMutationExport(
            requiringAutomaticSchedule: false, ignoringRetryAfter: true
        )
    }
    var scheduledRefreshInProgress: () -> Bool = {
        CloudSyncService.shared.scheduledGPXRefreshIsInProgress
    }
    var observeMutations: (([LocationPoint], [LocationPoint], Bool, Bool) -> Void)?
    var resumeDeferredPublication: (_ requiringAutomaticSchedule: Bool) -> Void = { requiringAutomaticSchedule in
        _ = DailyGPXExportService.shared.scheduleImmediateMutationExport(
            requiringAutomaticSchedule: requiringAutomaticSchedule
        )
        CloudSyncService.shared.requestLifecycleRefresh()
        BackgroundScheduler.shared.scheduleNext()
    }
    var beginBackgroundTask: @MainActor (@escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { expirationHandler in
        UIApplication.shared.beginBackgroundTask(
            withName: "ShutterMapLocationCapture",
            expirationHandler: expirationHandler
        )
    }
    var endBackgroundTask: @MainActor (UIBackgroundTaskIdentifier) -> Void = { identifier in
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

@MainActor
final class LocationRecorder: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = LocationRecorder()

    static var persistedRecordingEnabled: Bool {
        LocalLocationCapture.isSupported && UserDefaults.standard.bool(forKey: Key.enabled)
    }

    private enum PurchaseAccess: Equatable {
        case unresolved
        case allowed
        case denied
    }

    private enum Key {
        static let enabled = "locationRecordingEnabled"
        static let enabledAt = "locationRecordingEnabledAt"
        static let activationPending = "locationRecordingActivationPending"
        static let initialAnchorPending = "locationRecordingInitialAnchorPending"
        static let lastLocalAnchorPointID = "locationRecordingLastLocalAnchorPointID"
        static let lastLocalAnchorDate = "locationRecordingLastLocalAnchorDate"
        static let pendingStationaryBackfillEntries = "locationRecordingPendingStationaryBackfillV1"
        static let timedRecordingEndsAt = "timedLocationRecordingEndsAt"
        static let timedRecordingStartedAt = "timedLocationRecordingStartedAt"
        static let accuracyNoticeState = "locationAccuracyNoticeStateV1"
    }

    static func retireUnsupportedRecording(
        defaults: UserDefaults = .standard,
        manager: CLLocationManager? = nil,
        wasLaunchedForLocationEvent: Bool = false,
        supportsLocationCapture: Bool
    ) {
        guard !supportsLocationCapture else { return }
        // Visits, significant changes and departure regions registered by an
        // earlier version can relaunch the app. Stop those without prompting.
        if wasLaunchedForLocationEvent || defaults.bool(forKey: Key.enabled)
            || defaults.object(forKey: Key.enabledAt) != nil
            || defaults.bool(forKey: Key.activationPending)
            || defaults.bool(forKey: Key.initialAnchorPending) {
            let previousManager = manager ?? CLLocationManager()
            previousManager.stopMonitoringVisits()
            previousManager.stopMonitoringSignificantLocationChanges()
            for region in previousManager.monitoredRegions
            where region.identifier == LowPowerDepartureRegionPolicy.regionIdentifier {
                previousManager.stopMonitoring(for: region)
            }
        }
        for key in [Key.enabled, Key.enabledAt, Key.activationPending,
                    Key.initialAnchorPending, Key.lastLocalAnchorPointID,
                    Key.lastLocalAnchorDate, Key.pendingStationaryBackfillEntries,
                    Key.timedRecordingStartedAt, Key.timedRecordingEndsAt] {
            if defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
        }
    }

    private enum BufferedLocationRelaunchEvent {
        case locations([CLLocation])
        case visit(CLVisit)
        case regionExit(CLCircularRegion?)
    }

    private let suppliedManager: CLLocationManager?
    private let runtime: LocationRecorderRuntime
    private lazy var manager: CLLocationManager = {
        let manager = suppliedManager ?? CLLocationManager()
        manager.delegate = self
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = true
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 250
        // Background delivery is enabled only after authorization and while a
        // capture mode is active. Keeping the manager lazy also prevents an
        // unrelated permission prompt when the user opens another screen.
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        return manager
    }()
    private var scheduledBackgroundManager: CLLocationManager?
    private var scheduledBackgroundSessionIsActive = false
    private var scheduledWakeTask: Task<Void, Never>?
    private var scheduledRefreshTask: Task<Void, Never>?
    private let store: TrackStore
    private var preciseCapture = PreciseLocationCaptureState()
    private var preciseCaptureTimeoutTask: Task<Void, Never>?
    private var preciseCaptureBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var preciseCaptureBackgroundTaskGeneration: UInt64 = 0
    private var preciseCaptureHasLowPowerOwner = false
    private var activePassiveRefinementCoarsePointID: UUID?
    private var pendingInitialLowPowerCapture = false
    private var lastAutomaticForegroundAnchorAttemptAt: Date?
    private var lastLocalAnchorPointID: UUID?
    private var lastLocalAnchorDate: Date?
    private var departureGeofenceNeedsRetry = false
    private var deferredPassiveApproximateObservation: LocationPoint?
    private var standardLocationUpdatesNeedRestart = false
    private var bestPreciseObservation: LocationPoint?
    private var stagedObservations: [LocationPoint] = []
    private var stagedReplayPoints: [LocationPoint] = []
    private var isAdvancingStagedCapture = false
    private var allowsFinalStagedAdmission = false
    private var stagedMinimumElapsed: TimeInterval = 0
    private var finalStagedRequestIDs: Set<UUID> = []
    private var rejectedStagedObservation: LocationPoint?
    private var continuousAccuracyWindowStartedAt: Date?
    private var continuousAccuracyPhaseTask: Task<Void, Never>?
    private var stagedCaptureContext: (mode: LocationStorageMode, scope: String?, generation: UInt64)?

    private var recentContinuousObservation: (
        point: LocationPoint, storageMode: LocationStorageMode, cloudAccountScope: String?
    )?
    private var requestingRefinement: Bool { preciseCapture.isActive }
    private var timedRecordingDistanceFilterMeters: CLLocationDistance {
        requestingRefinement || continuousAccuracyWindowStartedAt != nil ? kCLDistanceFilterNone
            : (timedCapture.standardUpdateDistanceFilterMeters ?? kCLDistanceFilterNone)
    }
    private var hasDeferredGPXMutationForRefinement = false
    private var deferredManualPublicationContext: (storageMode: LocationStorageMode, cloudAccountScope: String?)?
    private var pendingOneShot = false
    private var pendingTimedDuration: TimeInterval?
    private var timedCapture = ContinuousRecordingCaptureState()
    private var timedStopTask: Task<Void, Never>?
    private var oneShotWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var oneShotCompletionHandlers: [UUID: (ManualGPXCaptureResult) -> Void] = [:]
    private var oneShotRequestedAt: [UUID: Date] = [:]
    private var oneShotPurposes: [UUID: LocationCapturePurpose] = [:]
    private var oneShotTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var oneShotTimeoutDurations: [UUID: TimeInterval] = [:]
    private var oneShotDeadlines: [UUID: Date] = [:]
    private var oneShotBestObservations: [UUID: LocationPoint] = [:]
    private var oneShotCancellations: [UUID: LocationRequestCancellation] = [:]
    private var oneShotObservations: [UUID: OneShotLocationObservations] = [:]
    private var automaticGPXAuthorizationPreparationRequested = false
    private var didRequestAutomaticGPXWhenInUse = false
    private var didRequestAutomaticGPXAlways = false
    private var purchaseAccess: PurchaseAccess = .unresolved
    private var backgroundRefreshObserver: NSObjectProtocol?
    private var powerStateObserver: NSObjectProtocol?
    private var isPreparedForLocationRelaunch = false
    private var bufferedLocationRelaunchEvent: BufferedLocationRelaunchEvent?
    private var lowPowerMonitoringEnabledAt: Date?
    private var lowPowerActivationIsPending: Bool

    private static let automaticGPXForegroundFallbackMessage =
        L10n.text("后台定时定位需要将定位权限设为“始终允许”；当前仍会在打开 App 时补采。")
    private static let automaticGPXSettingsMessage =
        L10n.text("请在系统设置中允许位置访问；选择“始终允许”可后台定时定位，选择“使用 App 期间”仍可在打开 App 时补采。")
    private static let backgroundLocationUnavailableMessage =
        L10n.text("后台位置当前不可用。请关闭低电量模式，并在系统设置中开启后台 App 刷新。")
    private static let preciseLocationRequiredMessage =
        L10n.text("当前仅允许近似位置。请在系统设置中为 ShutterMap 开启“精确位置”，以记录准确地点。")
    private static let lowPowerAlwaysAuthorizationMessage =
        L10n.text("全天候低功耗需要将定位权限设为“始终允许”。请在系统设置中为 ShutterMap 选择“始终”。")
    private static let lowPowerBackgroundRefreshDisabledNoticeMessage =
        L10n.text("后台 App 刷新已关闭或受限：App 被系统回收后可能无法在后台自动唤醒记录，建议在系统设置中开启后台 App 刷新。")
    private static let lowPowerModeBackgroundRefreshNoticeMessage =
        L10n.text("已开启低电量模式：系统可能会延迟或暂停后台刷新与静止定时补记，待退出低电量模式或打开 App 后会尝试补记符合条件的静止时点。")

    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    @Published private(set) var accuracyAuthorization: CLAccuracyAuthorization
    @Published private(set) var isLowPowerRecordingEnabled: Bool
    @Published private(set) var isRecording: Bool
    @Published private(set) var timedRecordingEndsAt: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var lastManualCapturePoint: LocationPoint?
    @Published private(set) var approximateLocationNotice: LocationPoint?
    @Published private(set) var approximateLocationNoticeIsSaved = false
    @Published private(set) var approximateLocationNoticeGeneration = UUID()
    @Published private(set) var approximateLocationNoticeResetGeneration = UUID()
    @Published private(set) var backgroundLocationAvailability: BackgroundLocationAvailability
    @Published private(set) var isLowPowerModeEnabled = false
    private struct AccuracyNoticeState: Codable {
        var generation = UUID()
        var resetGeneration: UUID? = UUID()
        var resetAt: Date?
        var episodeStartedAt: Date?
        var acknowledged = false
        var latestObservationTimestamp: Date?
        var latestObservationAccuracy: Double?
        var recoveryCandidateTimestamp: Date?
    }
    private var accuracyNoticeState = AccuracyNoticeState()

    func acknowledgeApproximateLocationNotice(
        for observation: LocationPoint? = nil,
        generation: UUID? = nil
    ) {
        guard generation.map({ $0 == accuracyNoticeState.generation }) ?? true,
              let observation = observation ?? approximateLocationNotice,
              observation.horizontalAccuracy > LocationPoint.preciseHorizontalAccuracyMeters,
              let episodeStartedAt = accuracyNoticeState.episodeStartedAt,
              observation.timestamp >= episodeStartedAt,
              accuracyNoticeState.resetAt.map({ observation.timestamp > $0 }) ?? true else { return }
        accuracyNoticeState.acknowledged = true
        clearApproximateLocationNotice()
        persistAccuracyNoticeState()
    }

    /// Reset only the local explanation. A fresh real callback after this
    /// boundary can show it again; this action never starts location services.
    func resetApproximateLocationNotice() {
        accuracyNoticeState = AccuracyNoticeState()
        accuracyNoticeState.resetAt = runtime.now()
        let resetGeneration = accuracyNoticeState.resetGeneration ?? UUID()
        accuracyNoticeState.resetGeneration = resetGeneration
        approximateLocationNoticeGeneration = accuracyNoticeState.generation
        approximateLocationNoticeResetGeneration = resetGeneration
        clearApproximateLocationNotice()
        persistAccuracyNoticeState()
    }

    /// Called only after the recorder has accepted a real observation. A
    /// deduplicated callback can explain uncertainty without claiming a write.
    func observeLocationAccuracy(
        _ point: LocationPoint,
        isPersisted: Bool,
        presentsApproximateNotice: Bool = true,
        allowsSessionAge: Bool = false
    ) {
        guard runtime.supportsLocationCapture else { return }
        switch point.source {
        case .stationaryInterval, .importedGPX, .cloud: return
        default: break
        }
        let age = runtime.now().timeIntervalSince(point.timestamp)
        let maximumAge = allowsSessionAge
            ? PreciseLocationCaptureState.maximumDuration + 2
            : LocationCaptureAccuracyPolicy.maximumCurrentObservationAge
        guard point.hasValidCoordinate, point.timestamp.timeIntervalSince1970.isFinite,
              point.horizontalAccuracy.isFinite, point.horizontalAccuracy >= 0,
              age.isFinite,
              (-LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew...maximumAge).contains(age),
              accuracyNoticeState.resetAt.map({ point.timestamp > $0 }) ?? true else { return }

        // Persistence may follow evaluation of the same callback. Upgrade its
        // description without counting it as a second recovery observation.
        if isPersisted, let pending = approximateLocationNotice,
           pending.timestamp == point.timestamp,
           pending.latitude == point.latitude, pending.longitude == point.longitude,
           pending.horizontalAccuracy == point.horizontalAccuracy {
            approximateLocationNoticeIsSaved = true
        }
        let isSurfacingDeferredSameObservation = allowsSessionAge
            && presentsApproximateNotice
            && approximateLocationNotice == nil
            && point.horizontalAccuracy > LocationPoint.preciseHorizontalAccuracyMeters
            && point.timestamp == accuracyNoticeState.latestObservationTimestamp
            && point.horizontalAccuracy == accuracyNoticeState.latestObservationAccuracy
        if !isSurfacingDeferredSameObservation, let latest = accuracyNoticeState.latestObservationTimestamp {
            guard point.timestamp >= latest else { return }
            if point.timestamp == latest,
               point.horizontalAccuracy >= (accuracyNoticeState.latestObservationAccuracy ?? .infinity) {
                return
            }
        }
        accuracyNoticeState.latestObservationTimestamp = point.timestamp
        accuracyNoticeState.latestObservationAccuracy = point.horizontalAccuracy

        if point.horizontalAccuracy > LocationPoint.preciseHorizontalAccuracyMeters {
            accuracyNoticeState.recoveryCandidateTimestamp = nil
            if accuracyNoticeState.episodeStartedAt == nil {
                accuracyNoticeState.episodeStartedAt = point.timestamp
            }
            if presentsApproximateNotice, !hasActiveManualGPXOneShot,
               !accuracyNoticeState.acknowledged {
                approximateLocationNoticeIsSaved = isPersisted
                approximateLocationNotice = point
            }
        } else if accuracyNoticeState.episodeStartedAt != nil || accuracyNoticeState.acknowledged {
            let strongRecovery = point.horizontalAccuracy <= 50
            let candidate = accuracyNoticeState.recoveryCandidateTimestamp
            let separation = candidate.map { point.timestamp.timeIntervalSince($0) }
            let stableRecovery = separation.map { (2...15).contains($0) } ?? false
            if strongRecovery || stableRecovery {
                accuracyNoticeState.generation = UUID()
                accuracyNoticeState.episodeStartedAt = nil
                accuracyNoticeState.acknowledged = false
                accuracyNoticeState.recoveryCandidateTimestamp = nil
                approximateLocationNoticeGeneration = accuracyNoticeState.generation
                clearApproximateLocationNotice()
            } else if candidate == nil || separation.map({ $0 > 15 }) == true {
                accuracyNoticeState.recoveryCandidateTimestamp = point.timestamp
            }
        }
        persistAccuracyNoticeState()
    }

    private func clearApproximateLocationNotice() {
        approximateLocationNotice = nil
        approximateLocationNoticeIsSaved = false
    }

    private func persistAccuracyNoticeState() {
        guard let data = try? JSONEncoder().encode(accuracyNoticeState) else { return }
        runtime.defaults.set(data, forKey: Key.accuracyNoticeState)
    }

    /// The local opt-in boundary for synthetic stationary timestamps. It is
    /// intentionally device-local because the recording switch itself is not
    /// synchronized between devices.
    var lowPowerMonitoringStartDate: Date? {
        lowPowerMonitoringEnabledAt
    }

    var preciseLocationGuidance: String? {
        isAuthorized && accuracyAuthorization == .reducedAccuracy
            ? Self.preciseLocationRequiredMessage : nil
    }

    var lowPowerAlwaysAuthorizationGuidance: String? {
        guard isLowPowerRecordingEnabled else { return nil }
        switch authorizationStatus {
        case .authorizedWhenInUse:
            return Self.lowPowerAlwaysAuthorizationMessage
        case .denied, .restricted:
            return L10n.text("请在系统设置中允许 ShutterMap 始终访问位置。")
        default:
            return nil
        }
    }

    var lowPowerBackgroundRefreshGuidance: String? {
        guard isLowPowerRecordingEnabled, isRecording else { return nil }
        if isLowPowerModeEnabled {
            return Self.lowPowerModeBackgroundRefreshNoticeMessage
        }
        guard !backgroundLocationAvailability.permitsBackgroundExecution else { return nil }
        return Self.lowPowerBackgroundRefreshDisabledNoticeMessage
    }

    private override convenience init() {
        let runtime = LocationRecorderRuntime(supportsLocationCapture: LocalLocationCapture.isSupported)
        self.init(manager: nil, store: .shared, runtime: runtime, observesSystemChanges: true)
    }

    /// Isolated tests still execute the recorder and the supplied manager. Only
    /// external scheduling/cloud notifications are replaced, and the store is real.
    convenience init(
        testing manager: CLLocationManager,
        store: TrackStore,
        defaults: UserDefaults,
        supportsLocationCapture: Bool = true,
        hasFullAccess: @escaping () -> Bool = { true },
        now: @escaping () -> Date = { Date() },
        isForeground: @escaping () -> Bool = { true },
        automaticGPXEnabled: @escaping () -> Bool = { false },
        stationaryIntervalSeconds: @escaping () -> Int = { 3_600 },
        backgroundRefreshStatus: @escaping () -> UIBackgroundRefreshStatus = { .available },
        isLowPowerModeEnabled: @escaping () -> Bool = { false },
        regionMonitoringAvailable: @escaping () -> Bool = { true },
        observeMutations: @escaping ([LocationPoint], [LocationPoint], Bool, Bool) -> Void = { _, _, _, _ in },
        resumeDeferredPublication: @escaping (Bool) -> Void = { _ in },
        beginBackgroundTask: @escaping @MainActor (@escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { _ in .invalid },
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { _ in }
    ) {
        let runtime = LocationRecorderRuntime(
            supportsLocationCapture: supportsLocationCapture,
            defaults: defaults, hasFullAccess: hasFullAccess,
            isForeground: isForeground, now: now,
            automaticGPXEnabled: automaticGPXEnabled, stationaryIntervalSeconds: stationaryIntervalSeconds,
            backgroundRefreshStatus: backgroundRefreshStatus,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            regionMonitoringAvailable: regionMonitoringAvailable,
            scheduleBackgroundWork: {}, exportStoppedRecording: {},
            scheduledRefreshInProgress: { false }, observeMutations: observeMutations,
            resumeDeferredPublication: resumeDeferredPublication,
            beginBackgroundTask: beginBackgroundTask,
            endBackgroundTask: endBackgroundTask
        )
        self.init(manager: manager, store: store, runtime: runtime, observesSystemChanges: false)
    }

    private init(
        manager: CLLocationManager?,
        store: TrackStore,
        runtime: LocationRecorderRuntime,
        observesSystemChanges: Bool
    ) {
        self.suppliedManager = manager
        self.store = store
        self.runtime = runtime
        guard runtime.supportsLocationCapture else {
            Self.retireUnsupportedRecording(
                defaults: runtime.defaults, manager: manager, supportsLocationCapture: runtime.supportsLocationCapture
            )
            authorizationStatus = .notDetermined
            accuracyAuthorization = .fullAccuracy
            backgroundLocationAvailability = .restricted
            isLowPowerRecordingEnabled = false
            isRecording = false
            lowPowerActivationIsPending = false
            timedRecordingEndsAt = nil
            super.init()
            return
        }
        let authorizationManager = manager ?? CLLocationManager()
        authorizationStatus = authorizationManager.authorizationStatus
        accuracyAuthorization = authorizationManager.accuracyAuthorization
        isLowPowerRecordingEnabled = runtime.defaults.bool(forKey: Key.enabled)
        isRecording = false
        timedRecordingEndsAt = nil
        lowPowerMonitoringEnabledAt = runtime.defaults.object(forKey: Key.enabledAt) as? Date
        lowPowerActivationIsPending = runtime.defaults.bool(forKey: Key.activationPending)
        pendingInitialLowPowerCapture = runtime.defaults.bool(forKey: Key.initialAnchorPending)
        lastLocalAnchorPointID = runtime.defaults.string(forKey: Key.lastLocalAnchorPointID)
            .flatMap(UUID.init(uuidString:))
        if let anchorDate = runtime.defaults.object(forKey: Key.lastLocalAnchorDate) as? Date,
           anchorDate.timeIntervalSince1970.isFinite,
           anchorDate <= runtime.now().addingTimeInterval(
                LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
           ) {
            lastLocalAnchorDate = anchorDate
        } else {
            lastLocalAnchorDate = nil
            runtime.defaults.removeObject(forKey: Key.lastLocalAnchorDate)
        }
        // Clean up any legacy UserDefaults backfill queue now that pending
        // backfill windows commit atomically inside SQLite sync_state.
        if runtime.defaults.object(forKey: Key.pendingStationaryBackfillEntries) != nil {
            runtime.defaults.removeObject(forKey: Key.pendingStationaryBackfillEntries)
        }
        backgroundLocationAvailability = Self.backgroundAvailability(
            for: runtime.backgroundRefreshStatus()
        )
        isLowPowerModeEnabled = runtime.isLowPowerModeEnabled()
        if let data = runtime.defaults.data(forKey: Key.accuracyNoticeState),
           var state = try? JSONDecoder().decode(AccuracyNoticeState.self, from: data) {
            let now = runtime.now()
            let timestamps = [state.resetAt, state.episodeStartedAt,
                              state.latestObservationTimestamp, state.recoveryCandidateTimestamp]
            if timestamps.compactMap({ $0 }).contains(where: {
                !$0.timeIntervalSince1970.isFinite || $0 > now
            }) {
                // A clock rollback must not permanently hide future callbacks.
                // Keep the opt-out, but discard time comparisons from the old clock.
                state.resetAt = nil
                state.episodeStartedAt = nil
                state.latestObservationTimestamp = nil
                state.latestObservationAccuracy = nil
                state.recoveryCandidateTimestamp = nil
            }
            accuracyNoticeState = state
        }
        let resetGeneration = accuracyNoticeState.resetGeneration ?? UUID()
        accuracyNoticeState.resetGeneration = resetGeneration
        approximateLocationNoticeGeneration = accuracyNoticeState.generation
        approximateLocationNoticeResetGeneration = resetGeneration
        super.init()
        persistAccuracyNoticeState()
        _ = store.addHistoryReadyObserver { [weak self] mergedPreReadyObservations in
            self?.handleStoreHistoryBecameReady(
                mergedPreReadyObservations: mergedPreReadyObservations
            )
        }
        if observesSystemChanges {
            backgroundRefreshObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.backgroundRefreshStatusDidChangeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.backgroundRefreshStatusDidChange() }
            }
            powerStateObserver = NotificationCenter.default.addObserver(
                forName: .NSProcessInfoPowerStateDidChange,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshBackgroundLocationAvailability() }
            }
        }
    }

    func reconcilePurchaseAccess(hasFullAccess: Bool) {
        guard runtime.supportsLocationCapture else { return }
        if hasFullAccess {
            let wasAllowed = purchaseAccess == .allowed
            purchaseAccess = .allowed
            if !wasAllowed {
                restorePurchasedRecordingState()
            }
            resolveBufferedLocationRelaunchEvent(for: .allowed)
            continueAutomaticGPXAuthorizationPreparation()
        } else {
            purchaseAccess = .denied
            resolveBufferedLocationRelaunchEvent(for: .denied)
            suspendPurchasedRecordingForAccessLoss()
        }
    }

    /// Called synchronously from UIApplication's location launch path. It
    /// installs the delegate and restores the persisted low-power services
    /// while StoreKit is unresolved; no point is persisted yet.
    func prepareForLocationRelaunch(now: Date = Date()) {
        guard runtime.supportsLocationCapture, LocationLaunchPreparationPolicy.shouldPrepareForLocationRelaunch(
            wasLaunchedForLocationEvent: true,
            persistedRecordingEnabled: runtime.defaults.bool(forKey: Key.enabled)
        ) else { return }
        refreshBackgroundLocationAvailability()
        authorizationStatus = manager.authorizationStatus
        guard authorizationStatus == .authorizedAlways else { return }

        ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
        isPreparedForLocationRelaunch = true
        configureLowPowerLocationServices(.backgroundLowPower)
        if CLLocationManager.significantLocationChangeMonitoringAvailable() {
            manager.startMonitoringSignificantLocationChanges()
        }
        manager.startMonitoringVisits()
    }

    /// Scene-based iOS launches may pass nil launchOptions before StoreKit
    /// finishes resolving cached-unavailable access. Install the delegate and
    /// buffer an early passive event until StoreKit resolves without persisting
    /// before entitlement confirmation.
    func prepareForPassiveLaunchBufferingIfUnresolved(
        restartsServices: Bool,
        now: Date = Date()
    ) {
        guard runtime.supportsLocationCapture,
              purchaseAccess == .unresolved,
              runtime.defaults.bool(forKey: Key.enabled) else { return }
        refreshBackgroundLocationAvailability()
        authorizationStatus = manager.authorizationStatus
        guard authorizationStatus == .authorizedAlways else { return }

        ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
        isPreparedForLocationRelaunch = true
        if restartsServices {
            configureLowPowerLocationServices(.backgroundLowPower)
            if CLLocationManager.significantLocationChangeMonitoringAvailable() {
                manager.startMonitoringSignificantLocationChanges()
            }
            manager.startMonitoringVisits()
        }
    }

    func cancelLocationRelaunchPreparation() {
        guard runtime.supportsLocationCapture, purchaseAccess == .unresolved else { return }
        bufferedLocationRelaunchEvent = nil
        isPreparedForLocationRelaunch = false
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        stopLowPowerDepartureGeofence()
        if hasActiveManualGPXOneShot {
            // The expired background gate owns passive preparation, not the
            // explicit foreground request that may have joined meanwhile.
            preciseCaptureHasLowPowerOwner = false
            if requestingRefinement { configureBoundedPreciseLocationServices() }
            return
        }
        endPreciseCaptureBackgroundTaskIfNeeded()
        manager.stopUpdatingLocation()
        configureLowPowerLocationServices(.stopped)
    }

    func automaticGPXSettingDidChange(enabled: Bool) {
        guard runtime.supportsLocationCapture else { return }
        if enabled {
            prepareAutomaticGPXBackgroundAuthorization()
        } else {
            automaticGPXAuthorizationPreparationRequested = false
            didRequestAutomaticGPXWhenInUse = false
            didRequestAutomaticGPXAlways = false
            stopScheduledLocationBackgroundSession()
            // This capture can also belong to a BGTask or another caller,
            // rather than the scheduled manager's own refresh Task. End only
            // its automatic waiters; coalesced manual/continuous/passive owners
            // retain their original stream and acquisition budget.
            completeOneShotRequests(where: { purpose in
                if case .automaticGPXOneShot = purpose { return true }
                return false
            }, succeeded: false)
            clearAutomaticGPXAuthorizationGuidance()
        }
    }

    func scheduledLocationIntervalDidChange() {
        guard scheduledBackgroundSessionIsActive else { return }
        scheduleScheduledLocationWake()
    }

    func applicationDidBecomeActive() {
        guard runtime.supportsLocationCapture else { return }
        refreshCurrentLocationAuthorization()
        // A settings notification can still be queued when the foreground
        // scene resumes. Reconcile its current value before restarting work.
        _ = reconcileBackgroundLocationAvailability()
        let timedRecordingExpired = timedRecordingEndsAt.map {
            $0 <= runtime.now()
        } ?? false
        if timedRecordingExpired {
            // The suspended stop Task may not have received its actor turn.
            // Preserve any one-shot owner through the ordinary stop path.
            stopTimedRecording()
        }
        if accuracyAuthorization == .reducedAccuracy {
            manager.stopUpdatingLocation()
        } else if timedRecordingEndsAt != nil {
            startPreciseLocationServices()
        }
        if runtime.automaticGPXEnabled() {
            prepareAutomaticGPXBackgroundAuthorization()
        }
        // stopTimedRecording already reconciles surviving service owners.
        if !timedRecordingExpired { startServicesIfAuthorized() }
        syncLowPowerDepartureGeofenceIfNeeded()
        triggerPendingInitialLowPowerCaptureIfReady(respectsCooldown: true)
    }

    func applicationDidEnterBackground() {
        guard runtime.supportsLocationCapture else { return }
        if requestingRefinement {
            beginPreciseCaptureBackgroundTaskIfNeeded()
        }
    }

    /// Called by foreground app lifecycle once history is ready so an already-
    /// enabled All-Day Low Power mode (for example after an update, permission
    /// restart, or overnight launch) establishes today's starting anchor and
    /// departure geofence without requiring the user to re-toggle the switch.
    func ensureLowPowerAnchorInForegroundIfNeeded() {
        guard runtime.supportsLocationCapture,
              runtime.isForeground(),
              isLowPowerRecordingEnabled,
              requireActivePurchaseAccess() else { return }
        refreshCurrentLocationAuthorization()
        guard isRecording, authorizationStatus == .authorizedAlways else { return }
        syncLowPowerDepartureGeofenceIfNeeded()
        if pendingInitialLowPowerCapture {
            triggerPendingInitialLowPowerCaptureIfReady(respectsCooldown: true)
            return
        }
        guard accuracyAuthorization == .fullAccuracy,
              timedRecordingEndsAt == nil,
              !requestingRefinement,
              store.hasCompleteHistoryForGPX else { return }
        let now = runtime.now()
        if let localDate = lastLocalAnchorDate,
           Calendar.autoupdatingCurrent.isDate(localDate, inSameDayAs: now),
           let localID = lastLocalAnchorPointID,
           store.point(withID: localID) != nil {
            return
        }
        if let lastAttempt = lastAutomaticForegroundAnchorAttemptAt {
            let elapsed = now.timeIntervalSince(lastAttempt)
            if elapsed >= 0, elapsed < 600 {
                return
            }
        }
        lastAutomaticForegroundAnchorAttemptAt = now
        beginPreciseCapture(isLowPowerEvent: true)
    }

    var hasPendingInitialLowPowerCapture: Bool {
        pendingInitialLowPowerCapture
    }

    /// Called by BGAppRefreshTask when All-Day Low Power is enabled with a
    /// pending initial anchor (for example after an empty iCloud-only snapshot
    /// or prior indoor failure) so stationary users can still capture their
    /// first anchor in background without waiting for a manual foreground open.
    func attemptPendingInitialLowPowerCaptureInBackgroundIfNeeded() {
        triggerPendingInitialLowPowerCaptureIfReady(respectsCooldown: true)
    }

    func syncLowPowerDepartureGeofenceIfNeeded() {
        syncLowPowerDepartureGeofence(using: nil)
    }

    /// Backfills hourly stationary intervals across the SQLite-atomic
    /// unreconciled observation window once full history is available (after
    /// deferred local load, iCloud account bind, or an iCloud-only full
    /// snapshot). Handles arbitrary point counts, mid-gap cloud insertions,
    /// and process termination cleanly without UserDefaults races.
    func backfillPendingStationaryIntervalsIfHistoryReady() {
        guard runtime.supportsLocationCapture,
              purchaseAccess == .allowed,
              runtime.hasFullAccess(),
              isRecording,
              !lowPowerActivationIsPending,
              authorizationStatus == .authorizedAlways,
              store.hasCompleteHistoryForGPX else {
            return
        }
        guard let window = store.pendingStationaryBackfillWindow() else { return }

        let intervalSeconds = runtime.stationaryIntervalSeconds()
        let windowObservations = store.points.filter {
            $0.source != .stationaryInterval
                && $0.timestamp >= window.earliest
                && $0.timestamp <= window.latest
        }

        var allCandidates: [LocationPoint] = []
        var latestCandidate: LocationPoint?
        for observation in windowObservations {
            let storedPredecessor = store.latestPoint(before: observation.timestamp)
            let effectivePredecessor: LocationPoint?
            switch (storedPredecessor, latestCandidate) {
            case let (stored?, generated?) where generated.timestamp < observation.timestamp:
                effectivePredecessor = generated.timestamp > stored.timestamp ? generated : stored
            case let (stored?, _):
                effectivePredecessor = stored
            case let (nil, generated?) where generated.timestamp < observation.timestamp:
                effectivePredecessor = generated
            case (nil, _):
                effectivePredecessor = nil
            }
            guard let effectivePredecessor else { continue }
            let candidates = StationaryCarryForwardPolicy.points(
                from: effectivePredecessor,
                through: observation.timestamp,
                intervalSeconds: intervalSeconds,
                isEnabled: true,
                notBefore: lowPowerMonitoringEnabledAt
            ).filter { $0.timestamp < observation.timestamp }
            if let last = candidates.last {
                allCandidates.append(contentsOf: candidates)
                latestCandidate = last
            }
        }

        guard let committedStationary = store.commitStationaryBackfill(
            allCandidates,
            clearingPendingWindow: true
        ) else {
            return
        }

        if !committedStationary.isEmpty {
            handlePersistedLocationMutations(
                committedStationary,
                exportGPXImmediately: !runtime.scheduledRefreshInProgress(),
                requiringAutomaticGPXSchedule: true
            )
        }
    }

    private func recordLocalDeviceAnchor(_ point: LocationPoint) {
        guard runtime.supportsLocationCapture,
              point.source.isLocalDeviceObservation,
              point.hasValidCoordinate,
              point.canBeWrittenToGPX,
              point.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters else {
            return
        }
        let maxTimestamp = runtime.now().addingTimeInterval(
            LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
        )
        guard point.timestamp <= maxTimestamp else { return }
        if let existingDate = lastLocalAnchorDate, point.timestamp < existingDate {
            return
        }
        lastLocalAnchorPointID = point.id
        lastLocalAnchorDate = point.timestamp
        runtime.defaults.set(point.id.uuidString, forKey: Key.lastLocalAnchorPointID)
        runtime.defaults.set(point.timestamp, forKey: Key.lastLocalAnchorDate)
    }

    private func clearLocalDeviceAnchor() {
        lastLocalAnchorPointID = nil
        lastLocalAnchorDate = nil
        runtime.defaults.removeObject(forKey: Key.lastLocalAnchorPointID)
        runtime.defaults.removeObject(forKey: Key.lastLocalAnchorDate)
    }

    private func localDeviceLastPersistedTimestamp(notAfter now: Date) -> Date? {
        guard now.timeIntervalSince1970.isFinite else { return nil }
        if let localDate = lastLocalAnchorDate, localDate <= now {
            return localDate
        }
        return nil
    }

    private func handleStoreHistoryBecameReady(
        mergedPreReadyObservations: [LocationPoint]
    ) {
        guard runtime.supportsLocationCapture else { return }
        backfillPendingStationaryIntervalsIfHistoryReady()
        syncLowPowerDepartureGeofenceIfNeeded()
    }

    private func setPendingInitialLowPowerCapture(_ pending: Bool) {
        pendingInitialLowPowerCapture = pending
        if pending {
            runtime.defaults.set(true, forKey: Key.initialAnchorPending)
        } else {
            runtime.defaults.removeObject(forKey: Key.initialAnchorPending)
        }
    }

    private func syncLowPowerDepartureGeofence(
        using preferredAnchor: LocationPoint?,
        forceRefresh: Bool = false
    ) {
        guard runtime.supportsLocationCapture,
              isRecording,
              authorizationStatus == .authorizedAlways,
              timedRecordingEndsAt == nil,
              runtime.regionMonitoringAvailable() else { return }
        let now = runtime.now()
        let maxAnchorTimestamp = now.addingTimeInterval(
            LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
        )
        let storedDeviceAnchor = lastLocalAnchorPointID
            .flatMap { store.point(withID: $0) }
            .flatMap { candidate in
                candidate.source.isLocalDeviceObservation
                    && candidate.hasValidCoordinate
                    && candidate.canBeWrittenToGPX
                    && candidate.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters
                    && candidate.timestamp <= maxAnchorTimestamp
                    ? candidate
                    : nil
            }
        let preferredLocalAnchor = preferredAnchor.flatMap { candidate -> LocationPoint? in
            guard candidate.source.isLocalDeviceObservation,
                  candidate.hasValidCoordinate,
                  candidate.canBeWrittenToGPX,
                  candidate.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
                  candidate.timestamp <= maxAnchorTimestamp else {
                return nil
            }
            // Even on a cold launch before SQLite finishes loading, an older
            // retroactive Visit must never pull this iPhone's fence backward.
            if let knownLocalDate = lastLocalAnchorDate,
               candidate.timestamp < knownLocalDate {
                return nil
            }
            return candidate
        }
        let anchor: LocationPoint?
        switch (preferredLocalAnchor, storedDeviceAnchor) {
        case let (preferred?, stored?):
            if preferred.timestamp > stored.timestamp {
                anchor = preferred
            } else if stored.timestamp > preferred.timestamp {
                anchor = stored
            } else {
                anchor = preferred.horizontalAccuracy <= stored.horizontalAccuracy ? preferred : stored
            }
        case let (preferred?, nil):
            anchor = preferred
        case let (nil, stored?):
            anchor = stored
        case (nil, nil):
            anchor = nil
        }
        guard let anchor else { return }
        let existing = manager.monitoredRegions.first {
            $0.identifier == LowPowerDepartureRegionPolicy.regionIdentifier
        } as? CLCircularRegion
        let ignoresExistingHysteresis = forceRefresh || departureGeofenceNeedsRetry
        guard let spec = LowPowerDepartureRegionPolicy.updatedRegion(
            for: anchor,
            existingCenter: ignoresExistingHysteresis ? nil : existing.map { ($0.center.latitude, $0.center.longitude) },
            existingRadius: ignoresExistingHysteresis ? nil : existing?.radius,
            maximumSupportedDistance: manager.maximumRegionMonitoringDistance
        ) else { return }
        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: spec.latitude, longitude: spec.longitude),
            radius: spec.radiusMeters,
            identifier: LowPowerDepartureRegionPolicy.regionIdentifier
        )
        region.notifyOnEntry = false
        region.notifyOnExit = true
        departureGeofenceNeedsRetry = false
        manager.startMonitoring(for: region)
    }

    private func stopLowPowerDepartureGeofence() {
        guard runtime.supportsLocationCapture else { return }
        for region in manager.monitoredRegions
        where region.identifier == LowPowerDepartureRegionPolicy.regionIdentifier {
            manager.stopMonitoring(for: region)
        }
    }

    func prepareAutomaticGPXBackgroundAuthorization() {
        guard runtime.supportsLocationCapture else { return }
        automaticGPXAuthorizationPreparationRequested = true
        continueAutomaticGPXAuthorizationPreparation()
    }

    private func continueAutomaticGPXAuthorizationPreparation() {
        guard automaticGPXAuthorizationPreparationRequested else { return }
        let action = GPXAutomaticAuthorizationPolicy.action(
            automaticGPXEnabled: runtime.automaticGPXEnabled(),
            hasFullAccess: purchaseAccess == .allowed
                && runtime.hasFullAccess(),
            isForeground: runtime.isForeground(),
            authorization: automaticGPXAuthorizationState,
            didRequestWhenInUse: didRequestAutomaticGPXWhenInUse,
            didRequestAlways: didRequestAutomaticGPXAlways
        )
        switch action {
        case .none:
            if authorizationStatus == .authorizedAlways {
                clearAutomaticGPXAuthorizationGuidance()
                startServicesIfAuthorized()
            }
        case .requestWhenInUse:
            didRequestAutomaticGPXWhenInUse = true
            clearAutomaticGPXAuthorizationGuidance()
            manager.requestWhenInUseAuthorization()
        case .requestAlways:
            didRequestAutomaticGPXAlways = true
            lastError = Self.automaticGPXForegroundFallbackMessage
            manager.requestAlwaysAuthorization()
        case .showForegroundFallback:
            lastError = Self.automaticGPXForegroundFallbackMessage
        case .showSettingsGuidance:
            lastError = Self.automaticGPXSettingsMessage
        }
    }

    private var automaticGPXAuthorizationState: GPXAutomaticAuthorizationState {
        switch authorizationStatus {
        case .notDetermined:
            .notDetermined
        case .authorizedWhenInUse:
            .whenInUse
        case .authorizedAlways:
            .always
        case .denied, .restricted:
            .deniedOrRestricted
        @unknown default:
            .deniedOrRestricted
        }
    }

    private func clearAutomaticGPXAuthorizationGuidance() {
        guard lastError == Self.automaticGPXForegroundFallbackMessage
                || lastError == Self.automaticGPXSettingsMessage else { return }
        lastError = nil
    }

    static func backgroundAvailability(
        for status: UIBackgroundRefreshStatus
    ) -> BackgroundLocationAvailability {
        switch status {
        case .available: .available
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }

    private func refreshBackgroundLocationAvailability() {
        backgroundLocationAvailability = Self.backgroundAvailability(
            for: runtime.backgroundRefreshStatus()
        )
        isLowPowerModeEnabled = runtime.isLowPowerModeEnabled()
    }

    private func backgroundRefreshStatusDidChange() {
        if reconcileBackgroundLocationAvailability() {
            startServicesIfAuthorized()
            runtime.scheduleBackgroundWork()
        } else if !backgroundLocationAvailability.permitsBackgroundExecution {
            runtime.scheduleBackgroundWork()
        }
    }

    /// Updates state and stops unavailable passive services without starting
    /// another manager. Notification and foreground callers own their resume.
    @discardableResult
    private func reconcileBackgroundLocationAvailability() -> Bool {
        refreshBackgroundLocationAvailability()
        guard backgroundLocationAvailability.permitsBackgroundExecution else {
            // Significant-change and visit monitors rely on Always location
            // authorization rather than Background App Refresh, so keep them
            // active; only the scheduled maintenance session stops.
            stopScheduledLocationBackgroundSession()
            if runtime.automaticGPXEnabled() {
                lastError = Self.backgroundLocationUnavailableMessage
            } else if lastError == Self.backgroundLocationUnavailableMessage {
                lastError = nil
            }
            if purchaseAccess == .allowed, runtime.hasFullAccess() {
                reconcileLowPowerRecordingActivation()
            }
            return false
        }

        if lastError == Self.backgroundLocationUnavailableMessage {
            lastError = nil
        }
        guard purchaseAccess == .allowed,
              runtime.hasFullAccess() else { return false }
        reconcileLowPowerRecordingActivation()
        return true
    }

    private func ensureLowPowerMonitoringEnabledAt(
        now: Date,
        isNewUserOptIn: Bool
    ) {
        if PassiveLocationSamplePolicy.nonfutureTimestamp(
            lowPowerMonitoringEnabledAt, relativeTo: now
        ) != nil { return }
        let resolved = LowPowerMonitoringStartPolicy.resolvedStart(
            persistedStart: lowPowerMonitoringEnabledAt,
            isNewUserOptIn: isNewUserOptIn,
            now: now,
            lastPersistedAt: store.latestObservedPoint(notAfter: now)?.timestamp
        )
        lowPowerMonitoringEnabledAt = resolved
        runtime.defaults.set(resolved, forKey: Key.enabledAt)
    }

    private func markLowPowerActivationPending() {
        guard isLowPowerRecordingEnabled else { return }
        lowPowerActivationIsPending = true
        runtime.defaults.set(true, forKey: Key.activationPending)
    }

    /// A stationary interval may begin only after the low-power service is
    /// actually usable. This prevents an opt-in awaiting Always permission or
    /// Background App Refresh from manufacturing points for that waiting time.
    private func reconcileLowPowerRecordingActivation(now: Date? = nil) {
        let transition = LowPowerRecordingActivationTransition.state(
            isEnabled: isLowPowerRecordingEnabled,
            currentStart: lowPowerMonitoringEnabledAt,
            isPending: lowPowerActivationIsPending,
            authorization: gpxLocationAuthorization,
            availability: backgroundLocationAvailability,
            now: now ?? runtime.now()
        )
        isRecording = transition.isRecording
        let state = transition.monitoring
        guard state.start != lowPowerMonitoringEnabledAt
                || state.isPending != lowPowerActivationIsPending else {
            return
        }
        lowPowerMonitoringEnabledAt = state.start
        if let start = state.start {
            runtime.defaults.set(start, forKey: Key.enabledAt)
        } else {
            runtime.defaults.removeObject(forKey: Key.enabledAt)
        }
        lowPowerActivationIsPending = state.isPending
        if state.isPending {
            runtime.defaults.set(true, forKey: Key.activationPending)
        } else {
            runtime.defaults.removeObject(forKey: Key.activationPending)
        }
    }

    private var relaunchEntitlementState: LocationRelaunchEntitlementState {
        switch purchaseAccess {
        case .unresolved: .unresolved
        case .allowed: .allowed
        case .denied: .denied
        }
    }

    private func locationRelaunchEventDisposition() -> LocationRelaunchEventDisposition {
        LocationRelaunchEventPolicy.disposition(
            isPreparedForLocationRelaunch: isPreparedForLocationRelaunch,
            entitlement: relaunchEntitlementState,
            alreadyBufferedFirstEvent: bufferedLocationRelaunchEvent != nil
        )
    }

    private func resolveBufferedLocationRelaunchEvent(
        for entitlement: LocationRelaunchEntitlementState
    ) {
        let resolution = LocationRelaunchEventPolicy.bufferedEventResolution(
            for: entitlement
        )
        switch resolution {
        case .keep:
            return
        case .discard:
            bufferedLocationRelaunchEvent = nil
            isPreparedForLocationRelaunch = false
        case .drain:
            let event = bufferedLocationRelaunchEvent
            bufferedLocationRelaunchEvent = nil
            isPreparedForLocationRelaunch = false
            switch event {
            case .locations(let locations):
                processLocationUpdates(locations)
            case .visit(let visit):
                processVisit(visit)
            case .regionExit(let exitedRegion):
                processDepartureRegionExit(exitedRegion: exitedRegion)
            case nil:
                break
            }
        }
    }

    func setRecordingEnabled(_ enabled: Bool) {
        guard runtime.supportsLocationCapture else { return }
        if !enabled {
            let stationaryCloseError = closeStationaryIntervalsBeforeUserStop() ? nil : lastError
            persistLowPowerRecordingPreference(after: .userSelected(false))
            lowPowerMonitoringEnabledAt = nil
            runtime.defaults.removeObject(forKey: Key.enabledAt)
            lowPowerActivationIsPending = false
            runtime.defaults.removeObject(forKey: Key.activationPending)
            isRecording = false
            setPendingInitialLowPowerCapture(false)
            store.clearPendingStationaryBackfillWindow()
            clearLocalDeviceAnchor()
            departureGeofenceNeedsRetry = false
            deferredPassiveApproximateObservation = nil
            lastError = stationaryCloseError
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            stopLowPowerDepartureGeofence()
            preciseCaptureHasLowPowerOwner = false
            if oneShotWaiters.isEmpty {
                pendingOneShot = false
                finishPreciseCapture()
            } else if requestingRefinement {
                configureBoundedPreciseLocationServices()
            }
            if let stationaryCloseError { lastError = stationaryCloseError }
            return
        }

        guard requireActivePurchaseAccess() else {
            lastError = L10n.text("请先解锁完整功能。")
            return
        }

        refreshCurrentLocationAuthorization()
        let isNewUserOptIn = !isLowPowerRecordingEnabled
        persistLowPowerRecordingPreference(after: .userSelected(true))
        if isNewUserOptIn {
            store.clearPendingStationaryBackfillWindow()
            markLowPowerActivationPending()
        }
        ensureLowPowerMonitoringEnabledAt(
            now: runtime.now(),
            isNewUserOptIn: isNewUserOptIn
        )
        refreshBackgroundLocationAvailability()

        if authorizationStatus == .denied || authorizationStatus == .restricted {
            isRecording = false
            markLowPowerActivationPending()
            lastError = L10n.text("请在系统设置中允许 ShutterMap 始终访问位置。")
            runtime.scheduleBackgroundWork()
            return
        }

        reconcileLowPowerRecordingActivation()
        lastError = (runtime.automaticGPXEnabled() && !backgroundLocationAvailability.permitsBackgroundExecution)
            ? Self.backgroundLocationUnavailableMessage
            : nil
        if authorizationStatus == .notDetermined {
            manager.requestAlwaysAuthorization()
        } else if authorizationStatus == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
        startServicesIfAuthorized()
    }

    /// Captures one bounded initial location when the user explicitly turns on
    /// All-Day Low Power so today's starting point and stationary carry-forward
    /// anchor are established without waiting for a cell-tower handoff or visit.
    func requestInitialLowPowerLocationIfNeeded() {
        guard runtime.supportsLocationCapture,
              isLowPowerRecordingEnabled,
              requireActivePurchaseAccess() else { return }
        refreshCurrentLocationAuthorization()
        let shouldKeepPending = isLowPowerRecordingEnabled
            && authorizationStatus != .denied
            && authorizationStatus != .restricted
        setPendingInitialLowPowerCapture(shouldKeepPending)
        guard isRecording,
              authorizationStatus == .authorizedAlways,
              accuracyAuthorization == .fullAccuracy,
              timedRecordingEndsAt == nil,
              !requestingRefinement else {
            return
        }
        lastAutomaticForegroundAnchorAttemptAt = runtime.now()
        beginPreciseCapture(isLowPowerEvent: true)
    }

    private func triggerPendingInitialLowPowerCaptureIfReady(
        respectsCooldown: Bool = false
    ) {
        guard pendingInitialLowPowerCapture,
              isLowPowerRecordingEnabled,
              isRecording,
              authorizationStatus == .authorizedAlways,
              accuracyAuthorization == .fullAccuracy,
              timedRecordingEndsAt == nil,
              !requestingRefinement,
              requireActivePurchaseAccess() else { return }
        let now = runtime.now()
        if respectsCooldown,
           let lastAttempt = lastAutomaticForegroundAnchorAttemptAt {
            let elapsed = now.timeIntervalSince(lastAttempt)
            if elapsed >= 0, elapsed < 30 {
                return
            }
        }
        lastAutomaticForegroundAnchorAttemptAt = now
        beginPreciseCapture(isLowPowerEvent: true)
    }

    /// Save the final enabled period before clearing its local boundary.
    /// Storage failure remains visible, while the caller still honors the
    /// user's stop request and shuts down recording unconditionally.
    private func closeStationaryIntervalsBeforeUserStop() -> Bool {
        guard isLowPowerRecordingEnabled, isRecording,
              !lowPowerActivationIsPending,
              purchaseAccess == .allowed, runtime.hasFullAccess(),
              manager.authorizationStatus == .authorizedAlways else { return true }

        let now = runtime.now()
        let candidates = StationaryCarryForwardPolicy.points(
            from: store.latestPoint(notAfter: now),
            through: now,
            intervalSeconds: runtime.stationaryIntervalSeconds(),
            isEnabled: true,
            notBefore: lowPowerMonitoringEnabledAt
        )
        guard !candidates.isEmpty else { return true }
        let appended = store.appendStationaryIntervals(candidates)
        if let error = store.persistenceError {
            lastError = error
            return false
        }
        if !appended.isEmpty {
            handlePersistedLocationMutations(
                appended,
                exportGPXImmediately: true,
                requiringAutomaticGPXSchedule: false,
                ignoringGPXRetryAfter: true
            )
        }
        return true
    }

    private func restorePurchasedRecordingState() {
        isLowPowerRecordingEnabled = runtime.defaults.bool(forKey: Key.enabled)
        isRecording = false
        refreshBackgroundLocationAvailability()

        let now = runtime.now()
        let persistedTimedEndDate = LocationRecorderRestorePolicy.restorableTimedRecordingEndDate(
            runtime.defaults.object(forKey: Key.timedRecordingEndsAt) as? Date,
            now: now
        )
        guard LocationRecorderRestorePolicy.shouldActivateLocationManager(
            lowPowerRecordingEnabled: isLowPowerRecordingEnabled,
            scheduledLocationEnabled: runtime.automaticGPXEnabled(),
            timedRecordingEndDate: persistedTimedEndDate,
            now: now
        ) else {
            stopScheduledLocationBackgroundSession()
            clearTimedRecordingState()
            return
        }

        authorizationStatus = manager.authorizationStatus
        if isLowPowerRecordingEnabled {
            ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
        }

        if isLowPowerRecordingEnabled,
           authorizationStatus == .denied || authorizationStatus == .restricted {
            lastError = L10n.text("请在系统设置中允许 ShutterMap 始终访问位置。")
        }
        reconcileLowPowerRecordingActivation(now: now)

        if runtime.automaticGPXEnabled(),
           authorizationStatus == .authorizedAlways,
           !backgroundLocationAvailability.permitsBackgroundExecution {
            lastError = Self.backgroundLocationUnavailableMessage
        }

        if let endDate = persistedTimedEndDate,
           endDate > now,
           isAuthorized {
            timedCapture.restore(
                startedAt: runtime.defaults.object(
                    forKey: Key.timedRecordingStartedAt
                ) as? Date,
                at: now
            )
            timedRecordingEndsAt = endDate
            startPreciseLocationServices()
            scheduleTimedStop(at: endDate)
        } else {
            clearTimedRecordingState()
        }
        startServicesIfAuthorized()
        backfillPendingStationaryIntervalsIfHistoryReady()
        if isLowPowerRecordingEnabled, authorizationStatus == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
    }

    private func requestCurrentLocation() {
        // Foreground, scene and BGTask requests share one bounded precise
        // session. All registered waiters consume its durable observations.
        completeOneShotRequests(
            where: { purpose in
                !LocationCaptureEntitlementPolicy.permits(
                    purpose,
                    hasFullAccess: purchaseAccess == .allowed
                        && runtime.hasFullAccess(),
                    isForeground: true
                )
            },
            succeeded: false
        )
        guard hasEligibleOneShotRequest else {
            pendingOneShot = false
            return
        }
        refreshAccuracyAuthorization()
        if isAuthorized, accuracyAuthorization == .reducedAccuracy {
            lastError = Self.preciseLocationRequiredMessage
            finishPreciseCapture()
            return
        }
        if requestingRefinement {
            // A passive wake's almost-expired budget must not consume a new
            // explicit action. Restart only its unshared standard stream;
            // repeating startUpdatingLocation alone does not request a new
            // initial fix. Continuous recording and existing waiters retain
            // their original stream and deadline.
            if preciseCaptureHasLowPowerOwner, timedRecordingEndsAt == nil,
               oneShotWaiters.count == 1, hasActiveManualGPXOneShot,
               oneShotTimeoutTasks.isEmpty {
                manager.stopUpdatingLocation()
                clearPreciseCaptureState()
                beginPreciseCapture(isLowPowerEvent: true)
            }
            startOneShotCaptureTimeouts()
            configureBoundedPreciseLocationServices()
            return
        }
        pendingOneShot = true
        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            performOneShotRequest()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            pendingOneShot = false
            lastError = L10n.text("请在系统设置中允许 ShutterMap 访问位置。")
            completeAllOneShotRequests(succeeded: false)
        @unknown default:
            pendingOneShot = false
            completeAllOneShotRequests(succeeded: false)
        }
    }

    private func requestCurrentLocationAndWait(
        purpose: LocationCapturePurpose,
        timeout: TimeInterval,
        onCompletion: ((ManualGPXCaptureResult) -> Void)? = nil
    ) async -> Bool {
        refreshCurrentLocationAuthorization()
        // A suspended main actor can receive a new action before the old
        // timeout task resumes. Settle the expired owners before registering
        // this action so it cannot inherit an already exhausted window.
        if preciseCapture.progress(
            afterPersisting: [], at: runtime.now(),
            hasOutstandingRequests: !oneShotWaiters.isEmpty
        ) == .timedOut {
            finishPreciseCapture(allowDeadlineFallback: true)
        }
        let requestID = UUID()
        let cancellation = LocationRequestCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                activePassiveRefinementCoarsePointID = nil
                oneShotWaiters[requestID] = continuation
                oneShotCompletionHandlers[requestID] = onCompletion
                oneShotRequestedAt[requestID] = runtime.now()
                oneShotPurposes[requestID] = purpose
                oneShotCancellations[requestID] = cancellation
                if purpose == .manualGPXOneShot {
                    oneShotObservations[requestID] = .init()
                }
                oneShotTimeoutDurations[requestID] = timeout.isFinite
                    ? min(max(0, timeout), PreciseLocationCaptureState.maximumDuration)
                    : PreciseLocationCaptureState.maximumDuration
                // Reading the system authorization alert consumes none of the
                // acquisition window. Denial/cancellation still resolve it.

                if Task.isCancelled {
                    completeOneShotRequest(requestID, succeeded: false)
                } else {
                    requestCurrentLocation()
                    if purpose == .manualGPXOneShot {
                        completeManualRequestFromRecentContinuousObservation(requestID)
                    }
                }
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            Task { @MainActor [weak self] in
                self?.completeOneShotRequest(requestID, succeeded: false)
            }
        }
    }

    /// A healthy continuous stream need not repeat a stationary fix merely
    /// because its distance filter changed. Its actual, just-persisted sample
    /// can satisfy the same freshness contract without inventing a new fix.
    private func completeManualRequestFromRecentContinuousObservation(_ requestID: UUID) {
        let now = runtime.now()
        guard oneShotWaiters[requestID] != nil,
              oneShotPurposes[requestID] == .manualGPXOneShot,
              oneShotCancellations[requestID]?.isCancelled == false,
              isAuthorized, accuracyAuthorization == .fullAccuracy,
              manager.accuracyAuthorization == .fullAccuracy,
              oneShotPurposeAllowsCurrentAuthorization(.manualGPXOneShot),
              LocationCaptureEntitlementPolicy.permits(
                .manualGPXOneShot,
                hasFullAccess: purchaseAccess == .allowed && runtime.hasFullAccess(),
                isForeground: runtime.isForeground()
              ),
              timedRecordingEndsAt.map({ $0 > now }) == true,
              timedCapture.hasPersistedInitialObservation,
              let observed = recentContinuousObservation,
              observed.storageMode == store.storageMode,
              observed.cloudAccountScope == store.activeCloudAccountScope,
              let requestedAt = oneShotRequestedAt[requestID],
              let deadline = oneShotDeadlines[requestID], now < deadline,
              observed.point.timestamp <= now,
              LocationUpdateBatch.acceptsPreciseTimestamp(
                observed.point.timestamp, requestedAt: requestedAt, responseAt: now
              ),
              LocationUpdateBatch.persistedPreciseOneShotSucceeded(
                persistedPoints: [observed.point], requestedAt: requestedAt, responseAt: now,
                allowsSessionFallback: false
              ) else { return }
        do {
            // Check SQLite as well as the published point: a deleted/replaced
            // sample or another storage context cannot authorize this action.
            guard let persisted = try store.persistedObservation(
                matching: observed.point, requestedAt: requestedAt, responseAt: now
            ), persisted.cloudPayloadVersion == observed.point.cloudPayloadVersion else { return }
            oneShotBestObservations[requestID] = persisted
            completeOneShotRequest(requestID, succeeded: true)
            if preciseCapture.progress(
                afterPersisting: [persisted], at: now,
                hasOutstandingRequests: !oneShotWaiters.isEmpty
            ) == .succeeded {
                finishPreciseCapture()
            }
        } catch {
            lastError = L10n.text("无法确认新位置已保存，请稍后重试。")
        }
    }

    private func rememberContinuousObservation(_ point: LocationPoint) {
        if let recent = recentContinuousObservation,
           recent.storageMode == store.storageMode,
           recent.cloudAccountScope == store.activeCloudAccountScope,
           recent.point.timestamp > point.timestamp { return }
        recentContinuousObservation = (point, store.storageMode, store.activeCloudAccountScope)
    }

    @discardableResult
    private func synchronizeStagedCaptureContext() -> Bool {
        let current = (mode: store.storageMode, scope: store.activeCloudAccountScope,
                       generation: store.locationCaptureHistoryGeneration)
        defer { stagedCaptureContext = current }
        guard let previous = stagedCaptureContext else { return true }
        guard previous.mode == current.mode, previous.scope == current.scope,
              previous.generation == current.generation else {
            stagedObservations.removeAll()
            rejectedStagedObservation = nil
            bestPreciseObservation = nil
            oneShotBestObservations.removeAll()
            return false
        }
        return true
    }

    private func bufferStagedObservation(_ point: LocationPoint) {
        guard point.canBeWrittenToGPX,
              point.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters else { return }
        _ = synchronizeStagedCaptureContext()
        if let index = stagedObservations.firstIndex(where: { $0.timestamp == point.timestamp }) {
            if point.horizontalAccuracy < stagedObservations[index].horizontalAccuracy {
                stagedObservations[index] = point
            }
        } else {
            stagedObservations.append(point)
            if stagedObservations.count > 128 { stagedObservations.removeFirst() }
        }
    }

    private func beginContinuousAccuracyWindowIfNeeded(at now: Date) {
        guard timedRecordingEndsAt != nil, continuousAccuracyWindowStartedAt == nil else { return }
        continuousAccuracyWindowStartedAt = now
        _ = synchronizeStagedCaptureContext()
        manager.distanceFilter = kCLDistanceFilterNone
        continuousAccuracyPhaseTask?.cancel()
        let phaseClock = ContinuousClock()
        let phaseStart = phaseClock.now
        continuousAccuracyPhaseTask = Task { [weak self] in
            for phase in [4, 8, 12] {
                do { try await phaseClock.sleep(until: phaseStart.advanced(by: .seconds(phase))) } catch { return }
                guard let self, !Task.isCancelled,
                      self.continuousAccuracyWindowStartedAt == now else { return }
                self.advanceStagedCapture(
                    atDeadline: phase == 12,
                    minimumElapsed: TimeInterval(phase)
                )
                if phase == 12 {
                    self.continuousAccuracyWindowStartedAt = nil
                    self.stagedObservations.removeAll { $0.source == .timedGPS }
                    if self.timedRecordingEndsAt != nil {
                        self.manager.distanceFilter = self.timedRecordingDistanceFilterMeters
                    }
                }
            }
        }
    }

    /// Phase timers reconsider actual retained samples even when Core Location
    /// produces no callback at a boundary. Replaying preserves observation time.
    private func advanceStagedCapture(
        atDeadline: Bool = false, finalRequestIDs: Set<UUID> = [],
        minimumElapsed: TimeInterval = 0
    ) {
        guard !isAdvancingStagedCapture, synchronizeStagedCaptureContext(),
              isAuthorized, accuracyAuthorization == .fullAccuracy,
              hasActiveCapturePurpose else { return }
        let now = runtime.now()
        let startedAt = preciseCapture.startedAt ?? continuousAccuracyWindowStartedAt ?? now
        // A short waiter may already have committed this same observation.
        // Longer coalesced waiters still reevaluate it at their later phase.
        let candidates = stagedObservations + Array(oneShotBestObservations.values)
        let eligible = candidates.filter {
            LocationCaptureAccuracyPolicy.accepts(
                $0, startedAt: startedAt, now: now,
                atDeadline: atDeadline, minimumElapsed: minimumElapsed
            )
        }
        guard !eligible.isEmpty else {
            if atDeadline { reportStagedAccuracyFailureIfNeeded() }
            return
        }
        let eligibleIDs = Set(eligible.map(\.id))
        stagedObservations.removeAll { eligibleIDs.contains($0.id) }
        stagedReplayPoints = eligible.sorted { $0.timestamp < $1.timestamp }
        isAdvancingStagedCapture = true
        allowsFinalStagedAdmission = atDeadline
        stagedMinimumElapsed = minimumElapsed
        finalStagedRequestIDs = finalRequestIDs
        defer {
            isAdvancingStagedCapture = false
            allowsFinalStagedAdmission = false
            stagedMinimumElapsed = 0
            finalStagedRequestIDs.removeAll()
            stagedReplayPoints.removeAll()
        }
        processLocationUpdates(stagedReplayPoints.map { point in
            CLLocation(coordinate: .init(latitude: point.latitude, longitude: point.longitude),
                       altitude: point.altitude, horizontalAccuracy: point.horizontalAccuracy,
                       verticalAccuracy: -1, timestamp: point.timestamp)
        })
    }

    private func reportStagedAccuracyFailureIfNeeded() {
        guard let point = rejectedStagedObservation,
              point.hasValidCoordinate, point.horizontalAccuracy.isFinite,
              point.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
              point.timestamp <= runtime.now() else { return }
        lastError = L10n.text("定位超时：系统返回的新位置精度不足，请重试。")
        guard runtime.now().timeIntervalSince(point.timestamp) <= LocationCaptureAccuracyPolicy.maximumCurrentObservationAge else {
            return
        }
        observeLocationAccuracy(point, isPersisted: false, presentsApproximateNotice: !hasActiveManualGPXOneShot)
    }

    #if DEBUG
    func advanceStagedCaptureForTesting(atDeadline: Bool = false) {
        advanceStagedCapture(atDeadline: atDeadline,
                             finalRequestIDs: atDeadline ? Set(oneShotWaiters.keys) : [])
        if atDeadline, requestingRefinement { finishPreciseCapture(allowDeadlineFallback: true) }
    }
    #endif

    private func startOneShotCaptureTimeouts() {
        guard requestingRefinement, let sharedDeadline = preciseCapture.deadline else { return }
        let now = runtime.now()
        for requestID in Array(oneShotWaiters.keys) where oneShotTimeoutTasks[requestID] == nil {
            oneShotRequestedAt[requestID] = now
            if oneShotObservations[requestID] != nil {
                oneShotObservations[requestID] = .init()
            }
            let duration = min(
                oneShotTimeoutDurations[requestID] ?? PreciseLocationCaptureState.maximumDuration,
                max(0, sharedDeadline.timeIntervalSince(now))
            )
            oneShotDeadlines[requestID] = now.addingTimeInterval(duration)
            oneShotTimeoutTasks[requestID] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(duration)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.completeOneShotRequestAtDeadline(requestID)
            }
        }
    }

    private func oneShotDeadlineFallbackSucceeded(_ requestID: UUID) -> Bool {
        guard requestingRefinement,
              isAuthorized, accuracyAuthorization == .fullAccuracy,
              manager.accuracyAuthorization == .fullAccuracy,
              oneShotCancellations[requestID]?.isCancelled == false,
              let purpose = oneShotPurposes[requestID],
              oneShotPurposeAllowsCurrentAuthorization(purpose),
              LocationCaptureEntitlementPolicy.permits(
                purpose,
                hasFullAccess: purchaseAccess == .allowed && runtime.hasFullAccess(),
                isForeground: true
              ),
              let requestedAt = oneShotRequestedAt[requestID],
              let best = oneShotBestObservations[requestID],
              LocationCaptureAccuracyPolicy.bestCurrentObservation(
                [best], requestedAt: requestedAt, now: runtime.now(),
                allowsSessionFallback: true
              ) != nil else { return false }
        // A point removed/replaced after it was committed cannot back a success.
        return store.points.contains { $0.cloudPayloadVersion == best.cloudPayloadVersion }
    }

    private func completeOneShotRequestAtDeadline(_ requestID: UUID) {
        refreshCurrentLocationAuthorization()
        guard oneShotWaiters[requestID] != nil else { return }
        advanceStagedCapture(atDeadline: true, finalRequestIDs: [requestID])
        guard oneShotWaiters[requestID] != nil else { return }
        completeOneShotRequest(requestID, succeeded: oneShotDeadlineFallbackSucceeded(requestID))
        if oneShotWaiters.isEmpty, !preciseCaptureHasLowPowerOwner, requestingRefinement {
            finishPreciseCapture()
        }
    }

    func requestManualGPXLocationAndWait(timeout: TimeInterval = 12) async -> Bool {
        await requestManualGPXCaptureAndWait(timeout: timeout).succeeded
    }

    func requestManualGPXCaptureAndWait(timeout: TimeInterval = 12) async -> ManualGPXCaptureResult {
        guard runtime.supportsLocationCapture else {
            return ManualGPXCaptureResult(succeeded: false, point: nil, error: nil)
        }
        lastError = nil
        lastManualCapturePoint = nil
        let purpose = LocationCapturePurpose.manualGPXOneShot
        guard LocationCaptureEntitlementPolicy.permits(
            purpose, hasFullAccess: runtime.hasFullAccess(), isForeground: runtime.isForeground()
        ) else { return ManualGPXCaptureResult(succeeded: false, point: nil, error: lastError) }
        var result: ManualGPXCaptureResult?
        let succeeded = await requestCurrentLocationAndWait(
            purpose: purpose, timeout: timeout, onCompletion: { result = $0 }
        )
        return result ?? ManualGPXCaptureResult(succeeded: succeeded, point: nil, error: lastError)
    }

    func requestAutomaticGPXLocationAndWait(
        in context: GPXLocationCaptureContext,
        timeout: TimeInterval = 12
    ) async -> Bool {
        // Enabling automatic GPX updates is the user's consent for this one-shot
        // sample. It must not also depend on the separate all-day recorder.
        guard runtime.supportsLocationCapture, runtime.automaticGPXEnabled(),
              requireActivePurchaseAccess() else { return false }
        refreshCurrentLocationAuthorization()

        // Scheduled work must never create a permission prompt from an
        // unrelated screen. Authorization is prepared contextually by the
        // Location screen (or by an explicit manual action); this path only
        // consumes access that the user has already granted.
        guard GPXLocationCapturePolicy.permits(
            gpxLocationAuthorization,
            in: context
        ) else {
            lastError = context == .background
                ? Self.automaticGPXForegroundFallbackMessage
                : Self.automaticGPXSettingsMessage
            return false
        }
        return await requestCurrentLocationAndWait(
            purpose: .automaticGPXOneShot(context),
            timeout: timeout
        )
    }

    private var gpxLocationAuthorization: GPXLocationAuthorization {
        switch authorizationStatus {
        case .authorizedAlways:
            .always
        case .authorizedWhenInUse:
            .whenInUse
        case .notDetermined, .denied, .restricted:
            .unavailable
        @unknown default:
            .unavailable
        }
    }

    func startTimedRecording(for duration: TimeInterval) {
        guard runtime.supportsLocationCapture else { return }
        guard requireActivePurchaseAccess() else {
            lastError = L10n.text("请先解锁完整功能。")
            return
        }

        guard ContinuousRecordingCaptureState.permits(duration: duration) else {
            lastError = L10n.text("连续记录时间必须在 24 小时以内。")
            return
        }
        refreshCurrentLocationAuthorization()
        if let endDate = timedRecordingEndsAt {
            guard endDate <= runtime.now() else {
                if standardLocationUpdatesNeedRestart { startPreciseLocationServices() }
                return
            }
            stopTimedRecording()
        }

        pendingTimedDuration = duration
        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            beginTimedRecording(for: duration)
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            pendingTimedDuration = nil
            lastError = L10n.text("请在系统设置中允许 ShutterMap 访问位置。")
        @unknown default:
            pendingTimedDuration = nil
        }
    }

    /// Adjust the current session's total duration from its original start.
    /// Editing a value never restarts the location stream or its first fix.
    func updateTimedRecordingDuration(for duration: TimeInterval) {
        guard requireActivePurchaseAccess(), timedRecordingEndsAt != nil,
              let endDate = timedCapture.endDate(for: duration) else { return }
        guard endDate > runtime.now() else {
            stopTimedRecording()
            return
        }
        timedRecordingEndsAt = endDate
        runtime.defaults.set(endDate, forKey: Key.timedRecordingEndsAt)
        scheduleTimedStop(at: endDate)
    }

    func stopTimedRecording() {
        guard runtime.supportsLocationCapture else { return }
        pendingTimedDuration = nil
        timedStopTask?.cancel()
        timedStopTask = nil
        manager.stopUpdatingLocation()
        clearTimedRecordingState()
        if requestingRefinement {
            configureBoundedPreciseLocationServices()
        } else {
            restoreLowPowerConfiguration()
            startServicesIfAuthorized()
        }
        runtime.exportStoppedRecording()
        runtime.scheduleBackgroundWork()
    }

    private var isAuthorized: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    private func performOneShotRequest() {
        if purchaseAccess == .allowed,
           !runtime.hasFullAccess() {
            // Reconciliation stops the paid manager configuration and reissues
            // any surviving manual request exactly once. Do not also issue it
            // again from this now-stale call frame.
            reconcilePurchaseAccess(hasFullAccess: false)
            return
        }
        let hasPaidAccess = purchaseAccess == .allowed
            && runtime.hasFullAccess()
        guard hasEligibleOneShotRequest, hasPaidAccess || hasActiveManualGPXOneShot else {
            pendingOneShot = false
            return
        }
        pendingOneShot = false
        beginPreciseCapture(isLowPowerEvent: false)
        startOneShotCaptureTimeouts()
    }

    /// A system authorization property can change before its delegate callback
    /// reaches the main actor. Synchronize and invalidate here; explicit capture
    /// entrypoints and the ordinary delegate retain ownership of any restart.
    private func refreshCurrentLocationAuthorization() {
        let authorization = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        guard authorization != authorizationStatus || accuracy != accuracyAuthorization else { return }
        authorizationStatus = authorization
        refreshAccuracyAuthorization()
        if accuracyAuthorization == .reducedAccuracy {
            standardLocationUpdatesNeedRestart = timedRecordingEndsAt != nil
            manager.stopUpdatingLocation()
        }
        if authorizationStatus == .denied || authorizationStatus == .restricted {
            pendingTimedDuration = nil
            pendingOneShot = false
            finishPreciseCapture(resumeLowPower: false)
            persistLowPowerRecordingPreference(after: .serviceBecameUnavailable)
            isRecording = false
            markLowPowerActivationPending()
            standardLocationUpdatesNeedRestart = false
            manager.stopUpdatingLocation()
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            stopLowPowerDepartureGeofence()
            stopScheduledLocationBackgroundSession()
            if timedRecordingEndsAt != nil { stopTimedRecording() }
            lastError = L10n.text("请在系统设置中允许 ShutterMap 始终访问位置。")
            return
        }
        if authorizationStatus != .authorizedAlways {
            isRecording = false
            markLowPowerActivationPending()
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            stopLowPowerDepartureGeofence()
            stopScheduledLocationBackgroundSession()
            // The passive refinement cannot outlive its Always permission.
            // Foreground requests and a continuous owner keep their own budget.
            preciseCaptureHasLowPowerOwner = false
            if requestingRefinement, oneShotWaiters.isEmpty, timedRecordingEndsAt == nil {
                finishPreciseCapture(resumeLowPower: false)
            }
        }
        // A first authorization alert may publish accuracy changes before the
        // user decides. Preserve its pending, cancellable explicit request.
        if authorizationStatus != .notDetermined {
            completeOneShotRequests(where: { !self.oneShotPurposeAllowsCurrentAuthorization($0) }, succeeded: false)
        }
    }

    /// Kept free of state mutation so deadline fallback cannot reenter capture
    /// completion while checking a permission/context that just became invalid.
    private func oneShotPurposeAllowsCurrentAuthorization(_ purpose: LocationCapturePurpose) -> Bool {
        let authorization: GPXLocationAuthorization
        switch manager.authorizationStatus {
        case .authorizedAlways: authorization = .always
        case .authorizedWhenInUse: authorization = .whenInUse
        default: authorization = .unavailable
        }
        if case .automaticGPXOneShot(let context) = purpose {
            return runtime.automaticGPXEnabled()
                && GPXLocationCapturePolicy.permits(authorization, in: context)
        }
        return authorization != .unavailable
    }

    private func refreshAccuracyAuthorization() {
        accuracyAuthorization = manager.accuracyAuthorization
        if preciseCapture.updateAuthorization(
            isAuthorized: isAuthorized,
            hasFullAccuracy: accuracyAuthorization == .fullAccuracy
        ) {
            finishPreciseCapture(resumeLowPower: false)
        }
        if accuracyAuthorization == .fullAccuracy,
           lastError == Self.preciseLocationRequiredMessage {
            lastError = nil
        }
    }

    private func beginPreciseCapture(
        isLowPowerEvent: Bool,
        replacingCoarsePointID: UUID? = nil
    ) {
        refreshCurrentLocationAuthorization()
        refreshAccuracyAuthorization()
        guard hasEligibleOneShotRequest
                || (isLowPowerEvent && isRecording && purchaseAccess == .allowed && runtime.hasFullAccess()) else { return }
        guard isAuthorized, accuracyAuthorization == .fullAccuracy else {
            if isAuthorized {
                lastError = Self.preciseLocationRequiredMessage
            }
            finishPreciseCapture()
            return
        }
        preciseCaptureHasLowPowerOwner = preciseCaptureHasLowPowerOwner || isLowPowerEvent
        if isLowPowerEvent, oneShotWaiters.isEmpty {
            if !preciseCapture.isActive {
                activePassiveRefinementCoarsePointID = replacingCoarsePointID
            } else if activePassiveRefinementCoarsePointID == nil {
                activePassiveRefinementCoarsePointID = replacingCoarsePointID
            }
        } else {
            activePassiveRefinementCoarsePointID = nil
        }
        beginPreciseCaptureBackgroundTaskIfNeeded()
        // Repeated passive callbacks share the existing acquisition window;
        // reissuing startUpdatingLocation would request another initial fix.
        if isLowPowerEvent, preciseCapture.isActive { return }
        if preciseCapture.begin(at: runtime.now()) {
            _ = synchronizeStagedCaptureContext()
            let phaseClock = ContinuousClock()
            let phaseStart = phaseClock.now
            preciseCaptureTimeoutTask = Task { [weak self] in
                for phase in [4, 8, 12] {
                    do { try await phaseClock.sleep(until: phaseStart.advanced(by: .seconds(phase))) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.advanceStagedCapture(atDeadline: phase == 12,
                                              finalRequestIDs: phase == 12 ? Set(self.oneShotWaiters.keys) : [],
                                              minimumElapsed: TimeInterval(phase))
                    if phase == 12 {
                        self.finishPreciseCapture(allowDeadlineFallback: true)
                    } else if self.requestingRefinement,
                              self.oneShotWaiters.isEmpty,
                              self.preciseCaptureHasLowPowerOwner,
                              let startedAt = self.preciseCapture.startedAt,
                              let best = self.bestPreciseObservation,
                              LocationCaptureAccuracyPolicy.accepts(
                                best, startedAt: startedAt, now: self.runtime.now(),
                                atDeadline: false, minimumElapsed: TimeInterval(phase)
                              ) {
                        // An unshared passive refinement already saved this fix
                        // immediately; once its accuracy meets the open stage,
                        // shut GPS down early instead of running to 12 seconds.
                        self.finishPreciseCapture()
                    }
                    if !self.requestingRefinement { return }
                }
            }
        }
        configureBoundedPreciseLocationServices()
    }

    private func beginPreciseCaptureBackgroundTaskIfNeeded() {
        guard preciseCaptureBackgroundTaskID == .invalid,
              !runtime.isForeground() else { return }
        preciseCaptureBackgroundTaskGeneration &+= 1
        let generation = preciseCaptureBackgroundTaskGeneration
        preciseCaptureBackgroundTaskID = runtime.beginBackgroundTask { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePreciseCaptureBackgroundTaskExpiration(generation: generation)
            }
        }
    }

    private func endPreciseCaptureBackgroundTaskIfNeeded() {
        guard preciseCaptureBackgroundTaskID != .invalid else { return }
        preciseCaptureBackgroundTaskGeneration &+= 1
        let identifier = preciseCaptureBackgroundTaskID
        preciseCaptureBackgroundTaskID = .invalid
        runtime.endBackgroundTask(identifier)
    }

    private func handlePreciseCaptureBackgroundTaskExpiration(generation: UInt64) {
        // Ignore a late expiration callback from an already-finished window so
        // it can never terminate a newer precise capture or release its task ID.
        guard generation == preciseCaptureBackgroundTaskGeneration else { return }
        if requestingRefinement {
            finishPreciseCapture(allowDeadlineFallback: true)
        } else {
            endPreciseCaptureBackgroundTaskIfNeeded()
        }
    }

    private func configureBoundedPreciseLocationServices() {
        guard requestingRefinement, accuracyAuthorization == .fullAccuracy else { return }
        guard preciseCapture.progress(
            afterPersisting: [], at: runtime.now(), hasOutstandingRequests: !oneShotWaiters.isEmpty
        ) != .timedOut else {
            finishPreciseCapture(allowDeadlineFallback: true)
            return
        }
        if timedRecordingEndsAt != nil {
            // Borrow the running continuous stream without changing its
            // authorization, ownership or original stop time.
            manager.distanceFilter = preciseCapture.standardUpdateDistanceFilterMeters
                ?? kCLDistanceFilterNone
            if standardLocationUpdatesNeedRestart { startPreciseLocationServices() }
            return
        }
        let hasPaidAccess = purchaseAccess == .allowed
            && runtime.hasFullAccess()
        // A manual foreground request never enables background delivery, even
        // when it joins a passive refinement already in progress.
        let permitsPassiveBackground = preciseCaptureHasLowPowerOwner
            && hasPaidAccess && authorizationStatus == .authorizedAlways
        manager.allowsBackgroundLocationUpdates = !hasActiveManualGPXOneShot
            && (permitsPassiveBackground
                || oneShotAllowsBackgroundUpdates(hasFullAccess: hasPaidAccess))
        // Leave passive monitors registered during this short session. Tearing
        // them down and restarting after every timeout can re-deliver the same
        // coarse initial event and immediately start another precise session.
        // Their callbacks cannot complete a request without a fresh saved fix.
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = manager.allowsBackgroundLocationUpdates
        manager.startUpdatingLocation()
        standardLocationUpdatesNeedRestart = false
        for id in oneShotObservations.keys { oneShotObservations[id]?.isPaused = false }
    }

    private func clearPreciseCaptureState() {
        preciseCaptureTimeoutTask?.cancel()
        preciseCaptureTimeoutTask = nil
        preciseCapture.cancel()
        preciseCaptureHasLowPowerOwner = false
        activePassiveRefinementCoarsePointID = nil
        bestPreciseObservation = nil
        stagedObservations.removeAll { $0.source != .timedGPS }
        endPreciseCaptureBackgroundTaskIfNeeded()
    }

    private func finishPreciseCapture(
        resumeLowPower: Bool = true, allowDeadlineFallback: Bool = false
    ) {
        if allowDeadlineFallback {
            advanceStagedCapture(atDeadline: true, finalRequestIDs: Set(oneShotWaiters.keys))
        }
        let completedAtDeadline = allowDeadlineFallback
            ? Set(oneShotWaiters.keys.filter { oneShotDeadlineFallbackSucceeded($0) }) : []
        let deferredPassiveNotice = deferredPassiveApproximateObservation
        deferredPassiveApproximateObservation = nil
        clearPreciseCaptureState()
        for requestID in Array(oneShotWaiters.keys) {
            completeOneShotRequest(requestID, succeeded: completedAtDeadline.contains(requestID))
        }
        if let deferredPassiveNotice,
           store.points.contains(where: { $0.cloudPayloadVersion == deferredPassiveNotice.cloudPayloadVersion }) {
            observeLocationAccuracy(
                deferredPassiveNotice, isPersisted: true,
                presentsApproximateNotice: true, allowsSessionAge: true
            )
        }
        if PreciseLocationCaptureState.shouldStopStandardUpdates(
            hasTimedRecording: timedRecordingEndsAt != nil
        ) {
            manager.stopUpdatingLocation()
            restoreLowPowerConfiguration()
        } else {
            manager.distanceFilter = timedRecordingDistanceFilterMeters
        }
        flushDeferredGPXMutationAfterRefinement()
        if resumeLowPower {
            startServicesIfAuthorized()
        }
    }

    private func beginTimedRecording(for duration: TimeInterval) {
        guard requireActivePurchaseAccess() else {
            pendingTimedDuration = nil
            return
        }
        pendingTimedDuration = nil
        guard timedRecordingEndsAt == nil,
              let endDate = timedCapture.begin(at: runtime.now(), duration: duration) else { return }
        lastError = nil
        timedRecordingEndsAt = endDate
        runtime.defaults.set(timedCapture.startedAt, forKey: Key.timedRecordingStartedAt)
        runtime.defaults.set(endDate, forKey: Key.timedRecordingEndsAt)
        startPreciseLocationServices()
        scheduleTimedStop(at: endDate)

        // This foreground-started, visible continuous session needs only
        // WhenInUse access. Passive background relaunch remains a separate mode.
    }

    private func startPreciseLocationServices() {
        guard requireActivePurchaseAccess() else { return }
        refreshAccuracyAuthorization()
        guard accuracyAuthorization == .fullAccuracy else {
            manager.stopUpdatingLocation()
            return
        }
        let transition = LocationServiceModePolicy.enteringPreciseCapture
        if transition.stopSignificantLocationChanges {
            manager.stopMonitoringSignificantLocationChanges()
        }
        if transition.stopVisits {
            manager.stopMonitoringVisits()
        }
        if transition.stopDepartureRegionMonitoring {
            stopLowPowerDepartureGeofence()
        }
        manager.allowsBackgroundLocationUpdates =
            LocationCaptureEntitlementPolicy.allowsBackgroundLocationUpdates(
                for: .continuousRecording, authorization: gpxLocationAuthorization,
                hasFullAccess: runtime.hasFullAccess()
            )
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = timedRecordingDistanceFilterMeters
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        if transition.startStandardLocationUpdates {
            manager.startUpdatingLocation()
            standardLocationUpdatesNeedRestart = false
            for id in oneShotObservations.keys { oneShotObservations[id]?.isPaused = false }
        }
    }

    private func scheduleTimedStop(at endDate: Date) {
        timedStopTask?.cancel()
        timedStopTask = nil
        guard let nanoseconds = LocationRecordingDurationPolicy.stopDelayNanoseconds(
            until: endDate, now: runtime.now()
        ) else {
            stopTimedRecording()
            return
        }
        timedStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.stopTimedRecording()
        }
    }

    private func clearTimedRecordingState() {
        continuousAccuracyPhaseTask?.cancel()
        continuousAccuracyPhaseTask = nil
        continuousAccuracyWindowStartedAt = nil
        if oneShotWaiters.isEmpty {
            stagedObservations.removeAll { $0.source == .timedGPS }
        }
        timedRecordingEndsAt = nil
        timedCapture.cancel()
        runtime.defaults.removeObject(forKey: Key.timedRecordingStartedAt)
        runtime.defaults.removeObject(forKey: Key.timedRecordingEndsAt)
    }

    private func scheduledLocationBackgroundServices()
        -> ScheduledLocationBackgroundServices {
        ScheduledLocationBackgroundPolicy.services(
            enabled: runtime.automaticGPXEnabled(),
            hasFullAccess: purchaseAccess == .allowed
                && runtime.hasFullAccess(),
            authorization: gpxLocationAuthorization,
            availability: backgroundLocationAvailability
        )
    }

    private func makeScheduledBackgroundManager() -> CLLocationManager {
        let scheduledManager = CLLocationManager()
        scheduledManager.delegate = self
        scheduledManager.activityType = .other
        scheduledManager.desiredAccuracy = kCLLocationAccuracyReduced
        scheduledManager.distanceFilter = kCLDistanceFilterNone
        scheduledManager.pausesLocationUpdatesAutomatically = false
        scheduledManager.allowsBackgroundLocationUpdates = true
        scheduledManager.showsBackgroundLocationIndicator = false
        return scheduledManager
    }

    private func refreshScheduledLocationBackgroundSession() {
        let services = scheduledLocationBackgroundServices()
        guard services.standardLocationUpdates else {
            stopScheduledLocationBackgroundSession()
            return
        }

        // Apple requires a continuous background location session to begin in
        // the foreground. Once started, Core Location keeps delivering reduced-
        // accuracy maintenance updates after the app moves to the background.
        guard scheduledBackgroundSessionIsActive
                || runtime.isForeground() else {
            runtime.scheduleBackgroundWork()
            return
        }

        let scheduledManager: CLLocationManager
        if let existing = scheduledBackgroundManager {
            scheduledManager = existing
        } else {
            let created = makeScheduledBackgroundManager()
            scheduledBackgroundManager = created
            scheduledManager = created
        }
        scheduledManager.desiredAccuracy = kCLLocationAccuracyReduced
        scheduledManager.distanceFilter = kCLDistanceFilterNone
        scheduledManager.pausesLocationUpdatesAutomatically =
            services.allowsAutomaticPausing
        scheduledManager.allowsBackgroundLocationUpdates =
            services.allowsBackgroundUpdates
        if !scheduledBackgroundSessionIsActive {
            scheduledBackgroundSessionIsActive = true
            scheduledManager.startUpdatingLocation()
        }
        scheduleScheduledLocationWake()
    }

    private func stopScheduledLocationBackgroundSession() {
        scheduledWakeTask?.cancel()
        scheduledWakeTask = nil
        scheduledRefreshTask?.cancel()
        scheduledRefreshTask = nil
        scheduledBackgroundManager?.stopUpdatingLocation()
        scheduledBackgroundSessionIsActive = false
    }

    private func scheduleScheduledLocationWake(now: Date = Date()) {
        scheduledWakeTask?.cancel()
        scheduledWakeTask = nil
        guard scheduledBackgroundSessionIsActive,
              scheduledRefreshTask == nil,
              let nextDate = DailyGPXExportService.shared
                .nextScheduledLocationCaptureDate else { return }
        let delay = ScheduledLocationWakePolicy.delay(
            until: nextDate,
            now: now
        )
        scheduledWakeTask = Task { [weak self] in
            let nanoseconds = UInt64(delay * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.scheduledWakeTask = nil
            self?.triggerScheduledLocationRefreshIfDue()
        }
    }

    private func triggerScheduledLocationRefreshIfDue() {
        guard scheduledBackgroundSessionIsActive,
              scheduledRefreshTask == nil,
              !runtime.scheduledRefreshInProgress(),
              DailyGPXExportService.shared.timedLocationUpdateIsDue() else {
            scheduleScheduledLocationWake()
            return
        }
        scheduledWakeTask?.cancel()
        scheduledWakeTask = nil
        scheduledRefreshTask = Task { [weak self] in
            let context: GPXLocationCaptureContext =
                self?.runtime.isForeground() == true
                ? .foreground
                : .background
            await CloudSyncService.shared.refreshGPXIfDue(
                captureContext: context
            )
            guard !Task.isCancelled else { return }
            self?.scheduledRefreshTask = nil
            self?.scheduleScheduledLocationWake()
        }
    }

    private func handleScheduledBackgroundMaintenanceUpdate() {
        // Reduced-accuracy samples are deliberately not persisted. They exist
        // only to keep a legitimate location session active and to provide an
        // additional due-date check if a timer was coalesced by iOS.
        guard scheduledLocationBackgroundServices()
            .persistsMaintenanceLocations == false else { return }
        triggerScheduledLocationRefreshIfDue()
    }

    private func configureLowPowerLocationServices(
        _ services: AllDayLowPowerServices
    ) {
        // The all-day mode itself uses significant-change, visit, and dynamic
        // departure-region monitoring. Keeping `allowsBackgroundLocationUpdates`
        // enabled up front (with standard updates stopped and indicator hidden)
        // lets a background wake acquire a bounded refinement fix reliably.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 250
        manager.pausesLocationUpdatesAutomatically = services.allowsAutomaticPausing
        manager.showsBackgroundLocationIndicator = false
        manager.allowsBackgroundLocationUpdates = services.allowsBackgroundLocationUpdates
    }

    private func restoreLowPowerConfiguration() {
        let services = AllDayLowPowerRecordingPolicy.services(
            enabled: isRecording,
            authorization: gpxLocationAuthorization,
            availability: backgroundLocationAvailability
        )
        configureLowPowerLocationServices(services)
    }

    private func startLowPowerLocationServices() {
        guard isRecording,
              authorizationStatus == .authorizedAlways else {
            manager.stopUpdatingLocation()
            return
        }

        let services = AllDayLowPowerRecordingPolicy.services(
            enabled: isRecording,
            authorization: gpxLocationAuthorization,
            availability: backgroundLocationAvailability
        )
        configureLowPowerLocationServices(services)

        // Significant-change and visit monitoring preserve movement history
        // and allow iOS to relaunch the app after a system termination. The
        // standard session intentionally remains stopped in this mode.
        if services.standardLocationUpdates {
            manager.startUpdatingLocation()
        } else {
            manager.stopUpdatingLocation()
        }
        if services.significantLocationChanges,
           CLLocationManager.significantLocationChangeMonitoringAvailable() {
            manager.startMonitoringSignificantLocationChanges()
        }
        if services.visits {
            manager.startMonitoringVisits()
        }
        if services.departureRegionMonitoring {
            syncLowPowerDepartureGeofence(using: nil)
        } else {
            stopLowPowerDepartureGeofence()
        }
    }

    @discardableResult
    private func requireActivePurchaseAccess() -> Bool {
        guard purchaseAccess == .allowed else { return false }
        guard runtime.hasFullAccess() else {
            // `hasFullAccess` is time-sensitive for a trial. This closes the
            // small window where a suspended expiry task has not resumed yet.
            reconcilePurchaseAccess(hasFullAccess: false)
            return false
        }
        return true
    }

    private var hasActiveCapturePurpose: Bool {
        isRecording
            || timedRecordingEndsAt != nil
            || requestingRefinement
            || pendingOneShot
            || !oneShotWaiters.isEmpty
    }

    private var hasActiveManualGPXOneShot: Bool {
        oneShotPurposes.values.contains(.manualGPXOneShot)
    }

    private var hasEligibleOneShotRequest: Bool {
        oneShotPurposes.values.contains { purpose in
            if case .automaticGPXOneShot = purpose, !runtime.automaticGPXEnabled() { return false }
            return LocationCaptureEntitlementPolicy.permits(
                purpose,
                hasFullAccess: purchaseAccess == .allowed
                    && runtime.hasFullAccess(),
                isForeground: true
            )
        }
    }

    private func oneShotAllowsBackgroundUpdates(
        hasFullAccess: Bool
    ) -> Bool {
        guard !hasActiveManualGPXOneShot else { return false }
        return oneShotPurposes.values.contains { purpose in
            LocationCaptureEntitlementPolicy.allowsBackgroundLocationUpdates(
                for: purpose,
                authorization: gpxLocationAuthorization,
                hasFullAccess: hasFullAccess
            )
        }
    }

    private func suspendPurchasedRecordingForAccessLoss() {
        let survivingCandidates = hasActiveManualGPXOneShot ? stagedObservations : []
        let survivingRejectedObservation = hasActiveManualGPXOneShot ? rejectedStagedObservation : nil
        timedStopTask?.cancel()
        timedStopTask = nil
        pendingTimedDuration = nil
        pendingOneShot = false
        // A free manual request retains its already durable observation and
        // original per-waiter deadline across a paid-owner shutdown.
        oneShotBestObservations = oneShotBestObservations.filter {
            oneShotPurposes[$0.key] == .manualGPXOneShot
        }
        bufferedLocationRelaunchEvent = nil
        isPreparedForLocationRelaunch = false
        departureGeofenceNeedsRetry = false
        clearPreciseCaptureState()
        hasDeferredGPXMutationForRefinement = false

        // Stop the paid service immediately, while retaining the user's
        // all-day preference so a temporary StoreKit interruption or a later
        // restored purchase cannot silently turn the switch off.
        persistLowPowerRecordingPreference(after: .serviceBecameUnavailable)
        isRecording = false
        markLowPowerActivationPending()
        clearTimedRecordingState()
        stagedObservations = survivingCandidates
        rejectedStagedObservation = survivingRejectedObservation

        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        stopLowPowerDepartureGeofence()
        manager.stopUpdatingLocation()
        stopScheduledLocationBackgroundSession()
        completeOneShotRequests(
            where: { purpose in
                !LocationCaptureEntitlementPolicy
                    .survivesPurchaseAccessLoss(purpose)
            },
            succeeded: false
        )
        restoreLowPowerConfiguration()
        lastError = nil

        // Re-create only the explicit foreground request that survives the
        // paid-service shutdown; its original per-waiter timeout is retained.
        if hasActiveManualGPXOneShot {
            switch authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                performOneShotRequest()
            case .notDetermined:
                pendingOneShot = true
            case .denied, .restricted:
                completeAllOneShotRequests(succeeded: false)
            @unknown default:
                completeAllOneShotRequests(succeeded: false)
            }
        }
    }

    private func startServicesIfAuthorized() {
        refreshScheduledLocationBackgroundSession()
        if purchaseAccess == .unresolved, isLowPowerRecordingEnabled {
            // Do not tear down Core Location's persisted passive monitors
            // during the brief launch window before StoreKit finishes resolving.
            return
        }
        guard requireActivePurchaseAccess(),
              isRecording,
              authorizationStatus == .authorizedAlways else {
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            stopLowPowerDepartureGeofence()
            if timedRecordingEndsAt == nil, !requestingRefinement {
                manager.stopUpdatingLocation()
            }
            return
        }
        guard LocationServiceModePolicy.shouldStartAllDayLowPowerServices(
            hasActiveTimedRecording: timedRecordingEndsAt != nil,
            hasActiveOneShotRefinement: requestingRefinement
        ) else {
            // The precise capture owns this CLLocationManager until its own
            // completion path restores the low-power configuration.
            return
        }
        startLowPowerLocationServices()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard runtime.supportsLocationCapture else { return }
        let wasAlways = authorizationStatus == .authorizedAlways
        refreshCurrentLocationAuthorization()

        if purchaseAccess == .unresolved, isPreparedForLocationRelaunch {
            // Do not tear down the relaunch monitors before receipt
            // reconciliation; the first location event is buffered separately.
            return
        }
        if authorizationStatus == .denied || authorizationStatus == .restricted { return }

        if isAuthorized, pendingOneShot, hasActiveManualGPXOneShot {
            performOneShotRequest()
        }

        if purchaseAccess == .unresolved,
           isPreparedForLocationRelaunch || isLowPowerRecordingEnabled {
            // Preserve persisted passive monitors while StoreKit is still
            // resolving launch access, even on scene launches without .location.
            return
        }

        guard requireActivePurchaseAccess() else {
            // A manual foreground GPX request may complete without paid access,
            // but it must never restore paid timers, monitors or Always prompts.
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            stopLowPowerDepartureGeofence()
            return
        }

        if isAuthorized, let duration = pendingTimedDuration {
            beginTimedRecording(for: duration)
        } else if isAuthorized, timedRecordingEndsAt != nil,
                  accuracyAuthorization == .fullAccuracy {
            startPreciseLocationServices()
        }
        if isAuthorized, pendingOneShot {
            performOneShotRequest()
        }
        reconcileLowPowerRecordingActivation()
        if manager.authorizationStatus == .authorizedWhenInUse,
           isLowPowerRecordingEnabled {
            manager.requestAlwaysAuthorization()
        }
        continueAutomaticGPXAuthorizationPreparation()
        startServicesIfAuthorized()
        triggerPendingInitialLowPowerCaptureIfReady(respectsCooldown: wasAlways)
        runtime.scheduleBackgroundWork()
    }

    private func persistLowPowerRecordingPreference(
        after event: LowPowerRecordingPreferenceEvent
    ) {
        let updated = LowPowerRecordingPreferencePolicy.value(
            current: isLowPowerRecordingEnabled,
            after: event
        )
        isLowPowerRecordingEnabled = updated
        runtime.defaults.set(updated, forKey: Key.enabled)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard runtime.supportsLocationCapture else { return }
        if let scheduledBackgroundManager,
           manager === scheduledBackgroundManager {
            handleScheduledBackgroundMaintenanceUpdate()
            return
        }
        if hasActiveManualGPXOneShot {
            processLocationUpdates(locations)
            return
        }
        switch locationRelaunchEventDisposition() {
        case .buffer:
            bufferedLocationRelaunchEvent = .locations(locations)
            return
        case .discard:
            return
        case .process:
            processLocationUpdates(locations)
        }
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        guard runtime.supportsLocationCapture, manager === self.manager else { return }
        refreshCurrentLocationAuthorization()
        for id in oneShotObservations.keys { oneShotObservations[id]?.isPaused = true }
        let now = runtime.now()
        if preciseCapture.progress(afterPersisting: [], at: now,
                                   hasOutstandingRequests: !oneShotWaiters.isEmpty) == .timedOut {
            finishPreciseCapture(allowDeadlineFallback: true)
        }
        for id in Array(oneShotWaiters.keys) {
            if let purpose = oneShotPurposes[id],
               case .automaticGPXOneShot = purpose, !runtime.automaticGPXEnabled() {
                completeOneShotRequest(id, succeeded: false)
            } else if oneShotCancellations[id]?.isCancelled == true {
                completeOneShotRequest(id, succeeded: false)
            } else if let deadline = oneShotDeadlines[id], now >= deadline {
                completeOneShotRequestAtDeadline(id)
            }
        }
        if let end = timedRecordingEndsAt, end <= now { stopTimedRecording() }
        guard isAuthorized, accuracyAuthorization == .fullAccuracy else { return }
        if timedRecordingEndsAt != nil {
            guard requireActivePurchaseAccess() else { return }
            standardLocationUpdatesNeedRestart = true
            manager.stopUpdatingLocation()
            startPreciseLocationServices()
        } else if requestingRefinement {
            guard (purchaseAccess == .allowed && runtime.hasFullAccess()) || hasActiveManualGPXOneShot else { return }
            standardLocationUpdatesNeedRestart = true
            manager.stopUpdatingLocation()
            configureBoundedPreciseLocationServices()
        }
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        guard runtime.supportsLocationCapture, manager === self.manager else { return }
        for id in oneShotObservations.keys {
            oneShotObservations[id]?.isPaused = false
        }
    }

    @discardableResult
    private func processLocationUpdates(_ locations: [CLLocation]) -> [LocationPoint] {
        refreshCurrentLocationAuthorization()
        let now = runtime.now()
        if !isAdvancingStagedCapture { _ = synchronizeStagedCaptureContext() }
        if !isAdvancingStagedCapture, preciseCapture.progress(
            afterPersisting: [], at: now, hasOutstandingRequests: !oneShotWaiters.isEmpty
        ) == .timedOut {
            finishPreciseCapture(allowDeadlineFallback: true)
            // Ending an expired short stream may restore passive monitoring.
            // Its late standard callback still belongs to the expired stream.
            guard timedRecordingEndsAt != nil else { return [] }
        }
        // Cancellation flags and waiter deadlines can precede their queued
        // main-actor cleanup. Settle them before a callback may authorize a
        // new durable observation or publication on their behalf.
        for requestID in Array(oneShotWaiters.keys) {
            if let purpose = oneShotPurposes[requestID],
               case .automaticGPXOneShot = purpose, !runtime.automaticGPXEnabled() {
                // Settings publication can precede its SwiftUI onChange. A
                // retained callback must respect the live switch before saving.
                completeOneShotRequest(requestID, succeeded: false)
            } else if oneShotCancellations[requestID]?.isCancelled == true {
                completeOneShotRequest(requestID, succeeded: false)
            } else if !isAdvancingStagedCapture,
                      let deadline = oneShotDeadlines[requestID], now >= deadline {
                completeOneShotRequestAtDeadline(requestID)
            }
        }
        if purchaseAccess == .allowed,
           !runtime.hasFullAccess() {
            reconcilePurchaseAccess(hasFullAccess: false)
        }
        let hasPaidAccess = purchaseAccess == .allowed
            && runtime.hasFullAccess()
        guard isAuthorized, hasActiveCapturePurpose,
              hasPaidAccess || hasActiveManualGPXOneShot else { return [] }
        // Continuous intent survives reduced accuracy, but its stopped precise
        // stream may still deliver an already queued callback. Only a restored
        // full-accuracy session can accept those precise observations again.
        if timedRecordingEndsAt != nil || requestingRefinement {
            guard accuracyAuthorization == .fullAccuracy else { return [] }
        }

        let samples = locations.map { location in
            LocationUpdateSample(
                timestamp: location.timestamp,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                altitude: location.altitude,
                horizontalAccuracy: location.horizontalAccuracy,
                hasMeasuredAltitude: location.verticalAccuracy >= 0
            )
        }
        for id in oneShotObservations.keys {
            guard let requestedAt = oneShotRequestedAt[id],
                  let deadline = oneShotDeadlines[id], now < deadline else { continue }
            oneShotObservations[id]?.observe(samples, requestedAt: requestedAt, responseAt: now)
        }
        if let endDate = timedRecordingEndsAt, endDate <= now {
            stopTimedRecording()
            // A manual/automatic one-shot may still own this same stream.
            // Its fresh callback remains usable after the continuous owner
            // expires; only an unowned late continuous fix is discarded.
            guard requestingRefinement else { return [] }
        }

        let isTimedRecording = timedRecordingEndsAt != nil
        let wasRefinementRequest = requestingRefinement
        let hadManualGPXOwner = hasActiveManualGPXOneShot
        if !isAdvancingStagedCapture, preciseCapture.progress(
            afterPersisting: [], at: now, hasOutstandingRequests: !oneShotWaiters.isEmpty
        ) == .timedOut {
            finishPreciseCapture(allowDeadlineFallback: true)
            if !isTimedRecording { return [] }
        }
        let isPassiveLowPowerDelivery = !isTimedRecording
            && !requestingRefinement
            && oneShotWaiters.isEmpty
        let preciseStartedAt = preciseCapture.startedAt
        // Capture the passive bound before saving any point in this callback.
        // A fresh point must not hide older history from the same delivery.
        let delayedPassivePoints: [LocationPoint]
        if !isAdvancingStagedCapture, !isTimedRecording, isRecording, let preciseStartedAt {
            ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
            delayedPassivePoints = LocationUpdateBatch.delayedPassivePointsDuringPreciseCapture(
                samples: samples,
                relativeTo: now,
                preciseStartedAt: preciseStartedAt,
                enabledAt: lowPowerMonitoringEnabledAt ?? now,
                lastPersistedAt: localDeviceLastPersistedTimestamp(notAfter: now)
            )
        } else {
            delayedPassivePoints = []
        }
        let acceptanceContext: LocationUpdateAcceptanceContext
        if isTimedRecording, let startedAt = timedCapture.startedAt {
            acceptanceContext = .precise(startedAt: startedAt)
        } else if let startedAt = preciseStartedAt {
            acceptanceContext = .precise(startedAt: startedAt)
        } else if !isPassiveLowPowerDelivery {
            acceptanceContext = .live
        } else {
            ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
            acceptanceContext = .passiveLowPower(
                enabledAt: lowPowerMonitoringEnabledAt ?? now,
                lastPersistedAt: localDeviceLastPersistedTimestamp(notAfter: now)
            )
        }
        let plan = LocationUpdateBatch.plan(
            samples: samples,
            relativeTo: now,
            isTimedRecording: isTimedRecording,
            hadPendingRefinement: wasRefinementRequest,
            acceptanceContext: acceptanceContext
        )
        let points = isAdvancingStagedCapture ? stagedReplayPoints : plan.points
        // Standard updates may initially contain only cached/invalid fixes.
        // Keep the bounded session alive for a fresh, durable observation.
        guard !points.isEmpty || !delayedPassivePoints.isEmpty else { return [] }

        if lastError != Self.automaticGPXForegroundFallbackMessage,
           lastError != Self.automaticGPXSettingsMessage,
           lastError != Self.backgroundLocationUnavailableMessage,
           lastError != Self.preciseLocationRequiredMessage {
            lastError = nil
        }
        if !isTimedRecording, !requestingRefinement {
            restoreLowPowerConfiguration()
        }

        var changedPoints: [LocationPoint] = []
        var replacedPoints: [LocationPoint] = []
        var stationaryChanges: [LocationPoint] = []
        var captureChangedPoints: [LocationPoint] = []
        var acceptedObservations: [LocationPoint] = []
        var replaceableLocalPointID = lastLocalAnchorPointID
        for point in delayedPassivePoints {
            guard LocationPointRecordingPolicy.shouldPersist(
                point, isTimedRecording: false, isPassiveLowPowerDelivery: true,
                wasRefinementRequest: false
            ) else { continue }
            // Eligible delayed passive events are measured history, not the
            // current request's candidate. Keep their own event timestamps.
            if let mutation = persistObservation(point, stationaryChanges: &stationaryChanges, append: {
                store.appendLowPowerEventMutation(
                    point,
                    stationaryIntervals: $0,
                    replaceableLocalPointID: replaceableLocalPointID,
                    restrictsInPlaceReplacementToLocalPoint: true
                )
            }) {
                changedPoints.append(mutation.committed)
                if mutation.committed.source.isLocalDeviceObservation {
                    replaceableLocalPointID = mutation.committed.id
                }
                if let replaced = mutation.replaced { replacedPoints.append(replaced) }
            }
        }
        let isUnsharedPassiveRefinement = !isTimedRecording
            && wasRefinementRequest
            && oneShotWaiters.isEmpty
            && preciseCaptureHasLowPowerOwner
        var hasUnpersistedCoarseCandidate = false
        for point in points {
            if isTimedRecording, point.horizontalAccuracy > 50, !isAdvancingStagedCapture {
                beginContinuousAccuracyWindowIfNeeded(at: now)
            }
            guard LocationPointRecordingPolicy.shouldPersist(
                point,
                isTimedRecording: isTimedRecording,
                isPassiveLowPowerDelivery: isPassiveLowPowerDelivery,
                wasRefinementRequest: wasRefinementRequest
            ) else {
                if point.hasValidCoordinate, point.horizontalAccuracy.isFinite,
                   point.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters {
                    if rejectedStagedObservation.map({ point.timestamp >= $0.timestamp }) ?? true {
                        rejectedStagedObservation = point
                    }
                }
                hasUnpersistedCoarseCandidate = true
                continue
            }
            let stagedStart = preciseStartedAt ?? continuousAccuracyWindowStartedAt ?? now
            // Passive low-power callbacks (significant-change) and their
            // unshared background refinements run inside short system wakes
            // where iOS may suspend before a 4–12 s staged timer fires. Persist
            // valid <=1000 m fixes immediately; any better fix arriving within
            // the bounded window replaces them in place while keeping one UUID.
            guard isPassiveLowPowerDelivery || isUnsharedPassiveRefinement || LocationCaptureAccuracyPolicy.accepts(
                point, startedAt: stagedStart, now: now,
                atDeadline: allowsFinalStagedAdmission,
                minimumElapsed: stagedMinimumElapsed
            ) else {
                if !isAdvancingStagedCapture { bufferStagedObservation(point) }
                hasUnpersistedCoarseCandidate = true
                continue
            }
            let pointToPersist: LocationPoint
            if !isTimedRecording, wasRefinementRequest, point.source == .significantChange {
                // Multi-sample callbacks during a manual or bounded precise
                // request can deliver an admitted earlier fix ahead of a coarse
                // trailing sample. Persist it as `.refinedGPS` so subsequent
                // passive low-power events can never replace it in place.
                pointToPersist = LocationPoint(
                    id: point.id,
                    timestamp: point.timestamp,
                    latitude: point.latitude,
                    longitude: point.longitude,
                    altitude: point.measuredAltitude,
                    horizontalAccuracy: point.horizontalAccuracy,
                    source: .refinedGPS,
                    needsUpload: point.needsUpload
                )
            } else {
                pointToPersist = point
            }
            acceptedObservations.append(pointToPersist)
            if !isTimedRecording, wasRefinementRequest,
               !shouldPersistBoundedPreciseObservation(pointToPersist, at: now) {
                continue
            }
            let mutation = persistObservation(pointToPersist, stationaryChanges: &stationaryChanges) { intervals in
                if isUnsharedPassiveRefinement {
                    return store.appendOrReplacePassiveRefinementMutation(
                        pointToPersist,
                        replacingCoarsePointID: activePassiveRefinementCoarsePointID,
                        stationaryIntervals: intervals
                    )
                } else if let requestedAt = isTimedRecording ? timedCapture.startedAt : preciseStartedAt,
                   LocationUpdateBatch.isFreshObservation(
                       pointToPersist, requestedAt: requestedAt, responseAt: now
                   ) {
                    return store.appendLiveObservationMutation(
                        pointToPersist, requestedAt: requestedAt, responseAt: now, stationaryIntervals: intervals
                    )
                } else if isPassiveLowPowerDelivery {
                    return store.appendLowPowerEventMutation(
                        pointToPersist,
                        stationaryIntervals: intervals,
                        replaceableLocalPointID: replaceableLocalPointID,
                        restrictsInPlaceReplacementToLocalPoint: true
                    )
                } else {
                    return store.appendMutation(pointToPersist, stationaryIntervals: intervals)
                }
            }
            if let mutation {
                changedPoints.append(mutation.committed)
                captureChangedPoints.append(mutation.committed)
                if mutation.committed.source.isLocalDeviceObservation {
                    replaceableLocalPointID = mutation.committed.id
                }
                if isUnsharedPassiveRefinement {
                    if mutation.committed.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0) {
                        activePassiveRefinementCoarsePointID = mutation.committed.id
                    } else {
                        activePassiveRefinementCoarsePointID = nil
                    }
                }
                if isTimedRecording { rememberContinuousObservation(mutation.committed) }
                if !isTimedRecording, wasRefinementRequest {
                    if bestPreciseObservation.map({
                        mutation.committed.horizontalAccuracy < $0.horizontalAccuracy
                            || (mutation.committed.horizontalAccuracy == $0.horizontalAccuracy
                                && mutation.committed.timestamp > $0.timestamp)
                    }) ?? true {
                        bestPreciseObservation = mutation.committed
                    }
                    rememberOneShotObservations([mutation.committed], responseAt: now)
                }
                if let replaced = mutation.replaced { replacedPoints.append(replaced) }
            } else if wasRefinementRequest, let requestedAt = preciseStartedAt {
                do {
                    // Deduplication is not a failed capture when this actual
                    // fresh callback exactly matches a still-durable row.
                    if let persisted = try store.persistedObservation(
                        matching: pointToPersist, requestedAt: requestedAt, responseAt: now
                    ) {
                        captureChangedPoints.append(persisted)
                        if isTimedRecording { rememberContinuousObservation(persisted) }
                        rememberOneShotObservations([persisted], responseAt: now)
                    } else if hadManualGPXOwner, let error = store.persistenceError {
                        lastError = error
                    }
                } catch {
                    if hadManualGPXOwner {
                        lastError = L10n.text("无法确认新位置已保存，请稍后重试。")
                    }
                }
            }
        }

        let willRequestPassiveRefinement = LowPowerRefinementPolicy.shouldRequest(
            coarsePlanRequested: plan.shouldRequestRefinement,
            persistedPointCount: changedPoints.count,
            hasUnpersistedCoarseCandidate: hasUnpersistedCoarseCandidate
        )
        let defersNoticeForActivePassiveRefinement = isUnsharedPassiveRefinement
            && preciseCapture.progress(
                afterPersisting: captureChangedPoints,
                at: now,
                hasOutstandingRequests: !oneShotWaiters.isEmpty
            ) == .waiting
        let defersPassiveApproximateNotice = willRequestPassiveRefinement
            || defersNoticeForActivePassiveRefinement
        if defersPassiveApproximateNotice {
            if let coarseSaved = captureChangedPoints.last(where: { $0.isApproximateLocation }) {
                deferredPassiveApproximateObservation = coarseSaved
            }
        }
        if captureChangedPoints.contains(where: { !$0.isApproximateLocation }) {
            deferredPassiveApproximateObservation = nil
        }
        for observation in acceptedObservations {
            let saved = captureChangedPoints.contains {
                $0.timestamp == observation.timestamp && $0.latitude == observation.latitude
                    && $0.longitude == observation.longitude && $0.horizontalAccuracy == observation.horizontalAccuracy
            }
            observeLocationAccuracy(
                observation, isPersisted: saved,
                presentsApproximateNotice: !hadManualGPXOwner && !defersPassiveApproximateNotice
            )
        }
        for committed in changedPoints where committed.source.isLocalDeviceObservation {
            recordLocalDeviceAnchor(committed)
        }
        if isRecording, let latestObserved = changedPoints.last(where: { $0.source.isLocalDeviceObservation }) {
            setPendingInitialLowPowerCapture(false)
            if !isTimedRecording {
                syncLowPowerDepartureGeofence(using: latestObserved)
            }
        }
        if isTimedRecording, !captureChangedPoints.isEmpty,
           captureChangedPoints.contains(where: { $0.horizontalAccuracy <= 50 }) {
            continuousAccuracyPhaseTask?.cancel()
            continuousAccuracyPhaseTask = nil
            continuousAccuracyWindowStartedAt = nil
            stagedObservations.removeAll { $0.source == .timedGPS }
            manager.distanceFilter = timedRecordingDistanceFilterMeters
        }
        let didPersistInitialTimedObservation = isTimedRecording
            && timedCapture.didPersist(captureChangedPoints, at: runtime.now())
        if didPersistInitialTimedObservation {
            manager.distanceFilter = timedRecordingDistanceFilterMeters
        }

        // A coarse significant-change event gets one bounded precise session.
        // Its own poor fixes cannot start or extend another session.
        if willRequestPassiveRefinement {
            hasDeferredGPXMutationForRefinement = !changedPoints.isEmpty || !stationaryChanges.isEmpty
            let coarseTargetID = changedPoints.last(where: {
                $0.source.isLocalDeviceObservation
                    && $0.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0)
            })?.id
            beginPreciseCapture(isLowPowerEvent: true, replacingCoarsePointID: coarseTargetID)
        }

        // A Core Location callback is not enough: each coalesced request counts
        // only when a point sampled for that request reached durable storage.
        // Passive history has its own acceptance context. It must not advance
        // the automatic GPX interval as though it were a current fix.
        let persistenceCompletedAt = runtime.now()
        let didCompleteManualGPXCapture: Bool
        if allowsFinalStagedAdmission || preciseCapture.progress(
            afterPersisting: [], at: persistenceCompletedAt,
            hasOutstandingRequests: !oneShotWaiters.isEmpty
        ) != .timedOut {
            didCompleteManualGPXCapture = completeOneShotRequests(
                afterPersisting: captureChangedPoints,
                responseAt: persistenceCompletedAt
            )
        } else {
            didCompleteManualGPXCapture = false
        }

        if !changedPoints.isEmpty || !stationaryChanges.isEmpty {
            // Intermediate fixes belong to the manual action as well. Its
            // button performs the GPX write before requesting synchronization.
            let manualOwnsMutations = hasActiveManualGPXOneShot || didCompleteManualGPXCapture
            if manualOwnsMutations, !didCompleteManualGPXCapture {
                deferredManualPublicationContext = (store.storageMode, store.activeCloudAccountScope)
            }
            handlePersistedLocationMutations(
                changedPoints + stationaryChanges,
                replacing: replacedPoints,
                exportGPXImmediately: !manualOwnsMutations
                    && !plan.shouldRequestRefinement
                    && (isTimedRecording || !runtime.scheduledRefreshInProgress()),
                startSyncImmediately: !manualOwnsMutations,
                requiringAutomaticGPXSchedule: !isTimedRecording,
                ignoringGPXRetryAfter: didPersistInitialTimedObservation,
                presentsApproximateNotice: !manualOwnsMutations && !defersPassiveApproximateNotice
            )
        }

        if wasRefinementRequest {
            switch preciseCapture.progress(
                afterPersisting: captureChangedPoints,
                at: persistenceCompletedAt,
                hasOutstandingRequests: !oneShotWaiters.isEmpty
            ) {
            case .succeeded:
                finishPreciseCapture()
            case .timedOut:
                finishPreciseCapture(allowDeadlineFallback: true)
            case .waiting, .idle:
                break
            }
        }

        if timedRecordingEndsAt == nil, !requestingRefinement {
            startServicesIfAuthorized()
        }
        return changedPoints
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard runtime.supportsLocationCapture else { return }
        switch locationRelaunchEventDisposition() {
        case .buffer:
            bufferedLocationRelaunchEvent = .visit(visit)
            return
        case .discard:
            return
        case .process:
            processVisit(visit)
        }
    }

    private func processVisit(_ visit: CLVisit) {
        refreshCurrentLocationAuthorization()
        guard requireActivePurchaseAccess(), isRecording else { return }

        let coordinate = visit.coordinate
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }

        let now = runtime.now()
        ensureLowPowerMonitoringEnabledAt(now: now, isNewUserOptIn: false)
        let enabledAt = lowPowerMonitoringEnabledAt ?? now
        var changedPoints: [LocationPoint] = []
        var replacedPoints: [LocationPoint] = []
        var stationaryChanges: [LocationPoint] = []
        var hasUnpersistedCoarseCandidate = false
        var hasApproximateCandidate = false
        var geofenceAnchorCandidate: LocationPoint?
        if visit.arrivalDate != .distantPast,
           PassiveLocationSamplePolicy.acceptsVisit(
                timestamp: visit.arrivalDate,
                now: now,
                enabledAt: enabledAt
           ) {
            let point = LocationPoint(
                timestamp: visit.arrivalDate,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                altitude: nil,
                horizontalAccuracy: visit.horizontalAccuracy,
                source: .visitArrival
            )
            if !LocationPointRecordingPolicy.shouldPersist(
                point, isTimedRecording: false, isPassiveLowPowerDelivery: true,
                wasRefinementRequest: false
            ) {
                if point.hasValidCoordinate, point.horizontalAccuracy.isFinite,
                   point.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
                   rejectedStagedObservation.map({ point.timestamp >= $0.timestamp }) ?? true {
                    rejectedStagedObservation = point
                }
                hasUnpersistedCoarseCandidate = true
            } else if let mutation = persistObservation(point, stationaryChanges: &stationaryChanges, append: {
                store.appendLowPowerEventMutation(
                    point,
                    stationaryIntervals: $0,
                    replaceableLocalPointID: lastLocalAnchorPointID,
                    restrictsInPlaceReplacementToLocalPoint: true
                )
            }) {
                hasApproximateCandidate = hasApproximateCandidate || mutation.committed.horizontalAccuracy > 50
                changedPoints.append(mutation.committed)
                geofenceAnchorCandidate = mutation.committed
                if let replaced = mutation.replaced { replacedPoints.append(replaced) }
            }
        }
        if visit.departureDate != .distantFuture,
           PassiveLocationSamplePolicy.acceptsVisit(
                timestamp: visit.departureDate,
                now: now,
                enabledAt: enabledAt
           ) {
            let point = LocationPoint(
                timestamp: visit.departureDate,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                altitude: nil,
                horizontalAccuracy: visit.horizontalAccuracy,
                source: .visitDeparture
            )
            if !LocationPointRecordingPolicy.shouldPersist(
                point, isTimedRecording: false, isPassiveLowPowerDelivery: true,
                wasRefinementRequest: false
            ) {
                if point.hasValidCoordinate, point.horizontalAccuracy.isFinite,
                   point.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
                   rejectedStagedObservation.map({ point.timestamp >= $0.timestamp }) ?? true {
                    rejectedStagedObservation = point
                }
                hasUnpersistedCoarseCandidate = true
            } else if let mutation = persistObservation(point, stationaryChanges: &stationaryChanges, append: {
                store.appendLowPowerEventMutation(
                    point,
                    stationaryIntervals: $0,
                    replaceableLocalPointID: changedPoints.last?.id ?? lastLocalAnchorPointID,
                    restrictsInPlaceReplacementToLocalPoint: true
                )
            }) {
                hasApproximateCandidate = hasApproximateCandidate || mutation.committed.horizontalAccuracy > 50
                changedPoints.append(mutation.committed)
                geofenceAnchorCandidate = mutation.committed
                if let replaced = mutation.replaced { replacedPoints.append(replaced) }
            }
        }
        for committed in changedPoints where committed.source.isLocalDeviceObservation {
            recordLocalDeviceAnchor(committed)
        }
        if !changedPoints.isEmpty {
            setPendingInitialLowPowerCapture(false)
        }
        if let geofenceAnchorCandidate, timedRecordingEndsAt == nil {
            syncLowPowerDepartureGeofence(using: geofenceAnchorCandidate)
        }

        // Persist valid <=1000 m visits immediately so brief background wakes
        // never drop them, then start one bounded refinement attempt.
        let startsRefinement = timedRecordingEndsAt == nil
            && (hasUnpersistedCoarseCandidate || hasApproximateCandidate)
        if startsRefinement {
            if let coarseVisit = changedPoints.last(where: { $0.isApproximateLocation }) {
                deferredPassiveApproximateObservation = coarseVisit
            }
            hasDeferredGPXMutationForRefinement = hasDeferredGPXMutationForRefinement
                || !changedPoints.isEmpty || !stationaryChanges.isEmpty
            let coarseTargetID = changedPoints.last(where: {
                $0.source.isLocalDeviceObservation
                    && $0.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0)
            })?.id
            beginPreciseCapture(isLowPowerEvent: true, replacingCoarsePointID: coarseTargetID)
        }

        if !changedPoints.isEmpty || !stationaryChanges.isEmpty {
            handlePersistedLocationMutations(
                changedPoints + stationaryChanges,
                replacing: replacedPoints,
                exportGPXImmediately:
                    !runtime.scheduledRefreshInProgress(),
                presentsApproximateNotice: !startsRefinement
            )
        }
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard runtime.supportsLocationCapture,
              region.identifier == LowPowerDepartureRegionPolicy.regionIdentifier else { return }
        let circularRegion = region as? CLCircularRegion
        switch locationRelaunchEventDisposition() {
        case .buffer:
            bufferedLocationRelaunchEvent = .regionExit(circularRegion)
            return
        case .discard:
            return
        case .process:
            processDepartureRegionExit(exitedRegion: circularRegion)
        }
    }

    func locationManager(
        _ manager: CLLocationManager,
        monitoringDidFailFor region: CLRegion?,
        withError error: Error
    ) {
        // Transient geofence errors do not disable significant-change or visit
        // monitoring, so avoid overwriting actionable permission guidance, but
        // schedule a bounded re-registration on the next sync opportunity.
        if region == nil || region?.identifier == LowPowerDepartureRegionPolicy.regionIdentifier {
            departureGeofenceNeedsRetry = true
        }
    }

    private func processDepartureRegionExit(exitedRegion: CLCircularRegion?) {
        refreshCurrentLocationAuthorization()
        guard requireActivePurchaseAccess(),
              isRecording,
              authorizationStatus == .authorizedAlways else { return }
        let now = runtime.now()
        var persistedFreshPostExitPrecise = false
        if let circularRegion = exitedRegion,
           let current = manager.location,
           current.timestamp.timeIntervalSince1970.isFinite,
           abs(now.timeIntervalSince(current.timestamp)) <= 60,
           current.horizontalAccuracy.isFinite,
           current.horizontalAccuracy >= 0,
           current.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
           !circularRegion.contains(current.coordinate) {
            let persistedObservations = processLocationUpdates([current])
            let age = now.timeIntervalSince(current.timestamp)
            if persistedObservations.contains(where: {
                $0.source.isLocalDeviceObservation
                    && $0.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0)
            }),
               age >= -LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew,
               age <= 15 {
                persistedFreshPostExitPrecise = true
            }
        }
        if !persistedFreshPostExitPrecise,
           timedRecordingEndsAt == nil {
            // Persist a pending anchor intent so an indoor/timeout failure
            // after leaving the departure geofence retries on the next
            // foreground open or BGAppRefresh instead of leaving the stale
            // home geofence stranded until another SLC/Visit arrives.
            setPendingInitialLowPowerCapture(true)
            if accuracyAuthorization == .fullAccuracy,
               !requestingRefinement {
                lastAutomaticForegroundAnchorAttemptAt = now
                beginPreciseCapture(isLowPowerEvent: true)
            }
        }
    }

    /// Snapshot the old cadence before the observed point can advance it.
    /// Storage decides against that original history and commits the real
    /// observation and its preceding inferred intervals in one transaction.
    private func persistObservation(
        _ point: LocationPoint,
        stationaryChanges: inout [LocationPoint],
        append: ([LocationPoint]) -> TrackStore.LocalPointMutation?
    ) -> TrackStore.LocalPointMutation? {
        let candidates = StationaryCarryForwardPolicy.points(
            from: store.latestPoint(notAfter: point.timestamp),
            through: point.timestamp,
            intervalSeconds: runtime.stationaryIntervalSeconds(),
            isEnabled: isRecording,
            notBefore: lowPowerMonitoringEnabledAt
        )
        let mutation = append(candidates)
        // A deduplicated observation may still commit stationary history;
        // a rolled-back transaction contributes neither kind of record.
        stationaryChanges += store.currentVersions(of: candidates)
        return mutation
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard runtime.supportsLocationCapture else { return }
        refreshCurrentLocationAuthorization()
        if let scheduledBackgroundManager,
           manager === scheduledBackgroundManager {
            if let locationError = error as? CLError,
               locationError.code == .locationUnknown {
                scheduleScheduledLocationWake()
                return
            }
            lastError = error.localizedDescription
            scheduleScheduledLocationWake()
            return
        }
        if purchaseAccess == .allowed,
           !runtime.hasFullAccess() {
            reconcilePurchaseAccess(hasFullAccess: false)
        }
        let hasPaidAccess = purchaseAccess == .allowed
            && runtime.hasFullAccess()
        guard hasActiveCapturePurpose,
              hasPaidAccess || hasActiveManualGPXOneShot else { return }

        if let locationError = error as? CLError, locationError.code == .locationUnknown {
            // A temporary failure does not terminate standard location
            // updates. The existing fixed deadline still caps the session.
            if !requestingRefinement {
                startServicesIfAuthorized()
            }
            return
        }
        lastError = error.localizedDescription
        finishPreciseCapture()
    }

    private func flushDeferredGPXMutationAfterRefinement() {
        guard hasDeferredGPXMutationForRefinement else { return }
        hasDeferredGPXMutationForRefinement = false
        guard runtime.observeMutations == nil,
              !runtime.scheduledRefreshInProgress(),
              runtime.automaticGPXEnabled() || isRecording,
              runtime.hasFullAccess() else { return }
        _ = DailyGPXExportService.shared.scheduleImmediateMutationExport()
        runtime.scheduleBackgroundWork()
    }

    /// Record durable GPX and upload work synchronously. Automatic captures
    /// start the cloud worker immediately; a manual capture lets the button
    /// finish its GPX write before requesting synchronization.
    private func handlePersistedLocationMutations(
        _ points: [LocationPoint],
        replacing replacedPoints: [LocationPoint] = [],
        exportGPXImmediately: Bool,
        startSyncImmediately: Bool = true,
        requiringAutomaticGPXSchedule: Bool = true,
        ignoringGPXRetryAfter: Bool = false,
        presentsApproximateNotice: Bool = true
    ) {
        let points = store.currentVersions(of: points)
        // A system batch can contain a recovery followed by another poor fix.
        // Process both transitions without allowing delayed history to rewind them.
        let observations = points.filter { $0.source != .stationaryInterval }
            .sorted {
                $0.timestamp == $1.timestamp
                    ? $0.horizontalAccuracy > $1.horizontalAccuracy
                    : $0.timestamp < $1.timestamp
            }
        for observation in observations {
            observeLocationAccuracy(
                observation, isPersisted: true,
                presentsApproximateNotice: presentsApproximateNotice
            )
        }
        if let observeMutations = runtime.observeMutations {
            observeMutations(points, replacedPoints, exportGPXImmediately, startSyncImmediately)
            return
        }
        let dailyGPX = DailyGPXExportService.shared
        let cloud = CloudSyncService.shared
        // A same-ID refinement can move across midnight. Refresh the former
        // file as well as the new one, while CloudKit uploads only the durable
        // replacement version.
        _ = dailyGPX.noteLocationMutations(
            points + replacedPoints,
            exportImmediately: false
        )
        cloud.noteLocalMutation(
            points,
            startSyncImmediately: startSyncImmediately
        )
        if exportGPXImmediately {
            _ = dailyGPX.scheduleImmediateMutationExport(
                requiringAutomaticSchedule: requiringAutomaticGPXSchedule,
                ignoringRetryAfter: ignoringGPXRetryAfter
            )
        }
        runtime.scheduleBackgroundWork()
    }

    private func completeOneShotRequest(_ requestID: UUID, succeeded: Bool) {
        let wasManualRequest = oneShotPurposes[requestID] == .manualGPXOneShot
        let wasCancelled = oneShotCancellations[requestID]?.isCancelled == true
        let succeeded = succeeded && !wasCancelled
        if wasManualRequest {
            if succeeded {
                lastManualCapturePoint = oneShotBestObservations[requestID]
                // The manual button now owns every already-journaled mutation,
                // including work deferred by a passive capture it borrowed.
                deferredManualPublicationContext = nil
                hasDeferredGPXMutationForRefinement = false
                lastError = nil
            } else if wasCancelled {
                lastError = L10n.text("定位已取消，GPX 未更新。")
            } else if isAuthorized, accuracyAuthorization == .reducedAccuracy {
                lastError = Self.preciseLocationRequiredMessage
            } else if !isAuthorized {
                lastError = L10n.text("请在系统设置中允许 ShutterMap 访问位置。")
            } else if lastError == nil {
                lastError = oneShotObservations[requestID]?.timeoutMessage(at: runtime.now())
                    ?? L10n.text("定位超时，未取得可用的新位置，请重试。")
            }
        }
        oneShotCompletionHandlers.removeValue(forKey: requestID)?(ManualGPXCaptureResult(
            succeeded: succeeded,
            point: succeeded ? oneShotBestObservations[requestID] : nil,
            error: succeeded ? nil : lastError
        ))
        oneShotCancellations.removeValue(forKey: requestID)
        oneShotObservations.removeValue(forKey: requestID)
        oneShotTimeoutDurations.removeValue(forKey: requestID)
        oneShotDeadlines.removeValue(forKey: requestID)
        oneShotBestObservations.removeValue(forKey: requestID)
        oneShotTimeoutTasks.removeValue(forKey: requestID)?.cancel()
        oneShotRequestedAt.removeValue(forKey: requestID)
        oneShotPurposes.removeValue(forKey: requestID)
        oneShotWaiters.removeValue(forKey: requestID)?.resume(returning: succeeded)
        if !succeeded, oneShotWaiters.isEmpty {
            pendingOneShot = false
            if requestingRefinement, !preciseCaptureHasLowPowerOwner {
                finishPreciseCapture()
            }
        }
        if requestingRefinement {
            configureBoundedPreciseLocationServices()
        }
        if wasManualRequest, !succeeded {
            resumeDeferredManualPublicationIfNeeded()
        }
    }

    private func resumeDeferredManualPublicationIfNeeded() {
        guard let context = deferredManualPublicationContext,
              !hasActiveManualGPXOneShot else { return }
        deferredManualPublicationContext = nil
        let hasContinuousOwner = timedRecordingEndsAt.map { $0 > runtime.now() } ?? false
        guard context.storageMode == store.storageMode,
              context.cloudAccountScope == store.activeCloudAccountScope,
              purchaseAccess == .allowed, runtime.hasFullAccess(),
              hasContinuousOwner || isRecording || runtime.automaticGPXEnabled(),
              !runtime.scheduledRefreshInProgress() else { return }
        // Dirty GPX dates and upload demands were already recorded exactly once.
        // Resume their workers without granting another fresh-payload retry credit.
        hasDeferredGPXMutationForRefinement = false
        runtime.resumeDeferredPublication(!hasContinuousOwner)
    }

    private func completeAllOneShotRequests(succeeded: Bool) {
        let requestIDs = Array(oneShotWaiters.keys)
        for requestID in requestIDs {
            completeOneShotRequest(requestID, succeeded: succeeded)
        }
    }

    private func completeOneShotRequests(
        where predicate: (LocationCapturePurpose) -> Bool,
        succeeded: Bool
    ) {
        let requestIDs = oneShotPurposes.compactMap { requestID, purpose in
            predicate(purpose) ? requestID : nil
        }
        for requestID in requestIDs {
            completeOneShotRequest(requestID, succeeded: succeeded)
        }
    }

    private func shouldPersistBoundedPreciseObservation(_ point: LocationPoint, at now: Date) -> Bool {
        guard let best = bestPreciseObservation,
              now.timeIntervalSince(best.timestamp) <= LocationCaptureAccuracyPolicy.maximumCurrentObservationAge else {
            return true
        }
        if point.horizontalAccuracy < best.horizontalAccuracy
            || (point.horizontalAccuracy == best.horizontalAccuracy && point.timestamp > best.timestamp) {
            return true
        }
        // A later caller must obtain its own fresh observation, even if an
        // earlier caller received a more accurate fix before that caller joined.
        return oneShotWaiters.keys.contains { requestID in
            guard let requestedAt = oneShotRequestedAt[requestID],
                  let deadline = oneShotDeadlines[requestID], now < deadline,
                  LocationUpdateBatch.isFreshObservation(
                    point, requestedAt: requestedAt, responseAt: now
                  ) else { return false }
            return oneShotBestObservations[requestID].map {
                point.horizontalAccuracy < $0.horizontalAccuracy
            } ?? true
        }
    }

    private func rememberOneShotObservations(_ points: [LocationPoint], responseAt: Date) {
        for requestID in oneShotWaiters.keys {
            guard let requestedAt = oneShotRequestedAt[requestID],
                  let deadline = oneShotDeadlines[requestID],
                  responseAt < deadline || allowsFinalStagedAdmission else { continue }
            let candidates = points + (oneShotBestObservations[requestID].map { [$0] } ?? [])
            oneShotBestObservations[requestID] = LocationCaptureAccuracyPolicy.bestCurrentObservation(
                candidates, requestedAt: requestedAt, now: responseAt,
                allowsSessionFallback: true
            )
        }
    }

    /// Return manual ownership before completing waiters removes their purpose.
    /// A cached point that only satisfies an older request must still use the
    /// automatic path rather than waiting for a manual update that may fail.
    @discardableResult
    private func completeOneShotRequests(
        afterPersisting points: [LocationPoint],
        responseAt: Date
    ) -> Bool {
        var completedManualRequest = false
        rememberOneShotObservations(points, responseAt: responseAt)
        let requestIDs = Array(oneShotWaiters.keys)
        for requestID in requestIDs {
            if let purpose = oneShotPurposes[requestID], !oneShotPurposeAllowsCurrentAuthorization(purpose) {
                completeOneShotRequest(requestID, succeeded: false)
                continue
            }
            if finalStagedRequestIDs.contains(requestID) {
                let succeeded = oneShotDeadlineFallbackSucceeded(requestID)
                completedManualRequest = completedManualRequest
                    || (succeeded && oneShotPurposes[requestID] == .manualGPXOneShot)
                completeOneShotRequest(requestID, succeeded: succeeded)
                continue
            }
            if let deadline = oneShotDeadlines[requestID], responseAt >= deadline {
                completeOneShotRequestAtDeadline(requestID)
                continue
            }
            guard let requestedAt = oneShotRequestedAt[requestID] else { continue }
            let eligible = points.filter {
                LocationUpdateBatch.isFreshObservation(
                    $0, requestedAt: requestedAt, responseAt: responseAt
                )
            }
            let succeeded = LocationUpdateBatch.persistedPreciseOneShotSucceeded(
                persistedPoints: eligible, requestedAt: requestedAt, responseAt: responseAt,
                allowsSessionFallback: true, minimumElapsed: stagedMinimumElapsed
            )
            if succeeded {
                completedManualRequest = completedManualRequest
                    || (oneShotPurposes[requestID] == .manualGPXOneShot
                        && oneShotCancellations[requestID]?.isCancelled != true)
                completeOneShotRequest(requestID, succeeded: true)
            }
        }
        return completedManualRequest
    }
}

#else

@MainActor
final class LocationRecorder: ObservableObject {
    static let shared = LocationRecorder()
    static let persistedRecordingEnabled = false

    @Published private(set) var isLowPowerRecordingEnabled = false
    @Published private(set) var isRecording = false
    @Published private(set) var timedRecordingEndsAt: Date?
    @Published private(set) var lastError: String?

    private init() {}
    func reconcilePurchaseAccess(hasFullAccess: Bool) {}
    func requestManualGPXLocationAndWait(timeout: TimeInterval = 12) async -> Bool {
        true
    }
    func startTimedRecording(for duration: TimeInterval) {}
    func updateTimedRecordingDuration(for duration: TimeInterval) {}
    func stopTimedRecording() {}
}

#endif
