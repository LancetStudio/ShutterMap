import Foundation

struct LocationPoint: Identifiable, Codable, Hashable, Sendable {
    /// Keep requesting a better fix above this boundary, even when a bounded
    /// approximate observation can preserve a journey through poor reception.
    static let preciseHorizontalAccuracyMeters = 150.0
    static let maximumGPXHorizontalAccuracyMeters = 3_000.0

    enum Source: String, Codable, Sendable {
        case significantChange
        case visitArrival
        case visitDeparture
        case stationaryInterval
        case refinedGPS
        case timedGPS
        case importedGPX
        case cloud

        var isLocalDeviceObservation: Bool {
            switch self {
            case .significantChange, .visitArrival, .visitDeparture, .refinedGPS, .timedGPS:
                true
            case .stationaryInterval, .importedGPX, .cloud:
                false
            }
        }
    }

    struct MissingMeasurements: OptionSet, Hashable, Codable, Sendable {
        let rawValue: Int
        static let altitude = Self(rawValue: 1)
        static let horizontalAccuracy = Self(rawValue: 2)

        init(rawValue: Int) { self.rawValue = rawValue }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(Int.self)
            let supported = Self.altitude.union(.horizontalAccuracy).rawValue
            guard rawValue & ~supported == 0 else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid measurement flags.")
            }
            self.init(rawValue: rawValue)
        }
    }

    let id: UUID
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    // Keep the original numeric JSON fields readable by earlier releases.
    // Older records have no presence information, so retain their stored values.
    private let omittedMeasurements: MissingMeasurements?
    var missingMeasurements: MissingMeasurements { omittedMeasurements ?? [] }
    var measuredAltitude: Double? { missingMeasurements.contains(.altitude) ? nil : altitude }
    var measuredHorizontalAccuracy: Double? {
        missingMeasurements.contains(.horizontalAccuracy) ? nil : horizontalAccuracy
    }
    let source: Source
    var needsUpload: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        altitude: Double? = 0,
        horizontalAccuracy: Double?,
        source: Source,
        needsUpload: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude ?? 0
        self.horizontalAccuracy = horizontalAccuracy ?? 0
        var omitted: MissingMeasurements = []
        if altitude == nil { omitted.insert(.altitude) }
        if horizontalAccuracy == nil { omitted.insert(.horizontalAccuracy) }
        self.omittedMeasurements = omitted.isEmpty ? nil : omitted
        self.source = source
        self.needsUpload = needsUpload
    }

    func distance(to other: LocationPoint) -> Double {
        let earthRadius = 6_371_000.0
        let phi1 = latitude * .pi / 180
        let phi2 = other.latitude * .pi / 180
        let deltaPhi = (other.latitude - latitude) * .pi / 180
        let deltaLambda = (other.longitude - longitude) * .pi / 180
        let a = sin(deltaPhi / 2) * sin(deltaPhi / 2)
            + cos(phi1) * cos(phi2)
            * sin(deltaLambda / 2) * sin(deltaLambda / 2)
        guard a.isFinite else { return .nan }
        // Round-off at antipodal points can place the haversine just above 1.
        let boundedA = min(1, max(0, a))
        return earthRadius * 2 * atan2(sqrt(boundedA), sqrt(1 - boundedA))
    }

    var hasValidCoordinate: Bool {
        latitude.isFinite
            && longitude.isFinite
            && (-90...90).contains(latitude)
            && (-180...180).contains(longitude)
    }

    var canBeWrittenToGPX: Bool {
        hasValidCoordinate
            && timestamp.timeIntervalSince1970.isFinite
            && altitude.isFinite
            && horizontalAccuracy.isFinite
            && horizontalAccuracy >= 0
            && horizontalAccuracy <= Self.maximumGPXHorizontalAccuracyMeters
    }

    var isApproximateLocation: Bool {
        canBeWrittenToGPX && horizontalAccuracy > Self.preciseHorizontalAccuracyMeters
    }

    var cloudPayloadVersion: CloudPayloadVersion {
        CloudPayloadVersion(
            id: id,
            // SQLite and the upload snapshot store Unix-epoch doubles. Match
            // that precision without changing the observation's original date.
            timestamp: Date(timeIntervalSince1970: timestamp.timeIntervalSince1970),
            latitude: latitude,
            longitude: longitude,
            measuredAltitude: measuredAltitude,
            measuredHorizontalAccuracy: measuredHorizontalAccuracy,
            source: source
        )
    }

    func storageDecision(comparedTo last: LocationPoint) -> RecentPointStorageDecision {
        let canUseCoarseRadius = (last.source == .significantChange
            || last.source == .visitArrival
            || last.source == .visitDeparture)
            && last.isApproximateLocation
        let replacementRadius = canUseCoarseRadius
            ? max(150.0, min(last.horizontalAccuracy, LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters))
            : 150.0
        guard source == .refinedGPS,
              last.source == .significantChange
                || last.source == .visitArrival
                || last.source == .visitDeparture
                || last.source == .stationaryInterval,
              abs(timestamp.timeIntervalSince(last.timestamp)) < 120,
              last.distance(to: self) < replacementRadius else {
            return .append
        }

        let isMoreAccurate = horizontalAccuracy > 0
            && (last.horizontalAccuracy <= 0 || horizontalAccuracy < last.horizontalAccuracy)
        return isMoreAccurate ? .replace : .discard
    }

    func preservingIdentity(of existingPoint: LocationPoint) -> LocationPoint {
        LocationPoint(
            id: existingPoint.id,
            timestamp: timestamp,
            latitude: latitude,
            longitude: longitude,
            altitude: measuredAltitude,
            horizontalAccuracy: measuredHorizontalAccuracy,
            source: source,
            needsUpload: needsUpload || existingPoint.needsUpload
        )
    }
}

