import Foundation

enum GPXLocationCaptureContext: Equatable, Sendable {
    case foreground
    case background
}

enum GPXLocationAuthorization: Equatable, Sendable {
    case unavailable
    case whenInUse
    case always
}

enum LocationCapturePurpose: Equatable, Sendable {
    case manualGPXOneShot
    case automaticGPXOneShot(GPXLocationCaptureContext)
    case allDayLowPower
    case continuousRecording
}

enum LocationCaptureEntitlementPolicy {
    /// Manual GPX is the only capture that remains available without the paid
    /// entitlement, and only when the user starts it while the app is active.
    /// Every automatic or background-capable mode remains a paid feature.
    static func permits(
        _ purpose: LocationCapturePurpose,
        hasFullAccess: Bool,
        isForeground: Bool
    ) -> Bool {
        switch purpose {
        case .manualGPXOneShot:
            return isForeground
        case .automaticGPXOneShot, .allDayLowPower, .continuousRecording:
            return hasFullAccess
        }
    }

    static func survivesPurchaseAccessLoss(
        _ purpose: LocationCapturePurpose
    ) -> Bool {
        purpose == .manualGPXOneShot
    }

    static func allowsBackgroundLocationUpdates(
        for purpose: LocationCapturePurpose,
        authorization: GPXLocationAuthorization,
        hasFullAccess: Bool
    ) -> Bool {
        guard hasFullAccess else { return false }
        // A user-started continuous session stays visibly in use in the
        // background. Passive wake/relaunch still requires Always access.
        if purpose == .continuousRecording {
            return authorization == .whenInUse || authorization == .always
        }
        guard authorization == .always else { return false }
        switch purpose {
        case .automaticGPXOneShot(.background), .continuousRecording:
            return true
        case .allDayLowPower:
            return true
        case .manualGPXOneShot,
             .automaticGPXOneShot(.foreground):
            return false
        }
    }
}

enum BackgroundLocationAvailability: Equatable, Sendable {
    case available
    case denied
    case restricted

    var permitsBackgroundExecution: Bool {
        self == .available
    }
}

enum LocationLaunchPreparationPolicy {
    static func shouldPrepareForLocationRelaunch(
        wasLaunchedForLocationEvent: Bool,
        persistedRecordingEnabled: Bool
    ) -> Bool {
        wasLaunchedForLocationEvent && persistedRecordingEnabled
    }
}

enum LocationRelaunchEntitlementState: Equatable, Sendable {
    case unresolved
    case allowed
    case denied
}

enum LocationRelaunchEventDisposition: Equatable, Sendable {
    case buffer
    case process
    case discard
}

enum LocationRelaunchBufferedEventResolution: Equatable, Sendable {
    case keep
    case drain
    case discard
}

enum LocationRelaunchEventPolicy {
    /// A location launch can beat StoreKit receipt reconciliation. Retain at
    /// most the first delivered event while access is unresolved, then either
    /// drain it after an allowed result or discard it after a denied result.
    static func disposition(
        isPreparedForLocationRelaunch: Bool,
        entitlement: LocationRelaunchEntitlementState,
        alreadyBufferedFirstEvent: Bool
    ) -> LocationRelaunchEventDisposition {
        switch entitlement {
        case .allowed:
            return .process
        case .denied:
            return .discard
        case .unresolved:
            guard isPreparedForLocationRelaunch,
                  !alreadyBufferedFirstEvent else {
                return .discard
            }
            return .buffer
        }
    }

    static func bufferedEventResolution(
        for entitlement: LocationRelaunchEntitlementState
    ) -> LocationRelaunchBufferedEventResolution {
        switch entitlement {
        case .unresolved: .keep
        case .allowed: .drain
        case .denied: .discard
        }
    }
}

enum GPXLocationCapturePolicy {
    static func permits(
        _ authorization: GPXLocationAuthorization,
        in context: GPXLocationCaptureContext
    ) -> Bool {
        switch (context, authorization) {
        case (.foreground, .whenInUse), (.foreground, .always), (.background, .always):
            true
        case (.foreground, .unavailable),
             (.background, .unavailable),
             (.background, .whenInUse):
            false
        }
    }
}

enum AllDayLowPowerRecordingPolicy {
    /// Core Location significant-change and visit monitoring run on system
    /// location wakes and require Always authorization rather than Background
    /// App Refresh. Turning off Background App Refresh or enabling Low Power
    /// Mode defers BGAppRefreshTask catch-up, not movement/visit monitoring.
    static func canRunInBackground(
        with authorization: GPXLocationAuthorization,
        availability: BackgroundLocationAvailability = .available
    ) -> Bool {
        authorization == .always
    }

    static func services(
        enabled: Bool,
        authorization: GPXLocationAuthorization,
        availability: BackgroundLocationAvailability = .available
    ) -> AllDayLowPowerServices {
        guard enabled,
              canRunInBackground(
                with: authorization,
                availability: availability
              ) else {
            return .stopped
        }
        return .backgroundLowPower
    }
}

struct AllDayLowPowerServices: Equatable, Sendable {
    let standardLocationUpdates: Bool
    let significantLocationChanges: Bool
    let visits: Bool
    let departureRegionMonitoring: Bool
    let allowsAutomaticPausing: Bool
    let allowsBackgroundLocationUpdates: Bool

    static let stopped = AllDayLowPowerServices(
        standardLocationUpdates: false,
        significantLocationChanges: false,
        visits: false,
        departureRegionMonitoring: false,
        allowsAutomaticPausing: true,
        allowsBackgroundLocationUpdates: false
    )
    static let backgroundLowPower = AllDayLowPowerServices(
        // Match the low-power diary model: let iOS wake the app for meaningful
        // movement (significant changes or exiting a dynamic departure fence)
        // or visits, then briefly refine that event if needed. Standard updates
        // stay off while stationary, while keeping background delivery enabled
        // up front so a background wake can acquire a bounded fix reliably.
        standardLocationUpdates: false,
        significantLocationChanges: true,
        visits: true,
        departureRegionMonitoring: true,
        allowsAutomaticPausing: true,
        allowsBackgroundLocationUpdates: true
    )
}