struct CloudPayloadVersion: Hashable, Sendable {
    let id: UUID
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let measuredAltitude: Double?
    let measuredHorizontalAccuracy: Double?
    var altitude: Double { measuredAltitude ?? 0 }
    var horizontalAccuracy: Double { measuredHorizontalAccuracy ?? 0 }
    let source: LocationPoint.Source
}

struct LocationUpdateSample: Sendable {
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    var hasMeasuredAltitude = true
}

struct LocationUpdatePlan: Sendable {
    let points: [LocationPoint]
    let shouldRequestRefinement: Bool
}

enum LocationUpdateAcceptanceContext: Equatable, Sendable {
    /// Foreground/timed/refinement callbacks must be near the current request.
    case live
    /// A bounded precise request cannot consume a location sampled before it
    /// began. Passive history remains eligible through its separate context.
    case precise(startedAt: Date)
    /// Significant-change/visit delivery can legitimately be delayed while
    /// iOS relaunches the app. Accept that history only after the user's mode
    /// was enabled and strictly after the newest point already persisted.
    case passiveLowPower(enabledAt: Date, lastPersistedAt: Date?)
}

enum PassiveLocationSamplePolicy {
    static func nonfutureTimestamp(_ timestamp: Date?, relativeTo now: Date) -> Date? {
        guard now.timeIntervalSince1970.isFinite,
              let timestamp, timestamp.timeIntervalSince1970.isFinite,
              timestamp <= now else { return nil }
        return timestamp
    }

    static func accepts(
        timestamp: Date,
        now: Date,
        enabledAt: Date,
        lastPersistedAt: Date?
    ) -> Bool {
        guard now.timeIntervalSince1970.isFinite,
              timestamp.timeIntervalSince1970.isFinite,
              timestamp <= now.addingTimeInterval(
                  LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
              ) else {
            return false
        }
        let baseline = nonfutureTimestamp(lastPersistedAt, relativeTo: now)
        // A wall-clock rollback (or a legacy start derived from an imported
        // future point) makes that start incomparable to current callbacks.
        // Retain the newest trustworthy persisted bound instead of disabling
        // passive capture until the wall clock catches up.
        let start = nonfutureTimestamp(enabledAt, relativeTo: now)
            ?? baseline ?? .distantPast
        guard timestamp >= start else { return false }
        return baseline.map { timestamp > $0 } ?? true
    }