enum LowPowerDepartureRegionPolicy {
    static let regionIdentifier = AppIdentity.lowPowerDepartureRegionID
    static let minimumRadiusMeters = 200.0
    static let maximumRadiusMeters = 500.0
    static let recenterDistanceMeters = 50.0
    static let radiusChangeToleranceMeters = 50.0

    struct RegionSpec: Equatable, Sendable {
        let latitude: Double
        let longitude: Double
        let radiusMeters: Double
    }

    static func targetRadius(
        forHorizontalAccuracy accuracy: Double,
        maximumSupportedDistance: Double
    ) -> Double {
        let upperBound: Double
        if maximumSupportedDistance.isFinite && maximumSupportedDistance > 0 {
            upperBound = min(maximumRadiusMeters, maximumSupportedDistance)
        } else {
            upperBound = maximumRadiusMeters
        }
        let lowerBound = min(minimumRadiusMeters, upperBound)
        let adaptive = accuracy.isFinite && accuracy > 0
            ? max(lowerBound, accuracy + 100.0)
            : lowerBound
        return min(upperBound, max(lowerBound, adaptive))
    }

    static func updatedRegion(
        for anchor: LocationPoint,
        existingCenter: (latitude: Double, longitude: Double)?,
        existingRadius: Double?,
        maximumSupportedDistance: Double
    ) -> RegionSpec? {
        guard anchor.hasValidCoordinate,
              anchor.canBeWrittenToGPX,
              anchor.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters else {
            return nil
        }
        let radius = targetRadius(
            forHorizontalAccuracy: anchor.horizontalAccuracy,
            maximumSupportedDistance: maximumSupportedDistance
        )
        if let existingCenter, let existingRadius, existingRadius.isFinite {
            let existingPoint = LocationPoint(
                timestamp: anchor.timestamp,
                latitude: existingCenter.latitude,
                longitude: existingCenter.longitude,
                horizontalAccuracy: 0,
                source: .refinedGPS
            )
            let moved = existingPoint.distance(to: anchor)
            if moved.isFinite, moved < recenterDistanceMeters,
               abs(existingRadius - radius) < radiusChangeToleranceMeters {
                return nil
            }
        }
        return RegionSpec(
            latitude: anchor.latitude,
            longitude: anchor.longitude,
            radiusMeters: radius
        )
    }
}

struct ScheduledLocationBackgroundServices: Equatable, Sendable {
    let standardLocationUpdates: Bool
    let allowsBackgroundUpdates: Bool
    let allowsAutomaticPausing: Bool
    let persistsMaintenanceLocations: Bool

    static let stopped = ScheduledLocationBackgroundServices(
        standardLocationUpdates: false,
        allowsBackgroundUpdates: false,
        allowsAutomaticPausing: true,
        persistsMaintenanceLocations: false
    )

    static let reducedAccuracyMaintenance = ScheduledLocationBackgroundServices(
        standardLocationUpdates: true,
        allowsBackgroundUpdates: true,
        // Pausing would defeat the purpose of scheduled capture while the phone
        // remains stationary. Accuracy is reduced instead to limit power use.
        allowsAutomaticPausing: false,
        // Maintenance callbacks only keep the legitimate location session
        // active and check the due date. They are never GPX observations.
        persistsMaintenanceLocations: false
    )
}

enum ScheduledLocationBackgroundPolicy {
    static func services(
        enabled: Bool,
        hasFullAccess: Bool,
        authorization: GPXLocationAuthorization,
        availability: BackgroundLocationAvailability
    ) -> ScheduledLocationBackgroundServices {
        guard enabled,
              hasFullAccess,
              authorization == .always,
              availability.permitsBackgroundExecution else {
            return .stopped
        }
        return .reducedAccuracyMaintenance
    }
}

enum ScheduledLocationWakePolicy {
    /// Prevents a due-date race from turning into a tight loop while another
    /// Cloud/GPX refresh is already completing on the main actor. A bounded
    /// sleep also keeps an invalid or far-future persisted date from trapping
    /// when the recorder converts seconds to UInt64 nanoseconds. This timer
    /// only rechecks the original due date; it never makes a capture due early.
    static func delay(
        until date: Date,
        now: Date,
        minimumDelay: TimeInterval = 1
    ) -> TimeInterval {
        let maximumDelay: TimeInterval = 24 * 60 * 60
        let minimum = minimumDelay.isFinite
            ? min(max(minimumDelay, 1), maximumDelay) : 1
        let remaining = date.timeIntervalSince(now)
        guard remaining.isFinite else {
            return remaining == .infinity ? maximumDelay : minimum
        }
        return min(max(remaining, minimum), maximumDelay)
    }
}

enum LocationServiceModePolicy {
    struct PreciseCaptureTransition: Equatable, Sendable {
        let stopSignificantLocationChanges: Bool
        let stopVisits: Bool
        let stopDepartureRegionMonitoring: Bool
        let startStandardLocationUpdates: Bool
    }

    /// A continuous high-accuracy session must own the location manager by
    /// itself. Leaving significant-change or visit monitoring active beside
    /// standard background updates can make iOS suspend the standard stream.
    static let enteringPreciseCapture = PreciseCaptureTransition(
        stopSignificantLocationChanges: true,
        stopVisits: true,
        stopDepartureRegionMonitoring: true,
        startStandardLocationUpdates: true
    )

    /// A precise timed session or an in-flight one-shot owns the standard
    /// CLLocationManager configuration until it completes. Restoring the
    /// all-day low-power mode during either operation would silently lower
    /// accuracy and stop the precise stream.
    static func shouldStartAllDayLowPowerServices(
        hasActiveTimedRecording: Bool,
        hasActiveOneShotRefinement: Bool
    ) -> Bool {
        !hasActiveTimedRecording && !hasActiveOneShotRefinement
    }
}

enum GPXAutomaticAuthorizationState: Equatable, Sendable {
    case notDetermined
    case whenInUse
    case always
    case deniedOrRestricted
}

enum GPXAutomaticAuthorizationAction: Equatable, Sendable {
    case none
    case requestWhenInUse
    case requestAlways
    case showForegroundFallback
    case showSettingsGuidance
}

enum GPXAutomaticAuthorizationPolicy {
    static func action(
        automaticGPXEnabled: Bool,
        hasFullAccess: Bool,
        isForeground: Bool,
        authorization: GPXAutomaticAuthorizationState,
        didRequestWhenInUse: Bool,
        didRequestAlways: Bool
    ) -> GPXAutomaticAuthorizationAction {
        guard automaticGPXEnabled, hasFullAccess, isForeground else {
            return .none
        }
        switch authorization {
        case .notDetermined:
            return didRequestWhenInUse ? .none : .requestWhenInUse
        case .whenInUse:
            return didRequestAlways ? .showForegroundFallback : .requestAlways
        case .always:
            return .none
        case .deniedOrRestricted:
            return .showSettingsGuidance
        }
    }
}

enum LocationRecordingDurationPolicy {
    static let minimumDuration: TimeInterval = 1
    static let maximumDuration: TimeInterval = 24 * 60 * 60

    static func permits(duration: TimeInterval) -> Bool {
        duration.isFinite && (minimumDuration...maximumDuration).contains(duration)
    }

    static func stopDelayNanoseconds(until endDate: Date, now: Date) -> UInt64? {
        guard endDate.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let remaining = endDate.timeIntervalSince(now)
        guard remaining.isFinite, remaining <= maximumDuration else { return nil }
        return UInt64(max(0, remaining) * 1_000_000_000)
    }
}

enum LocationRecorderRestorePolicy {
    /// Persisted deadlines are untrusted. Keep a valid final fraction of a
    /// second, but never restore a deadline beyond a supported full session.
    static func restorableTimedRecordingEndDate(
        _ persistedEnd: Date?, now: Date
    ) -> Date? {
        guard let persistedEnd,
              persistedEnd.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let remaining = persistedEnd.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0,
              remaining <= LocationRecordingDurationPolicy.maximumDuration else { return nil }
        return persistedEnd
    }

    static func shouldActivateLocationManager(
        lowPowerRecordingEnabled: Bool,
        scheduledLocationEnabled: Bool,
        timedRecordingEndDate: Date?,
        now: Date
    ) -> Bool {
        lowPowerRecordingEnabled
            || scheduledLocationEnabled
            || restorableTimedRecordingEndDate(timedRecordingEndDate, now: now) != nil
    }
}

enum LowPowerRecordingPreferenceEvent: Equatable, Sendable {
    case userSelected(Bool)
    case serviceBecameUnavailable
}

enum LowPowerRecordingPreferencePolicy {
    /// Availability can stop the recorder, but only the user can change the
    /// persisted switch. This keeps a temporary StoreKit or authorization
    /// interruption from silently erasing an enabled all-day mode.
    static func value(
        current: Bool,
        after event: LowPowerRecordingPreferenceEvent
    ) -> Bool {
        switch event {
        case .userSelected(let enabled):
            enabled
        case .serviceBecameUnavailable:
            current
        }
    }
}

enum LowPowerMonitoringStartPolicy {
    /// New opt-ins receive the exact user-action time. For an upgraded install
    /// whose switch was already on before this timestamp existed, the newest
    /// durable point is the tightest safe lower bound; with no history there is
    /// no evidence for a narrower legacy bound.
    static func resolvedStart(
        persistedStart: Date?,
        isNewUserOptIn: Bool,
        now: Date,
        lastPersistedAt: Date?
    ) -> Date {
        if let persistedStart = PassiveLocationSamplePolicy.nonfutureTimestamp(
            persistedStart, relativeTo: now
        ) { return persistedStart }
        if isNewUserOptIn { return now }
        return PassiveLocationSamplePolicy.nonfutureTimestamp(
            lastPersistedAt, relativeTo: now
        ) ?? .distantPast
    }
}

enum LowPowerMonitoringActivationPolicy {
    struct State: Equatable, Sendable {
        let start: Date?
        let isPending: Bool
    }

    static func state(
        currentStart: Date?,
        isPending: Bool,
        isRecording: Bool,
        now: Date
    ) -> State {
        guard isPending, isRecording else {
            return State(start: currentStart, isPending: isPending)
        }
        return State(start: now, isPending: false)
    }
}

enum StationaryCarryForwardPolicy {
    /// Separate refresh paths (for example a foreground refresh racing an
    /// iCloud snapshot) can surface more than one synthetic stationary point
    /// for the same instant. Keep exactly one: the candidate that actually
    /// copies the newest point immediately before that refresh window.
    ///
    /// The shortest supported stationary interval is one minute, so a
    /// strictly sub-minute window cannot collapse separate scheduled records.
    static let duplicateRefreshWindow: TimeInterval = 60

    /// Bounds work after an unexpectedly long suspension. Retain the newest
    /// intervals; the covered duration depends on the selected cadence.
    static let maximumCatchUpPointCount = 31 * 24