    /// Core Location confirms CLVisit arrivals retroactively after the user has
    /// been stationary for several minutes. Another passive or manual fix may
    /// have landed meanwhile, so enforce only the mode opt-in boundary and
    /// live forward-skew bound while letting nearby-point deduplication handle
    /// repeated deliveries at the same place.
    static func acceptsVisit(
        timestamp: Date,
        now: Date,
        enabledAt: Date
    ) -> Bool {
        guard now.timeIntervalSince1970.isFinite,
              timestamp.timeIntervalSince1970.isFinite,
              timestamp <= now.addingTimeInterval(
                  LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew
              ) else {
            return false
        }
        let start = nonfutureTimestamp(enabledAt, relativeTo: now) ?? .distantPast
        return timestamp >= start
    }
}

enum LowPowerNearbyPointPolicy {
    static let minimumRadiusMeters = 50.0
    static let maximumRadiusMeters = 200.0

    /// All-day low-power delivery can contain several Wi-Fi/cell fixes for the
    /// same place. Keep one representative point automatically while preserving
    /// movement outside the fixes' uncertainty radius. The user-selected
    /// stationary interval controls when ShutterMap requests a fresh point; it
    /// does not control this duplicate filter. Precise/timed/manual/imported
    /// points do not call this policy.
    static func storageDecision(
        for point: LocationPoint,
        comparedTo last: LocationPoint
    ) -> RecentPointStorageDecision {
        let elapsed = point.timestamp.timeIntervalSince(last.timestamp)
        guard elapsed >= 0 else { return .append }

        let pointAccuracy = point.horizontalAccuracy.isFinite && point.horizontalAccuracy > 0
            ? point.horizontalAccuracy : 0
        let lastAccuracy = last.horizontalAccuracy.isFinite && last.horizontalAccuracy > 0
            ? last.horizontalAccuracy : 0
        let distance = last.distance(to: point)
        let overlapRadius = min(
            maximumRadiusMeters,
            max(15.0, lastAccuracy + pointAccuracy)
        )
        let isMeaningfullyMoreAccurate = point.horizontalAccuracy > 0
            && (last.horizontalAccuracy <= 0
                || point.horizontalAccuracy <= last.horizontalAccuracy * 0.5)

        // Never overwrite an already-committed precise/manual/timed/imported/cloud
        // or stationary observation with a passive low-power event. Collapse
        // passive noise only when its uncertainty genuinely overlaps that point
        // without representing a later accuracy upgrade or movement beyond their
        // combined uncertainty.
        let lastIsPassiveObservation = last.source == .significantChange
            || last.source == .visitArrival
            || last.source == .visitDeparture
        if !lastIsPassiveObservation {
            if distance > overlapRadius {
                return .append
            }
            if isMeaningfullyMoreAccurate && elapsed >= 60 {
                return .append
            }
            return .discard
        }

        var reportedUncertainty = minimumRadiusMeters
        if pointAccuracy > 0 {
            reportedUncertainty = max(reportedUncertainty, pointAccuracy)
        }
        if lastAccuracy > 0 {
            reportedUncertainty = max(reportedUncertainty, lastAccuracy)
        }
        let nearbyRadius = min(
            maximumRadiusMeters,
            max(minimumRadiusMeters, reportedUncertainty)
        )
        guard distance <= nearbyRadius else {
            return .append
        }

        guard isMeaningfullyMoreAccurate else {
            return .discard
        }

        // Replace in place only within the same short passive burst (< 120 s)
        // and within the combined uncertainty of the two fixes. Later or
        // spatially distinct improvements append so historical anchors remain
        // intact.
        return (elapsed < 120 && distance <= overlapRadius) ? .replace : .append
    }
}

enum LowPowerRefinementPolicy {
    static func shouldRequest(
        coarsePlanRequested: Bool,
        persistedPointCount: Int,
        hasUnpersistedCoarseCandidate: Bool = false
    ) -> Bool {
        coarsePlanRequested
            && (persistedPointCount > 0 || hasUnpersistedCoarseCandidate)
    }
}

enum LocationPointRecordingPolicy {
    /// Preserve bounded approximate observations with their actual uncertainty.
    /// Every capture mode retains the same outer limit against extreme spikes.
    static func shouldPersist(
        _ point: LocationPoint,
        isTimedRecording: Bool,
        isPassiveLowPowerDelivery: Bool,
        wasRefinementRequest: Bool
    ) -> Bool {
        point.canBeWrittenToGPX
            && point.horizontalAccuracy <= LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters
    }
}

/// New measurements use a bounded staged policy; imported and retained history
/// keep their independent GPX validity boundary.
enum LocationCaptureAccuracyPolicy {
    static let maximumNewCaptureHorizontalAccuracyMeters = 1_000.0
    static let maximumCurrentObservationAge: TimeInterval = 5
    /// Allow minor GNSS/NTP clock skew on live Core Location callbacks while
    /// still rejecting genuinely future-dated samples.
    static let maximumLiveForwardClockSkew: TimeInterval = 0.5

    static func maximumHorizontalAccuracy(elapsed: TimeInterval, atDeadline: Bool = false) -> Double {
        if atDeadline || elapsed >= 12 { return maximumNewCaptureHorizontalAccuracyMeters }
        if elapsed >= 8 { return 500 }
        if elapsed >= 4 { return 150 }
        return 50
    }

    static func accepts(
        _ point: LocationPoint, startedAt: Date, now: Date, atDeadline: Bool = false,
        minimumElapsed: TimeInterval = 0
    ) -> Bool {
        guard point.source != .stationaryInterval, point.canBeWrittenToGPX,
              startedAt.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite,
              point.timestamp <= now.addingTimeInterval(maximumLiveForwardClockSkew) else { return false }
        let elapsed = max(
            max(0, now.timeIntervalSince(startedAt)),
            minimumElapsed.isFinite ? max(0, minimumElapsed) : 0
        )
        return point.horizontalAccuracy <= maximumHorizontalAccuracy(
            elapsed: elapsed, atDeadline: atDeadline
        )
    }

    static func bestCurrentObservation(
        _ points: [LocationPoint], requestedAt: Date, now: Date,
        maximumAccuracy: Double = maximumNewCaptureHorizontalAccuracyMeters,
        allowsSessionFallback: Bool = false
    ) -> LocationPoint? {
        let accuracyLimit = min(maximumAccuracy, maximumNewCaptureHorizontalAccuracyMeters)
        let latestAllowed = now.addingTimeInterval(maximumLiveForwardClockSkew)
        let sessionCandidates = points.filter {
            LocationUpdateBatch.isFreshObservation($0, requestedAt: requestedAt, responseAt: now)
                && $0.timestamp <= latestAllowed
                && $0.horizontalAccuracy <= accuracyLimit
        }
        let currentCandidates = sessionCandidates.filter {
            now.timeIntervalSince($0.timestamp) <= maximumCurrentObservationAge
        }
        if let bestCurrent = currentCandidates.min(by: {
            $0.horizontalAccuracy == $1.horizontalAccuracy
                ? $0.timestamp > $1.timestamp : $0.horizontalAccuracy < $1.horizontalAccuracy
        }) {
            return bestCurrent
        }
        guard allowsSessionFallback else { return nil }
        // Stationary indoor fixes buffered across the 4s/8s/12s stages belong
        // to this same bounded capture session. When no <=5s update arrived,
        // accept the best fix captured within this request's bounded window.
        let maximumSessionAge = PreciseLocationCaptureState.maximumDuration + 2
        return sessionCandidates.filter {
            now.timeIntervalSince($0.timestamp) <= maximumSessionAge
        }.min(by: {
            $0.horizontalAccuracy == $1.horizontalAccuracy
                ? $0.timestamp > $1.timestamp : $0.horizontalAccuracy < $1.horizontalAccuracy
        })
    }
}