    /// Creates every due timestamp from the newest durable location without
    /// starting Core Location. iOS can run the app later than the requested
    /// background date; catching up here preserves the user-selected cadence
    /// instead of recording one misleading point at the eventual wake time.
    /// These are explicitly assumed stationary points, not measured GPS fixes.
    static func points(
        from lastPoint: LocationPoint?,
        through now: Date,
        intervalSeconds: Int,
        isEnabled: Bool,
        notBefore: Date? = nil
    ) -> [LocationPoint] {
        guard isEnabled,
              let lastPoint,
              lastPoint.canBeWrittenToGPX,
              lastPoint.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters,
              lastPoint.timestamp <= now else {
            return []
        }
        let cadenceStart = max(
            lastPoint.timestamp,
            notBefore ?? lastPoint.timestamp
        )
        guard cadenceStart <= now else { return [] }
        let interval = TimeInterval(max(intervalSeconds, 60))
        guard let dueCount = Int(exactly: floor(
            now.timeIntervalSince(cadenceStart) / interval
        )), dueCount > 0 else { return [] }

        let retainedCount = min(dueCount, maximumCatchUpPointCount)
        let firstDueIndex = dueCount - retainedCount + 1
        return (firstDueIndex...dueCount).map { dueIndex in
            LocationPoint(
                timestamp: cadenceStart.addingTimeInterval(
                    TimeInterval(dueIndex) * interval
                ),
                latitude: lastPoint.latitude,
                longitude: lastPoint.longitude,
                altitude: lastPoint.measuredAltitude,
                horizontalAccuracy: lastPoint.measuredHorizontalAccuracy,
                source: .stationaryInterval
            )
        }
    }

    /// Compatibility helper for callers that only need the newest due point.
    static func point(
        from lastPoint: LocationPoint?,
        now: Date,
        intervalSeconds: Int,
        isEnabled: Bool
    ) -> LocationPoint? {
        points(
            from: lastPoint,
            through: now,
            intervalSeconds: intervalSeconds,
            isEnabled: isEnabled
        ).last
    }

    static func canonicalized(
        _ points: [LocationPoint],
        matchingSerializedGPXPrecision: Bool = false
    ) -> [LocationPoint] {
        func sameAnchor(_ lhs: LocationPoint, _ rhs: LocationPoint) -> Bool {
            if matchingSerializedGPXPrecision {
                return GPXExporter.serializedComparisonKey(for: lhs)
                    == GPXExporter.serializedComparisonKey(for: rhs)
            }
            return lhs.latitude == rhs.latitude
                && lhs.longitude == rhs.longitude
                && lhs.measuredAltitude == rhs.measuredAltitude
                && lhs.measuredHorizontalAccuracy == rhs.measuredHorizontalAccuracy
        }
        let chronological = points.sorted(by: chronologicalOrder)
        let observedTimestamps = Set(chronological.lazy
            .filter { $0.source != .stationaryInterval }.map(\.timestamp))
        var latestObservation: LocationPoint?
        let sorted = chronological.filter { point in
            guard point.source == .stationaryInterval else {
                latestObservation = point
                return true
            }
            // A measured point at this instant supersedes an inferred copy.
            if observedTimestamps.contains(point.timestamp) { return false }
            // An isolated legacy estimate has no known anchor to contradict it.
            guard let latestObservation else { return true }
            // Delayed real history can disprove an already saved stationary
            // chain. Reject its old copies until the next actual observation;
            // never move or rewrite a measured point to repair the estimate.
            return sameAnchor(point, latestObservation)
        }
        var retained: [LocationPoint] = []
        var lastRetainedEstimate: LocationPoint?
        for point in sorted {
            guard point.source == .stationaryInterval else {
                retained.append(point)
                // An actual observation starts a separate interval. Estimates
                // on opposite sides must not erase each other.
                lastRetainedEstimate = nil
                continue
            }
            if let previous = lastRetainedEstimate,
               point.timestamp.timeIntervalSince(previous.timestamp) < duplicateRefreshWindow,
               sameAnchor(point, previous) {
                continue
            }
            // Compare with the retained representative, never with a discarded
            // neighbor: offset refreshes cannot chain across legitimate minutes.
            retained.append(point)
            lastRetainedEstimate = point
        }
        return retained
    }

    private static func chronologicalOrder(
        _ lhs: LocationPoint,
        _ rhs: LocationPoint
    ) -> Bool {
        if lhs.timestamp == rhs.timestamp {
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return lhs.timestamp < rhs.timestamp
    }
}

struct GPXAutomaticRefreshSchedule: Equatable, Sendable {
    let isEnabled: Bool
    let intervalSeconds: Int
}

struct GPXSupersededPoint: Hashable, Sendable {
    let id: UUID
    let payload: String
    var legacyPayload: String? = nil

    init(id: UUID, payload: String) {
        self.id = id
        self.payload = payload
    }

    init?(entry: PendingGPXMutation) {
        guard let id = entry.supersededID, let stored = entry.supersededPayload else { return nil }
        let versions = GPXExporter.journalPayloads(stored, at: entry.timestamp)
        self.init(id: id, payload: versions.exact)
        legacyPayload = versions.legacy
    }
}

enum DailyGPXPlan {
    enum ExistingGPXFileInspection: Equatable, Sendable {
        case missing
        case invalid
        case valid([LocationPoint])
    }

    private static let duplicateTimeTolerance: TimeInterval = 2
    private static let duplicateDistanceMeters = 20.0
    private static let pendingMarkerBucketSeconds: TimeInterval = 30 * 60

    static func automaticRefreshSchedule(
        timedLocationEnabled: Bool,
        timedLocationIntervalSeconds: Int,
        lowPowerRecordingEnabled: Bool,
        stationaryUpdateIntervalSeconds: Int
    ) -> GPXAutomaticRefreshSchedule {
        var intervals: [Int] = []
        if timedLocationEnabled {
            intervals.append(max(timedLocationIntervalSeconds, 60))
        }
        if lowPowerRecordingEnabled {
            intervals.append(max(stationaryUpdateIntervalSeconds, 60))
        }
        return GPXAutomaticRefreshSchedule(
            isEnabled: !intervals.isEmpty,
            intervalSeconds: intervals.min() ?? 3_600
        )
    }