struct ManualGPXCaptureResult: Sendable {
    let succeeded: Bool
    let point: LocationPoint?
    let error: String?
}

enum LocationUpdateBatch {
    private static let oneShotTimestampTolerance: TimeInterval = 2
    /// Storage admits a bounded fallback, but an active precise request keeps
    /// improving its first fix until this target or the fixed deadline.
    static let preferredOneShotHorizontalAccuracyMeters = 50.0

    /// Exposes the existing admission boundary for capture diagnostics without
    /// giving diagnostic classification a separate timestamp tolerance.
    static func acceptsPreciseTimestamp(
        _ timestamp: Date, requestedAt: Date, responseAt: Date
    ) -> Bool {
        accepts(timestamp, relativeTo: responseAt, context: .precise(startedAt: requestedAt))
    }

    static func persistedPreciseOneShotSucceeded(
        persistedPoints: [LocationPoint], requestedAt: Date, responseAt: Date,
        allowsSessionFallback: Bool = true,
        minimumElapsed: TimeInterval = 0
    ) -> Bool {
        persistedPoints.contains {
            LocationCaptureAccuracyPolicy.accepts(
                $0, startedAt: requestedAt, now: responseAt,
                minimumElapsed: minimumElapsed
            )
                && LocationCaptureAccuracyPolicy.bestCurrentObservation(
                    [$0], requestedAt: requestedAt, now: responseAt,
                    allowsSessionFallback: allowsSessionFallback
                ) != nil
        }
    }

    static func persistedOneShotSucceeded(
        persistedPoints: [LocationPoint],
        requestedAt: Date,
        responseAt: Date
    ) -> Bool {
        persistedPoints.contains {
            isFreshObservation($0, requestedAt: requestedAt, responseAt: responseAt)
        }
    }

    static func isFreshObservation(
        _ point: LocationPoint,
        requestedAt: Date,
        responseAt: Date
    ) -> Bool {
        guard requestedAt.timeIntervalSince1970.isFinite,
              responseAt.timeIntervalSince1970.isFinite else { return false }
        let earliestAcceptedTimestamp = requestedAt.addingTimeInterval(
            -oneShotTimestampTolerance
        )
        let latestAcceptedTimestamp = responseAt.addingTimeInterval(
            oneShotTimestampTolerance
        )
        return point.source != .stationaryInterval
            && point.canBeWrittenToGPX
            && point.timestamp >= earliestAcceptedTimestamp
            && point.timestamp <= latestAcceptedTimestamp
    }

    static func plan(
        samples: [LocationUpdateSample],
        relativeTo now: Date,
        isTimedRecording: Bool,
        hadPendingRefinement: Bool,
        acceptanceContext: LocationUpdateAcceptanceContext = .live
    ) -> LocationUpdatePlan {
        let validSamples = samples
            .enumerated()
            .filter { _, sample in
                sample.latitude.isFinite
                    && sample.longitude.isFinite
                    && sample.altitude.isFinite
                    && sample.horizontalAccuracy.isFinite
                    && sample.horizontalAccuracy >= 0
                    && (-90...90).contains(sample.latitude)
                    && (-180...180).contains(sample.longitude)
                    && accepts(
                        sample.timestamp,
                        relativeTo: now,
                        context: acceptanceContext
                    )
            }
            .sorted { lhs, rhs in
                if lhs.element.timestamp == rhs.element.timestamp {
                    return lhs.offset < rhs.offset
                }
                return lhs.element.timestamp < rhs.element.timestamp
            }

        let lastIndex = validSamples.indices.last
        let points = validSamples.indices.map { index in
            let sample = validSamples[index].element
            let source: LocationPoint.Source
            if isTimedRecording {
                source = .timedGPS
            } else if hadPendingRefinement, index == lastIndex {
                // requestLocation can include cached samples before its newest
                // answer. Preserve the batch, but only the newest answer is the
                // one-shot/refinement point.
                source = .refinedGPS
            } else {
                source = .significantChange
            }
            return LocationPoint(
                timestamp: sample.timestamp,
                latitude: sample.latitude,
                longitude: sample.longitude,
                altitude: sample.hasMeasuredAltitude ? sample.altitude : nil,
                horizontalAccuracy: sample.horizontalAccuracy,
                source: source
            )
        }

        let shouldRequestRefinement = !isTimedRecording
            && !hadPendingRefinement
            && (points.last?.horizontalAccuracy ?? 0)
                > LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0)
        return LocationUpdatePlan(
            points: points,
            shouldRequestRefinement: shouldRequestRefinement
        )
    }

    /// Passive monitors share the manager with a bounded precise request.
    /// Preserve their eligible delayed history separately, so that history
    /// never completes the current request or acquires a new timestamp.
    static func delayedPassivePointsDuringPreciseCapture(
        samples: [LocationUpdateSample],
        relativeTo now: Date,
        preciseStartedAt: Date,
        enabledAt: Date,
        lastPersistedAt: Date?
    ) -> [LocationPoint] {
        let delayedSamples = samples.filter {
            !accepts($0.timestamp, relativeTo: now, context: .precise(startedAt: preciseStartedAt))
        }
        return plan(
            samples: delayedSamples,
            relativeTo: now,
            isTimedRecording: false,
            hadPendingRefinement: false,
            acceptanceContext: .passiveLowPower(
                enabledAt: enabledAt, lastPersistedAt: lastPersistedAt
            )
        ).points
    }

    private static func accepts(
        _ timestamp: Date,
        relativeTo now: Date,
        context: LocationUpdateAcceptanceContext
    ) -> Bool {
        switch context {
        case .live:
            let age = now.timeIntervalSince(timestamp)
            return age >= -LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew && age < 600
        case .precise(let startedAt):
            return timestamp <= now.addingTimeInterval(LocationCaptureAccuracyPolicy.maximumLiveForwardClockSkew)
                && timestamp >= startedAt.addingTimeInterval(-oneShotTimestampTolerance)
                && timestamp.timeIntervalSince1970.isFinite
                && now.timeIntervalSince1970.isFinite
                && startedAt.timeIntervalSince1970.isFinite
        case .passiveLowPower(let enabledAt, let lastPersistedAt):
            return PassiveLocationSamplePolicy.accepts(
                timestamp: timestamp,
                now: now,
                enabledAt: enabledAt,
                lastPersistedAt: lastPersistedAt
            )
        }
    }
}

/// One short standard-location session may serve several callers and passive
/// wake events. Joining it never extends its original energy/time budget.
struct PreciseLocationCaptureState: Equatable, Sendable {
    static let maximumDuration: TimeInterval = 12
    static let continuousRecordingDistanceFilterMeters = 20.0

    enum Progress: Equatable, Sendable {
        case idle
        case waiting
        case succeeded
        case timedOut
    }

    private(set) var startedAt: Date?
    private(set) var deadline: Date?

    var isActive: Bool { startedAt != nil }

    /// A short request temporarily needs every update, even when it borrows
    /// an existing continuous stream. Nil means no distance filter.
    var standardUpdateDistanceFilterMeters: Double? {
        isActive ? nil : Self.continuousRecordingDistanceFilterMeters
    }

    @discardableResult
    mutating func begin(at now: Date) -> Bool {
        guard !isActive, now.timeIntervalSince1970.isFinite else { return false }
        startedAt = now
        deadline = now.addingTimeInterval(Self.maximumDuration)
        return true
    }

    func progress(
        afterPersisting points: [LocationPoint],
        at now: Date,
        hasOutstandingRequests: Bool
    ) -> Progress {
        guard let startedAt, let deadline else { return .idle }
        guard now.timeIntervalSince1970.isFinite, now < deadline else {
            return .timedOut
        }
        guard !hasOutstandingRequests,
              LocationUpdateBatch.persistedPreciseOneShotSucceeded(
                persistedPoints: points,
                requestedAt: startedAt,
                responseAt: now
              ) else { return .waiting }
        return .succeeded
    }