    static func compactedMutationTimestamps(_ dates: Set<Date>) -> Set<Date> {
        var extremaByBucket: [Int: (minimum: Date, maximum: Date)] = [:]
        for date in dates {
            guard date.timeIntervalSince1970.isFinite,
                  let bucket = Int(exactly: floor(
                    date.timeIntervalSince1970 / pendingMarkerBucketSeconds
                  )) else { continue }
            if let extrema = extremaByBucket[bucket] {
                extremaByBucket[bucket] = (
                    min(extrema.minimum, date),
                    max(extrema.maximum, date)
                )
            } else {
                extremaByBucket[bucket] = (date, date)
            }
        }
        return Set(extremaByBucket.values.flatMap { extrema in
            extrema.minimum == extrema.maximum
                ? [extrema.minimum]
                : [extrema.minimum, extrema.maximum]
        })
    }

    static func pendingDays(
        forMutationTimestamps timestamps: Set<Date>,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Set<Date> {
        Set(timestamps.map { calendar.startOfDay(for: $0) })
    }

    /// A first CloudKit snapshot can add points after a GPX file for the same
    /// day/week/month (or the continuous file) already exists. Missing-file
    /// reconciliation cannot detect that partial file, so inspect only the
    /// files touched by the applied remote mutations and return only points
    /// that are not already represented in a valid file.
    ///
    /// Missing files remain the responsibility of `missingGPXDays`; invalid
    /// files are deliberately skipped so reconciliation can never overwrite
    /// a document that could not be safely parsed.
    static func remoteMutationsMissingFromExistingGPX(
        _ mutations: [LocationPoint],
        inspectionsByFilename: [String: ExistingGPXFileInspection],
        grouping: GPXFileGrouping,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [LocationPoint] {
        var indexesByFilename: [String: [TimeInterval: [LocationPoint]]] = [:]
        var identitiesByFilename: [String: [UUID: LocationPoint]] = [:]
        for (filename, inspection) in inspectionsByFilename {
            guard case .valid(let points) = inspection else { continue }
            indexesByFilename[filename] = Dictionary(grouping: points, by: secondBucket)
            identitiesByFilename[filename] = Dictionary(points.map { ($0.id, $0) }, uniquingKeysWith: { old, new in
                new.horizontalAccuracy > 0 && (old.horizontalAccuracy <= 0 || new.horizontalAccuracy < old.horizontalAccuracy) ? new : old
            })
        }

        return mutations.filter { point in
            guard point.canBeWrittenToGPX else { return false }
            let filename = filename(
                for: point.timestamp,
                grouping: grouping,
                calendar: calendar
            )
            guard let existingIndex = indexesByFilename[filename] else {
                return false
            }
            if let existing = identitiesByFilename[filename]?[point.id] {
                return point.horizontalAccuracy > 0
                    && (existing.horizontalAccuracy <= 0 || point.horizontalAccuracy < existing.horizontalAccuracy)
            }
            let equivalents = equivalentPoints(to: point, in: existingIndex)
            if equivalents.count == 1, let old = equivalents.first,
               point.storageDecision(comparedTo: old) == .replace { return true }
            return equivalents.isEmpty
        }
    }

    static func scheduledLocationCaptureRequiresRetry(
        wasRequested: Bool,
        didPersistNewPoint: Bool
    ) -> Bool {
        wasRequested && !didPersistNewPoint
    }

    static func updateIsDue(
        lastSuccessfulUpdate: Date?,
        now: Date,
        intervalSeconds: Int,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard let lastSuccessfulUpdate,
              lastSuccessfulUpdate <= now,
              calendar.isDate(lastSuccessfulUpdate, inSameDayAs: now) else {
            return true
        }
        return now.timeIntervalSince(lastSuccessfulUpdate) >= TimeInterval(
            max(intervalSeconds, 60)
        )
    }

    static func nextUpdateDate(
        lastSuccessfulUpdate: Date?,
        now: Date,
        intervalSeconds: Int,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        guard !updateIsDue(
            lastSuccessfulUpdate: lastSuccessfulUpdate,
            now: now,
            intervalSeconds: intervalSeconds,
            calendar: calendar
        ), let lastSuccessfulUpdate else {
            return now
        }
        let intervalDeadline = lastSuccessfulUpdate.addingTimeInterval(
            TimeInterval(max(intervalSeconds, 60))
        )
        // updateIsDue also becomes true at the next local day boundary.
        // Schedule that earlier opportunity instead of sleeping through it;
        // calendar intervals retain DST and date-line changes correctly.
        guard let dayBoundary = calendar.dateInterval(of: .day, for: now)?.end,
              dayBoundary > now else { return intervalDeadline }
        return min(intervalDeadline, dayBoundary)
    }

    static func scheduledRefreshIsDue(
        automaticExportEnabled: Bool,
        lastSuccessfulExport: Date?,
        lastCompletedRefresh: Date?,
        retryAfter: Date?,
        ignoreRetryAfter: Bool = false,
        hasPointsToExport: Bool = false,
        now: Date,
        intervalSeconds: Int,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard automaticExportEnabled else { return false }
        // A failed file write is retried at its retry date regardless of a
        // more recent empty/cloud check. Otherwise that check can silently
        // postpone a failed GPX for the complete user-selected interval.
        if let retryAfter, !ignoreRetryAfter {
            return retryAfter <= now
        }
        // An empty scheduled check is useful only while the day is still
        // empty. As soon as the first point arrives, it must not hold that
        // point back for another interval.
        let cadenceAnchor = hasPointsToExport
            ? lastSuccessfulExport
            : later(lastSuccessfulExport, lastCompletedRefresh)
        return updateIsDue(
            lastSuccessfulUpdate: cadenceAnchor,
            now: now,
            intervalSeconds: intervalSeconds,
            calendar: calendar
        )
    }

    static func nextScheduledRefreshDate(
        automaticExportEnabled: Bool,
        lastSuccessfulExport: Date?,
        lastCompletedRefresh: Date?,
        retryAfter: Date?,
        hasPointsToExport: Bool = false,
        now: Date,
        intervalSeconds: Int,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard automaticExportEnabled else { return nil }
        if let retryAfter { return max(retryAfter, now) }
        let cadenceAnchor = hasPointsToExport
            ? lastSuccessfulExport
            : later(lastSuccessfulExport, lastCompletedRefresh)
        return nextUpdateDate(
            lastSuccessfulUpdate: cadenceAnchor,
            now: now,
            intervalSeconds: intervalSeconds,
            calendar: calendar
        )
    }

    /// The all-day low-power fallback is an inactivity timer, not a nearby-
    /// point merge window. Every successfully saved location moves the anchor;
    /// only a complete interval with no newer point permits a carry-forward.
    static func inactivityRefreshIsDue(
        isEnabled: Bool,
        lastSavedLocation: Date?,
        now: Date,
        intervalSeconds: Int,
        notBefore: Date? = nil
    ) -> Bool {
        guard isEnabled else { return false }
        guard let lastSavedLocation,
              lastSavedLocation <= now else { return false }
        let cadenceStart = max(
            lastSavedLocation,
            notBefore ?? lastSavedLocation
        )
        guard cadenceStart <= now else { return false }
        return now.timeIntervalSince(cadenceStart) >= TimeInterval(
            max(intervalSeconds, 60)
        )
    }

    static func nextInactivityRefreshDate(
        isEnabled: Bool,
        lastSavedLocation: Date?,
        now: Date,
        intervalSeconds: Int,
        notBefore: Date? = nil
    ) -> Date? {
        guard isEnabled else { return nil }
        guard let lastSavedLocation,
              lastSavedLocation <= now else { return now }
        let cadenceStart = max(
            lastSavedLocation,
            notBefore ?? lastSavedLocation
        )
        let interval = TimeInterval(max(intervalSeconds, 60))
        return max(
            cadenceStart.addingTimeInterval(interval),
            now
        )
    }

    static func currentDayPoints(
        from points: [LocationPoint],
        through date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [LocationPoint] {
        let start = calendar.startOfDay(for: date)
        return StationaryCarryForwardPolicy.canonicalized(points
            .filter {
                $0.timestamp >= start
                    && $0.timestamp <= date
                    && $0.canBeWrittenToGPX
            }
        )
    }

    static func mergedCurrentDayPoints(
        existing: [LocationPoint],
        current: [LocationPoint],
        through date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [LocationPoint] {
        let existingDay = existing
            .filter {
                calendar.isDate($0.timestamp, inSameDayAs: date)
                    && $0.canBeWrittenToGPX
            }
            .sorted { $0.timestamp < $1.timestamp }
        let currentDay = currentDayPoints(
            from: current,
            through: date,
            calendar: calendar
        )

        return StationaryCarryForwardPolicy.canonicalized(
            mergedPreservingExisting(
                existing: existingDay,
                additions: currentDay
            ),
            matchingSerializedGPXPrecision: true
        )
    }

    /// Merges one affected day's points into a weekly, monthly, or continuous
    /// GPX without removing points already written for the rest of that file.
    static func mergedFilePoints(
        existing: [LocationPoint],
        current: [LocationPoint],
        through date: Date,
        protectedExistingIDs: Set<UUID> = []
    ) -> [LocationPoint] {
        StationaryCarryForwardPolicy.canonicalized(
            mergedPreservingExisting(
                existing: existing
                    .filter(\.canBeWrittenToGPX)
                    .sorted { $0.timestamp < $1.timestamp },
                additions: current
                    .filter {
                        $0.timestamp <= date && $0.canBeWrittenToGPX
                    }
                    .sorted { $0.timestamp < $1.timestamp },
                protectedExistingIDs: protectedExistingIDs
            ),
            matchingSerializedGPXPrecision: true
        )
    }

    /// A refined or remotely revised point keeps its UUID even when its new
    /// timestamp moves it into another generated file. Retain manually added
    /// GPX points and unknown IDs, while removing only a known moved identity
    /// from its previous file before the ordinary conservative merge.
    static func mergedFilePoints(
        existing: [LocationPoint],
        current: [LocationPoint],
        through date: Date,
        filename: String,
        currentFilenameByID: [UUID: String],
        supersededPoints: [GPXSupersededPoint] = [],
        extraProtectedExistingIDs: Set<UUID> = []
    ) -> [LocationPoint] {
        let tombstonesByID = Dictionary(grouping: supersededPoints, by: \.id)
        let representedTombstoneIDs = Set(existing.map(\.id))
            .intersection(tombstonesByID.keys)
        let currentIDs = Set(current.map(\.id))
        let currentPayloadsByID: [UUID: Set<String>] = current.reduce(into: [:]) { acc, point in
            guard point.canBeWrittenToGPX, point.timestamp <= date,
                  let payload = GPXExporter.semanticPointPayloads([point]).first else { return }
            acc[point.id, default: []].insert(payload)
        }
        // New generated files retain UUIDs. When a tombstone is available,
        // require its exact former payload as well: a user-edited point that
        // kept the UUID is not silently discarded or overwritten by refinement.
        var retainedExisting: [LocationPoint] = []
        var protectedExistingIDs: Set<UUID> = extraProtectedExistingIDs
        for point in existing {
            let mappedFilename = currentFilenameByID[point.id]
            let movedToAnotherFile = mappedFilename != nil
                && mappedFilename != filename
            if let tombstones = tombstonesByID[point.id] {
                let payload = GPXExporter.semanticPointPayloads([point]).first
                let matchesTombstone = tombstones.contains(where: {
                    $0.payload == payload || ($0.legacyPayload != nil && $0.legacyPayload == payload)
                })
                if matchesTombstone
                    && (movedToAnotherFile || currentIDs.contains(point.id)) {
                    continue
                }
                let matchesCurrent = payload.map { currentPayloadsByID[point.id]?.contains($0) == true } ?? false
                if !matchesTombstone && !matchesCurrent {
                    protectedExistingIDs.insert(point.id)
                }
            } else if movedToAnotherFile {
                // A pre-journal generated GPX can still be repaired when its
                // stable UUID identifies the moved row unambiguously.
                continue
            }
            retainedExisting.append(point)
        }

        // Older generated GPX lacked UUID extensions. A journal fingerprint
        // describes the exact prior serialized point. Remove it only if both
        // the tombstone and the on-disk point are unique; a collision preserves
        // the file for manual reconciliation instead of deleting user content.
        var pendingPayloadCounts: [String: Int] = [:]
        for tombstone in supersededPoints
        where !representedTombstoneIDs.contains(tombstone.id) {
            pendingPayloadCounts[tombstone.payload, default: 0] += 1
        }
        guard !pendingPayloadCounts.isEmpty else {
            return mergedFilePoints(
                existing: retainedExisting,
                current: current,
                through: date,
                protectedExistingIDs: protectedExistingIDs
            )
        }
        let payloads = retainedExisting.map {
            GPXExporter.semanticPointPayloads([$0]).first
        }
        var existingPayloadCounts: [String: Int] = [:]
        for payload in payloads.compactMap({ $0 }) {
            existingPayloadCounts[payload, default: 0] += 1
        }
        retainedExisting = zip(retainedExisting, payloads).compactMap { point, payload in
            guard let payload,
                  currentFilenameByID[point.id] == nil,
                  pendingPayloadCounts[payload] == 1,
                  existingPayloadCounts[payload] == 1 else {
                return point
            }
            return nil
        }
        return mergedFilePoints(
            existing: retainedExisting,
            current: current,
            through: date,
            protectedExistingIDs: protectedExistingIDs
        )
    }

    /// Cleanup may delete the previous layout only after the actual files in
    /// the selected layout contain every exportable point in the current store.
    /// Compare serialized payloads because GPX rounds coordinates and omits
    /// database IDs; count duplicates rather than treating a set as complete.
    static func currentLayoutFileContains(
        expected: [LocationPoint],
        existing: [LocationPoint]
    ) -> Bool {
        currentLayoutFileContains(
            expected: expected,
            existingPayloadCounts: currentLayoutFilePayloadCounts(existing)
        )
    }

    static func currentLayoutFilePayloadCounts(
        _ existing: [LocationPoint]
    ) -> [String: Int] {
        var counts: [String: Int] = [:]
        for payload in GPXExporter.semanticPointPayloads(existing) {
            counts[payload, default: 0] += 1
        }
        return counts
    }

    static func currentLayoutFileContains(
        expected: [LocationPoint],
        existingPayloadCounts: [String: Int]
    ) -> Bool {
        var expectedCounts: [String: Int] = [:]
        for payload in GPXExporter.semanticPointPayloads(expected) {
            expectedCounts[payload, default: 0] += 1
        }
        return expectedCounts.allSatisfy { payload, count in
            existingPayloadCounts[payload, default: 0] >= count
        }
    }

    static func filename(
        for date: Date,
        grouping: GPXFileGrouping,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        // Archive names use absolute Gregorian years rather than eras in the
        // display calendar. Keep local day boundaries and the user's week rules;
        // existing Gregorian names and the strict cleanup format stay unchanged.
        var filenameCalendar = calendar
        if calendar.identifier != .gregorian {
            filenameCalendar = Calendar(identifier: .gregorian)
            filenameCalendar.timeZone = calendar.timeZone
            filenameCalendar.firstWeekday = calendar.firstWeekday
            filenameCalendar.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        }
        switch grouping {
        case .single:
            return "ShutterMap.gpx"
        case .monthly:
            let components = filenameCalendar.dateComponents([.year, .month], from: date)
            return String(
                format: "ShutterMap-%04d-%02d.gpx",
                components.year ?? 0,
                components.month ?? 0
            )
        case .weekly:
            let components = filenameCalendar.dateComponents(
                [.yearForWeekOfYear, .weekOfYear],
                from: date
            )
            return String(
                format: "ShutterMap-%04d-W%02d.gpx",
                components.yearForWeekOfYear ?? 0,
                components.weekOfYear ?? 0
            )
        case .daily:
            let components = filenameCalendar.dateComponents([.year, .month, .day], from: date)
            return String(
                format: "ShutterMap-%04d-%02d-%02d.gpx",
                components.year ?? 0,
                components.month ?? 0,
                components.day ?? 0
            )
        }
    }

    /// Recognizes only filenames that ShutterMap itself creates. Keeping this
    /// parser deliberately strict prevents the cleanup UI from ever offering
    /// imported GPX files or unrelated documents for deletion.
    static func grouping(forGeneratedGPXFilename filename: String) -> GPXFileGrouping? {
        if filename == "ShutterMap.gpx" { return .single }

        let prefix = "ShutterMap-"
        let suffix = ".gpx"
        guard filename.hasPrefix(prefix), filename.hasSuffix(suffix) else {
            return nil
        }

        let body = filename
            .dropFirst(prefix.count)
            .dropLast(suffix.count)
        let components = body.split(separator: "-", omittingEmptySubsequences: false)
        guard let year = components.first,
              year.count == 4,
              isASCIIDecimal(year) else { return nil }

        if components.count == 2 {
            let period = components[1]
            if period.first == "W" {
                let week = period.dropFirst()
                guard week.count == 2,
                      isASCIIDecimal(week),
                      let value = Int(week),
                      (1...53).contains(value) else { return nil }
                return .weekly
            }

            guard period.count == 2,
                  isASCIIDecimal(period),
                  let value = Int(period),
                  (1...12).contains(value) else { return nil }
            return .monthly
        }

        if components.count == 3 {
            let month = components[1]
            let day = components[2]
            guard month.count == 2,
                  day.count == 2,
                  isASCIIDecimal(month),
                  isASCIIDecimal(day),
                  let monthValue = Int(month),
                  let dayValue = Int(day),
                  (1...12).contains(monthValue),
                  (1...31).contains(dayValue) else { return nil }
            return .daily
        }

        return nil
    }

    static func unusedGeneratedGPXFilenames(
        in filenames: [String],
        keeping grouping: GPXFileGrouping
    ) -> [String] {
        filenames
            .filter { filename in
                guard let fileGrouping = Self.grouping(
                    forGeneratedGPXFilename: filename
                ) else { return false }
                return fileGrouping != grouping
            }
            .sorted()
    }

    static func datesShareFile(
        _ lhs: Date,
        _ rhs: Date,
        grouping: GPXFileGrouping,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        filename(for: lhs, grouping: grouping, calendar: calendar)
            == filename(for: rhs, grouping: grouping, calendar: calendar)
    }

    static func missingGPXDays(
        tracks: [DayTrack],
        existingFilenames: Set<String>,
        grouping: GPXFileGrouping,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Set<Date> {
        Set(tracks.compactMap { track in
            guard track.points.contains(where: \.canBeWrittenToGPX) else {
                return nil
            }
            let filename = filename(
                for: track.day,
                grouping: grouping,
                calendar: calendar
            )
            return existingFilenames.contains(filename) ? nil : track.day
        })
    }

    static func filename(for date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        filename(for: date, grouping: .daily, calendar: calendar)
    }

    private static func mergedPreservingExisting(
        existing: [LocationPoint],
        additions: [LocationPoint],
        protectedExistingIDs: Set<UUID> = []
    ) -> [LocationPoint] {

        // Preserve on-disk history, but reconcile refinements by stable identity
        // before proximity deduplication. Refinement can move the coordinate
        // (and timestamp), so distance alone cannot identify the same sample.
        func preferred(_ old: LocationPoint, _ new: LocationPoint) -> LocationPoint {
            let improved = new.horizontalAccuracy > 0
                && (old.horizontalAccuracy <= 0 || new.horizontalAccuracy < old.horizontalAccuracy)
            return improved ? new : old
        }
        var merged: [LocationPoint] = []
        var indexByID: [UUID: Int] = [:]
        for point in existing {
            if let index = indexByID[point.id] {
                merged[index] = preferred(merged[index], point)
            } else {
                indexByID[point.id] = merged.count
                merged.append(point)
            }
        }
        var newPoints: [LocationPoint] = []
        var newIndexByID: [UUID: Int] = [:]
        let additionIDs = Set(additions.map(\.id))
        for point in additions {
            if let index = indexByID[point.id] {
                if !protectedExistingIDs.contains(point.id) {
                    merged[index] = preferred(merged[index], point)
                }
            } else if let index = newIndexByID[point.id] {
                newPoints[index] = preferred(newPoints[index], point)
            } else {
                newIndexByID[point.id] = newPoints.count
                newPoints.append(point)
            }
        }
        var pointsBySecond = Dictionary(grouping: merged, by: secondBucket)
        for point in newPoints {
            let second = secondBucket(for: point)
            // A point in `merged` whose stable UUID is also in `additions` is a
            // distinct live row from the same store, never a UUID-less legacy
            // duplicate of `point`. Only deduplicate by proximity against
            // archive/legacy points whose IDs are absent from `additions`.
            let equivalents = equivalentPoints(to: point, in: pointsBySecond)
                .filter { !additionIDs.contains($0.id) }
            if !equivalents.isEmpty {
                // Legacy GPX files have no stable IDs. Keep the existing
                // conservative proximity boundary, but retain a uniquely
                // identifiable precision improvement instead of discarding it.
                if equivalents.count == 1, let old = equivalents.first,
                   !protectedExistingIDs.contains(old.id),
                   point.storageDecision(comparedTo: old) == .replace,
                   let index = indexByID[old.id] {
                    merged[index] = point
                    indexByID.removeValue(forKey: old.id)
                    indexByID[point.id] = index
                    pointsBySecond[secondBucket(for: old)]?.removeAll { $0.id == old.id }
                    pointsBySecond[second, default: []].append(point)
                }
                continue
            }
            indexByID[point.id] = merged.count
            merged.append(point)
            pointsBySecond[second, default: []].append(point)
        }

        return merged.sorted {
            if $0.timestamp == $1.timestamp {
                if $0.latitude == $1.latitude {
                    return $0.longitude < $1.longitude
                }
                return $0.latitude < $1.latitude
            }
            return $0.timestamp < $1.timestamp
        }
    }

    private static func secondBucket(for point: LocationPoint) -> TimeInterval {
        // Floor keeps two samples at most two seconds apart within two buckets
        // even across epoch zero. Finite dates need no conversion to Int.
        point.timestamp.timeIntervalSinceReferenceDate.rounded(.down)
    }

    static func hasEquivalentPoint(in archive: [LocationPoint], matchingAny current: [LocationPoint]) -> Bool {
        let buckets = Dictionary(grouping: archive, by: secondBucket)
        return current.contains { !equivalentPoints(to: $0, in: buckets).isEmpty }
    }

    private static func equivalentPoints(
        to point: LocationPoint,
        in pointsBySecond: [TimeInterval: [LocationPoint]]
    ) -> [LocationPoint] {
        let second = secondBucket(for: point)
        var matches: [LocationPoint] = []
        var previousBucket: TimeInterval?
        for offset in -2...2 {
            let bucket = second + TimeInterval(offset)
            // At very large dates several offsets can address the same bucket.
            guard bucket != previousBucket else { continue }
            previousBucket = bucket
            for existingPoint in pointsBySecond[bucket, default: []] where
                abs(existingPoint.timestamp.timeIntervalSince(point.timestamp))
                    <= duplicateTimeTolerance
                    && existingPoint.distance(to: point) < duplicateDistanceMeters {
                matches.append(existingPoint)
            }
        }
        return matches
    }

    private static func isASCIIDecimal<S: StringProtocol>(_ value: S) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func later(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): max(lhs, rhs)
        case let (lhs?, nil): lhs
        case let (nil, rhs?): rhs
        case (nil, nil): nil
        }
    }
}