    mutating func cancel() {
        startedAt = nil
        deadline = nil
    }

    /// Returns whether an active capture was revoked. Restoring permission
    /// alone never restarts a completed/cancelled request or extends its budget.
    @discardableResult
    mutating func updateAuthorization(isAuthorized: Bool, hasFullAccuracy: Bool) -> Bool {
        guard isActive, !isAuthorized || !hasFullAccuracy else { return false }
        cancel()
        return true
    }

    /// A short request borrows continuous recording without owning its stop.
    static func shouldStopStandardUpdates(hasTimedRecording: Bool) -> Bool {
        !hasTimedRecording
    }
}

enum RecentPointStorageDecision: Equatable, Sendable {
    case append
    case replace
    case discard
}

struct DayTrack: Identifiable, Hashable, Sendable {
    let day: Date
    var points: [LocationPoint]
    var renderID: UUID

    init(day: Date, points: [LocationPoint]) {
        self.day = day
        self.points = points.sorted {
            if $0.timestamp == $1.timestamp {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.timestamp < $1.timestamp
        }
        renderID = UUID()
    }

    init(day: Date, chronologicalPoints: [LocationPoint]) {
        self.day = day
        points = chronologicalPoints
        renderID = UUID()
    }

    var id: Date { day }

    var chronologicalPoints: [LocationPoint] {
        points
    }

    var shortTimeRangeText: String {
        Self.shortTimeRangeText(first: points.first?.timestamp, last: points.last?.timestamp, count: points.count)
    }

    static func shortTimeRangeText(first: Date?, last: Date?, count: Int) -> String {
        guard let first, let last else { return "" }
        let start = first.formatted(date: .omitted, time: .shortened)
        guard count > 1 else { return start }
        return "\(start)–\(last.formatted(date: .omitted, time: .shortened))"
    }
}

extension LocationPoint {
    /// The track store supplies points in chronological order. On a temporal
    /// tie, keep the earlier timestamp; compare precision only within that time.
    static func nearest(
        to date: Date,
        in points: [LocationPoint],
        maximumInterval: TimeInterval
    ) -> LocationPoint? {
        guard !points.isEmpty, maximumInterval >= 0 else { return nil }
        var lower = points.startIndex
        var upper = points.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if points[middle].timestamp < date {
                lower = middle + 1
            } else {
                upper = middle
            }
        }

        // Each candidate borders the insertion point. Scan away from that
        // boundary to visit every fix at the winning timestamp and no others.
        let previousDistance = lower > points.startIndex ? date.timeIntervalSince(points[lower - 1].timestamp) : .infinity
        let nextDistance = lower < points.endIndex ? points[lower].timestamp.timeIntervalSince(date) : .infinity
        let chooseEarlier = lower > points.startIndex && previousDistance <= nextDistance
        let index = chooseEarlier ? lower - 1 : lower
        var best = points[index]
        guard abs(best.timestamp.timeIntervalSince(date)) <= maximumInterval else { return nil }
        let step = chooseEarlier ? -1 : 1
        var next = index + step
        while points.indices.contains(next), points[next].timestamp == best.timestamp {
            let candidate = points[next]
            let candidateAccuracy = candidate.accuracyForMatching
            let bestAccuracy = best.accuracyForMatching
            if candidateAccuracy < bestAccuracy
                || (candidateAccuracy == bestAccuracy && candidate.id.uuidString < best.id.uuidString) {
                best = candidate
            }
            next += step
        }
        return best
    }

    private var accuracyForMatching: Double {
        // Older imported points may use zero for an unreported accuracy.
        guard let accuracy = measuredHorizontalAccuracy, accuracy.isFinite, accuracy > 0 else { return .infinity }
        return accuracy
    }
}
