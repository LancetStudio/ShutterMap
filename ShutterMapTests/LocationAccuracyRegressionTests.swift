import Foundation
import SQLite3
import XCTest
#if os(iOS)
import CoreLocation
import UIKit
#endif
@testable import ShutterMap

final class LocationAccuracyRegressionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func point(at timestamp: Date, accuracy: Double = 8) -> LocationPoint {
        LocationPoint(
            timestamp: timestamp, latitude: 51.5074, longitude: -0.1278,
            horizontalAccuracy: accuracy, source: .refinedGPS
        )
    }

    private func plan(_ samples: [LocationUpdateSample], at now: Date) -> LocationUpdatePlan {
        LocationUpdateBatch.plan(
            samples: samples, relativeTo: now, isTimedRecording: false,
            hadPendingRefinement: true, acceptanceContext: .precise(startedAt: start)
        )
    }

    func testOffsetStationaryRefreshesPreserveEveryMinuteAndAreIdempotent() {
        let anchor = point(at: start)
        let estimates = [60, 90, 120, 150, 180].map { offset in
            LocationPoint(timestamp: start.addingTimeInterval(TimeInterval(offset)),
                          latitude: anchor.latitude, longitude: anchor.longitude,
                          horizontalAccuracy: anchor.horizontalAccuracy, source: .stationaryInterval)
        }
        let canonical = StationaryCarryForwardPolicy.canonicalized([anchor] + Array(estimates.reversed()))
        XCTAssertEqual(canonical.map(\.timestamp), [0, 60, 120, 180].map {
            start.addingTimeInterval(TimeInterval($0))
        })
        XCTAssertEqual(StationaryCarryForwardPolicy.canonicalized(canonical), canonical)
        XCTAssertEqual(StationaryCarryForwardPolicy.canonicalized([anchor] + estimates + estimates), canonical)
    }

    func testStationaryDeduplicationKeepsIntervalsSeparatedByAnObservedBoundary() {
        let anchor = point(at: start)
        let before = LocationPoint(timestamp: start.addingTimeInterval(60),
                                   latitude: anchor.latitude, longitude: anchor.longitude,
                                   horizontalAccuracy: anchor.horizontalAccuracy, source: .stationaryInterval)
        let observed = point(at: start.addingTimeInterval(65))
        let after = LocationPoint(timestamp: start.addingTimeInterval(70),
                                  latitude: anchor.latitude, longitude: anchor.longitude,
                                  horizontalAccuracy: anchor.horizontalAccuracy, source: .stationaryInterval)
        XCTAssertEqual(StationaryCarryForwardPolicy.canonicalized([after, before, observed, anchor]),
                       [anchor, before, observed, after])
    }

    func testStationaryCatchUpBoundsLongSuspensionAndRejectsUnrepresentableElapsedCounts() {
        let maximum = Double.greatestFiniteMagnitude
        for (anchorTime, now) in [
            (Date(timeIntervalSince1970: -maximum), start),
            (Date(timeIntervalSince1970: -maximum), Date(timeIntervalSince1970: maximum))
        ] {
            XCTAssertTrue(StationaryCarryForwardPolicy.points(
                from: point(at: anchorTime), through: now,
                intervalSeconds: 60, isEnabled: true
            ).isEmpty)
        }
        let now = start.addingTimeInterval(40 * 24 * 3_600)
        let restored = StationaryCarryForwardPolicy.points(
            from: point(at: start), through: now, intervalSeconds: 3_600, isEnabled: true
        )
        XCTAssertEqual(restored.count, StationaryCarryForwardPolicy.maximumCatchUpPointCount)
        XCTAssertEqual(restored.last?.timestamp, now)
        XCTAssertEqual(restored.first?.timestamp, now.addingTimeInterval(-743 * 3_600))
    }

    func testScheduledLocationWakeBoundsInvalidAndFarFutureDatesBeforeNanosecondConversion() {
        let maximumDelay: TimeInterval = 24 * 60 * 60
        let cases: [(Date, TimeInterval)] = [
            (start.addingTimeInterval(-1), 1),
            (start, 1),
            (start.addingTimeInterval(0.25), 1),
            (start.addingTimeInterval(90), 90),
            (start.addingTimeInterval(maximumDelay), maximumDelay),
            (.distantFuture, maximumDelay),
            (Date(timeIntervalSinceReferenceDate: .nan), 1),
            (Date(timeIntervalSinceReferenceDate: .infinity), maximumDelay),
            (Date(timeIntervalSinceReferenceDate: -.infinity), 1)
        ]
        for (date, expected) in cases {
            let delay = ScheduledLocationWakePolicy.delay(until: date, now: start)
            XCTAssertEqual(delay, expected)
            XCTAssertTrue(delay.isFinite)
            XCTAssertLessThan(delay * 1_000_000_000, Double(UInt64.max))
            XCTAssertGreaterThan(UInt64(delay * 1_000_000_000), 0)
        }
        for invalidClock in [Double.nan, .infinity, -.infinity] {
            let delay = ScheduledLocationWakePolicy.delay(
                until: start, now: Date(timeIntervalSinceReferenceDate: invalidClock)
            )
            XCTAssertTrue(delay.isFinite)
            XCTAssertTrue((1...maximumDelay).contains(delay))
        }
        for minimum in [Double.nan, .infinity, -.infinity, -1, 0, maximumDelay * 2] {
            let delay = ScheduledLocationWakePolicy.delay(
                until: start, now: start, minimumDelay: minimum
            )
            XCTAssertTrue(delay.isFinite)
            XCTAssertTrue((1...maximumDelay).contains(delay))
        }
    }

    @MainActor
    func testBoundedScheduledLocationWakeDoesNotAdvanceTheOriginalDueDate() throws {
        try withTemporaryStore { store, directory, defaults in
            defaults.set(true, forKey: "automaticGPXExportEnabled")
            let settings = AppSettings(
                defaults: defaults, cloud: nil, notificationCenter: NotificationCenter(),
                usesPrivateMetadataCloudSync: true
            )
            let service = DailyGPXExportService(
                defaults: defaults, settings: settings, store: store,
                localDirectoryOverride: directory, hasFullAccess: { true }
            )
            let dueDate = Date.distantFuture
            defaults.set(dueDate, forKey: "nextScheduledLocationCaptureRetryDate")
            let scheduledDate = try XCTUnwrap(service.nextScheduledLocationCaptureDate(now: start))
            let firstWake = start.addingTimeInterval(
                ScheduledLocationWakePolicy.delay(until: scheduledDate, now: start)
            )
            XCTAssertLessThan(firstWake, dueDate)
            XCTAssertFalse(service.timedLocationUpdateIsDue(now: firstWake))
            XCTAssertEqual(service.nextScheduledLocationCaptureDate(now: firstWake), dueDate)
            XCTAssertEqual(
                defaults.object(forKey: "nextScheduledLocationCaptureRetryDate") as? Date,
                dueDate
            )
            XCTAssertTrue(service.timedLocationUpdateIsDue(now: dueDate))
        }
    }

    func testStagedCaptureAdmissionBoundariesAndFinalCap() {
        let phases: [(TimeInterval, Bool, Double)] = [
            (0, false, 50), (3.999, false, 50),
            (4, false, 150), (7.999, false, 150),
            (8, false, 500), (11.999, false, 500),
            (12, true, 1_000)
        ]
        for (elapsed, deadline, maximum) in phases {
            XCTAssertEqual(LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(
                elapsed: elapsed, atDeadline: deadline
            ), maximum)
            let now = start.addingTimeInterval(elapsed)
            XCTAssertTrue(LocationCaptureAccuracyPolicy.accepts(
                point(at: now, accuracy: maximum), startedAt: start,
                now: now, atDeadline: deadline
            ))
            XCTAssertFalse(LocationCaptureAccuracyPolicy.accepts(
                point(at: now, accuracy: maximum + 0.01), startedAt: start,
                now: now, atDeadline: deadline
            ))
        }
    }

    func testNewCaptureCapDoesNotInvalidateHistoricalGPX() {
        let oldPoint = point(at: start, accuracy: 3_000)
        XCTAssertTrue(oldPoint.canBeWrittenToGPX)
        XCTAssertTrue(oldPoint.isApproximateLocation)
        XCTAssertFalse(LocationCaptureAccuracyPolicy.accepts(
            oldPoint, startedAt: start, now: start, atDeadline: true
        ))
        XCTAssertEqual(LocationPoint.maximumGPXHorizontalAccuracyMeters, 3_000)
        XCTAssertEqual(LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters, 1_000)
    }

    func testStationaryCarryForwardUsesNewCapWithoutChangingReportedAccuracy() {
        for accuracy in [600.0, 1_000, 1_001, 3_000] {
            let anchor = point(at: start, accuracy: accuracy)
            XCTAssertTrue(anchor.canBeWrittenToGPX)
            let carried = StationaryCarryForwardPolicy.points(
                from: anchor, through: start.addingTimeInterval(3_600),
                intervalSeconds: 3_600, isEnabled: true
            )
            if accuracy <= 1_000 {
                XCTAssertEqual(carried.count, 1)
                XCTAssertEqual(carried.first?.horizontalAccuracy, accuracy)
                XCTAssertEqual(carried.first?.source, .stationaryInterval)
            } else {
                XCTAssertTrue(carried.isEmpty)
            }
        }
    }

    func testCurrentCandidateSelectionDoesNotPreferAnOldTrainPosition() throws {
        let now = start.addingTimeInterval(12)
        let oldAccurate = point(at: start.addingTimeInterval(1), accuracy: 80)
        let freshApproximate = point(at: start.addingTimeInterval(10), accuracy: 600)
        let future = point(at: now.addingTimeInterval(1), accuracy: 8)
        let best = try XCTUnwrap(LocationCaptureAccuracyPolicy.bestCurrentObservation(
            [oldAccurate, freshApproximate, future], requestedAt: start,
            now: now, maximumAccuracy: 1_000
        ))
        XCTAssertEqual(best.id, freshApproximate.id)
        XCTAssertEqual(best.timestamp, freshApproximate.timestamp)
        XCTAssertNil(LocationCaptureAccuracyPolicy.bestCurrentObservation(
            [oldAccurate, future], requestedAt: start,
            now: now, maximumAccuracy: 1_000
        ))
    }

    func testStagedCaptureRejectsSyntheticAndInvalidCandidates() {
        let synthetic = LocationPoint(
            timestamp: start, latitude: 51.5074, longitude: -0.1278,
            horizontalAccuracy: 8, source: .stationaryInterval
        )
        for candidate in [synthetic, point(at: start, accuracy: -1),
                          point(at: start, accuracy: .nan),
                          point(at: start.addingTimeInterval(1), accuracy: 8)] {
            XCTAssertFalse(LocationCaptureAccuracyPolicy.accepts(
                candidate, startedAt: start, now: start, atDeadline: true
            ))
        }
    }

    func testContinuousSessionStoresCoarseFirstFixAndKeepsSeekingPrecision() throws {
        var session = ContinuousRecordingCaptureState()
        let endDate = try XCTUnwrap(session.begin(at: start, duration: 90))
        XCTAssertEqual(endDate, start.addingTimeInterval(90))
        XCTAssertNil(session.standardUpdateDistanceFilterMeters)
        let startedAt = try XCTUnwrap(session.startedAt)
        let samples = [
            LocationUpdateSample(timestamp: start.addingTimeInterval(-540),
                                 latitude: 51.5074, longitude: -0.1278,
                                 altitude: 0, horizontalAccuracy: 8),
            LocationUpdateSample(timestamp: start.addingTimeInterval(1),
                                 latitude: 51.5074, longitude: -0.1278,
                                 altitude: 0, horizontalAccuracy: 600)
        ]
        let batch = LocationUpdateBatch.plan(
            samples: samples, relativeTo: start.addingTimeInterval(2),
            isTimedRecording: true, hadPendingRefinement: false,
            acceptanceContext: .precise(startedAt: startedAt)
        )
        let persisted = batch.points.filter {
            LocationPointRecordingPolicy.shouldPersist(
                $0, isTimedRecording: true, isPassiveLowPowerDelivery: false,
                wasRefinementRequest: false
            )
        }
        XCTAssertEqual(persisted.map(\.horizontalAccuracy), [600])
        XCTAssertEqual(persisted.map(\.timestamp), [start.addingTimeInterval(1)])
        XCTAssertFalse(session.didPersist(persisted, at: start.addingTimeInterval(2)))
        XCTAssertFalse(session.hasPersistedInitialObservation)
        XCTAssertNil(session.standardUpdateDistanceFilterMeters)
        let fresh = point(at: start.addingTimeInterval(3))
        XCTAssertTrue(session.didPersist([fresh], at: start.addingTimeInterval(4)))
        XCTAssertTrue(session.hasPersistedInitialObservation)
        XCTAssertEqual(session.standardUpdateDistanceFilterMeters, 20)
    }

    func testContinuousDurationEditsKeepOriginalStartAndFirstObservation() throws {
        var session = ContinuousRecordingCaptureState()
        XCTAssertEqual(session.begin(at: start, duration: 3_600), start.addingTimeInterval(3_600))
        XCTAssertTrue(session.didPersist([point(at: start.addingTimeInterval(1))],
                                         at: start.addingTimeInterval(2)))
        XCTAssertNil(session.begin(at: start.addingTimeInterval(300), duration: 7_200),
                     "An active session cannot be started a second time.")
        XCTAssertEqual(session.endDate(for: 7_200), start.addingTimeInterval(7_200))
        XCTAssertEqual(session.endDate(for: 60), start.addingTimeInterval(60),
                       "A shortened duration can already be elapsed and must be stopped by the recorder.")
        XCTAssertEqual(session.startedAt, start)
        XCTAssertTrue(session.hasPersistedInitialObservation)
        XCTAssertEqual(session.standardUpdateDistanceFilterMeters, 20)
        for invalid in [0, 0.5, -1, 86_401, .infinity, -.infinity, .nan] {
            XCTAssertNil(session.endDate(for: invalid))
            XCTAssertFalse(ContinuousRecordingCaptureState.permits(duration: invalid))
        }
        XCTAssertTrue(ContinuousRecordingCaptureState.permits(duration: 1))
        XCTAssertTrue(ContinuousRecordingCaptureState.permits(duration: 86_400))
    }

    func testContinuousRestoreAndRestartPreserveOnlyTheirOwnFreshnessBoundary() throws {
        var session = ContinuousRecordingCaptureState()
        session.restore(startedAt: start, at: start.addingTimeInterval(30))
        XCTAssertEqual(session.startedAt, start)
        XCTAssertEqual(session.endDate(for: 60), start.addingTimeInterval(60))
        XCTAssertNil(session.standardUpdateDistanceFilterMeters)
        session.cancel()
        XCTAssertNil(session.startedAt)
        let restart = start.addingTimeInterval(300)
        XCTAssertEqual(session.begin(at: restart, duration: 15), restart.addingTimeInterval(15))
        XCTAssertFalse(session.didPersist([point(at: start.addingTimeInterval(1))], at: restart))
        XCTAssertTrue(session.didPersist([point(at: restart)], at: restart))
        session.restore(startedAt: nil, at: restart)
        XCTAssertEqual(session.startedAt, restart)
        XCTAssertFalse(session.hasPersistedInitialObservation)
    }

    func testLowPowerAuthorizationDowngradeExcludesPausedStationaryIntervals() {
        let enabled = LowPowerRecordingPreferencePolicy.value(
            current: false, after: .userSelected(true)
        )
        let active = LowPowerRecordingActivationTransition.state(
            isEnabled: enabled, currentStart: start, isPending: false,
            authorization: .always, availability: .available, now: start
        )
        XCTAssertTrue(active.isRecording)

        let downgradedAt = start.addingTimeInterval(600)
        let retainedIntent = LowPowerRecordingPreferencePolicy.value(
            current: enabled, after: .serviceBecameUnavailable
        )
        let paused = LowPowerRecordingActivationTransition.state(
            isEnabled: retainedIntent, currentStart: active.monitoring.start,
            isPending: active.monitoring.isPending,
            authorization: .whenInUse, availability: .available,
            now: downgradedAt
        )
        XCTAssertTrue(retainedIntent)
        XCTAssertFalse(paused.isRecording)
        XCTAssertTrue(paused.monitoring.isPending)

        let restoredAt = start.addingTimeInterval(3 * 3_600 + 600)
        XCTAssertTrue(StationaryCarryForwardPolicy.points(
            from: point(at: start), through: restoredAt, intervalSeconds: 3_600,
            isEnabled: paused.isRecording, notBefore: paused.monitoring.start
        ).isEmpty)

        let restored = LowPowerRecordingActivationTransition.state(
            isEnabled: retainedIntent, currentStart: paused.monitoring.start,
            isPending: paused.monitoring.isPending,
            authorization: .always, availability: .available, now: restoredAt
        )
        XCTAssertTrue(restored.isRecording)
        XCTAssertFalse(restored.monitoring.isPending)
        XCTAssertEqual(restored.monitoring.start, restoredAt)
        XCTAssertTrue(StationaryCarryForwardPolicy.points(
            from: point(at: start), through: restoredAt, intervalSeconds: 3_600,
            isEnabled: restored.isRecording, notBefore: restored.monitoring.start
        ).isEmpty)

        let resumedPoints = StationaryCarryForwardPolicy.points(
            from: point(at: start),
            through: restoredAt.addingTimeInterval(2 * 3_600),
            intervalSeconds: 3_600, isEnabled: restored.isRecording,
            notBefore: restored.monitoring.start
        )
        XCTAssertEqual(resumedPoints.map(\.timestamp), [1, 2].map {
            restoredAt.addingTimeInterval(TimeInterval($0 * 3_600))
        })
        XCTAssertTrue(resumedPoints.allSatisfy { $0.source == .stationaryInterval })
    }

    func testLowPowerActivationRetainsCadenceWithoutAnAuthorizationInterruption() {
        let refreshed = LowPowerRecordingActivationTransition.state(
            isEnabled: true, currentStart: start, isPending: false,
            authorization: .always, availability: .available,
            now: start.addingTimeInterval(2 * 3_600)
        )
        XCTAssertTrue(refreshed.isRecording)
        XCTAssertEqual(refreshed.monitoring.start, start)
        XCTAssertFalse(refreshed.monitoring.isPending)
        XCTAssertEqual(StationaryCarryForwardPolicy.points(
            from: point(at: start), through: start.addingTimeInterval(2 * 3_600),
            intervalSeconds: 3_600, isEnabled: refreshed.isRecording,
            notBefore: refreshed.monitoring.start
        ).map(\.timestamp), [1, 2].map {
            start.addingTimeInterval(TimeInterval($0 * 3_600))
        })
    }

    func testUserDisabledLowPowerIntentDoesNotReactivateAfterAuthorizationReturns() {
        let enabled = LowPowerRecordingPreferencePolicy.value(
            current: true, after: .userSelected(false)
        )
        let restored = LowPowerRecordingActivationTransition.state(
            isEnabled: enabled, currentStart: nil, isPending: false,
            authorization: .always, availability: .available,
            now: start.addingTimeInterval(4 * 3_600)
        )
        XCTAssertFalse(enabled)
        XCTAssertFalse(restored.isRecording)
        XCTAssertFalse(restored.monitoring.isPending)
        XCTAssertNil(restored.monitoring.start)
        XCTAssertTrue(StationaryCarryForwardPolicy.points(
            from: point(at: start), through: start.addingTimeInterval(4 * 3_600),
            intervalSeconds: 3_600, isEnabled: restored.isRecording,
            notBefore: restored.monitoring.start
        ).isEmpty)
    }

    func testOldCacheCannotEndPreciseCaptureBeforeFreshPointPersists() {
        var capture = PreciseLocationCaptureState()
        XCTAssertTrue(capture.begin(at: start))
        let response = start.addingTimeInterval(1)
        let cache = LocationUpdateSample(
            timestamp: start.addingTimeInterval(-540), latitude: 51.5074,
            longitude: -0.1278, altitude: 0, horizontalAccuracy: 8
        )
        let initial = plan([cache], at: response)
        XCTAssertTrue(initial.points.isEmpty)
        XCTAssertEqual(capture.progress(
            afterPersisting: initial.points, at: response, hasOutstandingRequests: true
        ), .waiting)

        let fresh = point(at: start.addingTimeInterval(3))
        // Receiving a valid sample without committing it is still insufficient.
        XCTAssertEqual(capture.progress(
            afterPersisting: [], at: fresh.timestamp, hasOutstandingRequests: true
        ), .waiting)
        XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: [fresh], requestedAt: start, responseAt: fresh.timestamp
        ))
        XCTAssertEqual(capture.progress(
            afterPersisting: [fresh], at: fresh.timestamp, hasOutstandingRequests: false
        ), .succeeded)
        capture.cancel()
        XCTAssertFalse(capture.isActive)
    }

    func testCoarseAndInvalidUpdatesWaitWithinOriginalDeadline() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        for accuracy in [-1, .nan, .infinity, 3_001, 12_000] {
            let candidate = point(at: start.addingTimeInterval(1), accuracy: accuracy)
            XCTAssertFalse(candidate.canBeWrittenToGPX)
            XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: [candidate], requestedAt: start,
                responseAt: start.addingTimeInterval(2)
            ))
            XCTAssertEqual(capture.progress(
                afterPersisting: [], at: start.addingTimeInterval(2),
                hasOutstandingRequests: true
            ), .waiting)
        }
        XCTAssertEqual(capture.progress(
            afterPersisting: [], at: start.addingTimeInterval(12),
            hasOutstandingRequests: true
        ), .timedOut)
    }

    func testAdaptiveAccuracyBoundaryKeepsFreshCoarseFixEligibleWithoutEndingPrecisionWait() {
        XCTAssertEqual(LocationPoint.preciseHorizontalAccuracyMeters, 150)
        XCTAssertEqual(LocationPoint.maximumGPXHorizontalAccuracyMeters, 3_000)
        XCTAssertEqual(LocationUpdateBatch.preferredOneShotHorizontalAccuracyMeters, 50)
        XCTAssertFalse(point(at: start, accuracy: 150).isApproximateLocation)

        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        for accuracy in [151.0, 600, 1_200, 3_000] {
            let candidate = point(at: start.addingTimeInterval(1), accuracy: accuracy)
            XCTAssertTrue(candidate.canBeWrittenToGPX)
            XCTAssertTrue(candidate.isApproximateLocation)
            XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: [candidate], requestedAt: start,
                responseAt: start.addingTimeInterval(2)
            ))
            XCTAssertFalse(LocationUpdateBatch.persistedPreciseOneShotSucceeded(
                persistedPoints: [candidate], requestedAt: start,
                responseAt: start.addingTimeInterval(2)
            ))
            XCTAssertEqual(capture.progress(
                afterPersisting: [candidate], at: start.addingTimeInterval(2),
                hasOutstandingRequests: false
            ), .waiting)
        }
        XCTAssertFalse(point(at: start, accuracy: 3_001).canBeWrittenToGPX)
        XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
    }

    func testPassiveCoarsePlanRequestsRefinementWithinWiderStorageBoundary() throws {
        let sample = LocationUpdateSample(
            timestamp: start, latitude: 51.5074, longitude: -0.1278,
            altitude: 10, horizontalAccuracy: 600
        )
        let batch = LocationUpdateBatch.plan(
            samples: [sample], relativeTo: start, isTimedRecording: false,
            hadPendingRefinement: false,
            acceptanceContext: .passiveLowPower(enabledAt: start, lastPersistedAt: nil)
        )
        let candidate = try XCTUnwrap(batch.points.first)
        XCTAssertTrue(candidate.canBeWrittenToGPX)
        XCTAssertTrue(batch.shouldRequestRefinement)
        XCTAssertTrue(LowPowerRefinementPolicy.shouldRequest(
            coarsePlanRequested: batch.shouldRequestRefinement,
            persistedPointCount: 1
        ))
        let refining = plan([sample], at: start)
        XCTAssertFalse(refining.shouldRequestRefinement,
                       "A coarse response must not start or extend a second precision window.")
    }

    func testCoarseGPXRoundTripPreservesActualAccuracyAndObservationTime() throws {
        let observation = point(at: start.addingTimeInterval(1), accuracy: 600)
        let xml = GPXExporter.string(
            points: [observation], name: "Travel approximation",
            preservingPointIdentifiers: true
        )
        let imported = try GPXImporter.points(
            from: Data(xml.utf8), preservingPointIdentifiers: true
        )
        XCTAssertEqual(imported.count, 1)
        let retained = try XCTUnwrap(imported.first)
        XCTAssertEqual(retained.id, observation.id)
        XCTAssertEqual(retained.timestamp, observation.timestamp)
        XCTAssertEqual(retained.horizontalAccuracy, 600)
        XCTAssertEqual(retained.latitude, observation.latitude)
        XCTAssertEqual(retained.longitude, observation.longitude)
        XCTAssertTrue(retained.isApproximateLocation)
    }

    func testCoalescedRequestAndRepeatedVisitDoNotExtendDeadline() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        for offset in [2.0, 7.0, 11.0, 12.0] {
            XCTAssertFalse(capture.begin(at: start.addingTimeInterval(offset)))
            XCTAssertEqual(capture.startedAt, start)
            XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
        }
        XCTAssertEqual(capture.progress(
            afterPersisting: [], at: start.addingTimeInterval(12),
            hasOutstandingRequests: true
        ), .timedOut)
    }

    func testLaterWaiterNeedsItsOwnFreshPointWithinSharedDeadline() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        let laterRequest = start.addingTimeInterval(6)
        let firstPoint = point(at: start.addingTimeInterval(1))
        XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: [firstPoint], requestedAt: start, responseAt: laterRequest
        ))
        XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: [firstPoint], requestedAt: laterRequest, responseAt: laterRequest
        ))
        XCTAssertEqual(capture.progress(
            afterPersisting: [firstPoint], at: laterRequest, hasOutstandingRequests: true
        ), .waiting)
        let secondPoint = point(at: start.addingTimeInterval(7))
        XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: [secondPoint], requestedAt: laterRequest,
            responseAt: secondPoint.timestamp
        ))
        XCTAssertEqual(capture.progress(
            afterPersisting: [secondPoint], at: secondPoint.timestamp,
            hasOutstandingRequests: false
        ), .succeeded)
    }

    func testCancelledCaptureIgnoresLateFixAndNewCaptureGetsNewWindow() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        capture.cancel()
        XCTAssertEqual(capture.progress(
            afterPersisting: [point(at: start.addingTimeInterval(2))],
            at: start.addingTimeInterval(2), hasOutstandingRequests: false
        ), .idle)
        let restart = start.addingTimeInterval(20)
        XCTAssertTrue(capture.begin(at: restart))
        XCTAssertEqual(capture.deadline, restart.addingTimeInterval(12))
        XCTAssertEqual(capture.progress(
            afterPersisting: [point(at: start.addingTimeInterval(2))],
            at: restart, hasOutstandingRequests: false
        ), .waiting)
    }

    func testShortRequestCompletionNeverStopsOwnedContinuousRecording() {
        XCTAssertFalse(PreciseLocationCaptureState.shouldStopStandardUpdates(
            hasTimedRecording: true
        ))
        XCTAssertTrue(PreciseLocationCaptureState.shouldStopStandardUpdates(
            hasTimedRecording: false
        ))
    }

    func testPreciseBatchFiltersCacheAndFutureThenPreservesChronology() {
        let timestamps = [-3.0, 3.0, 1.0, 8.0, -2.0]
        let samples = timestamps.map {
            LocationUpdateSample(
                timestamp: start.addingTimeInterval($0), latitude: 51.5074,
                longitude: -0.1278, altitude: 0, horizontalAccuracy: 8
            )
        }
        let result = plan(samples, at: start.addingTimeInterval(4))
        XCTAssertEqual(result.points.map { $0.timestamp.timeIntervalSince(start) }, [-2, 1, 3])
        XCTAssertEqual(result.points.last?.source, .refinedGPS)
        XCTAssertFalse(result.shouldRequestRefinement)
    }

    func testDelayedPassiveHistoryRemainsEligibleOutsidePreciseWindow() {
        let historical = LocationUpdateSample(
            timestamp: start.addingTimeInterval(-3_600), latitude: 51.5074,
            longitude: -0.1278, altitude: 0, horizontalAccuracy: 120
        )
        let passive = LocationUpdateBatch.plan(
            samples: [historical], relativeTo: start, isTimedRecording: false,
            hadPendingRefinement: false,
            acceptanceContext: .passiveLowPower(
                enabledAt: start.addingTimeInterval(-7_200),
                lastPersistedAt: start.addingTimeInterval(-5_000)
            )
        )
        XCTAssertEqual(passive.points.map(\.timestamp), [historical.timestamp])
        XCTAssertTrue(plan([historical], at: start).points.isEmpty)
    }

    func testExpiredCaptureCannotSucceedFromLateDurablePoint() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        XCTAssertEqual(capture.progress(
            afterPersisting: [point(at: start.addingTimeInterval(11))],
            at: start.addingTimeInterval(12), hasOutstandingRequests: false
        ), .timedOut)
    }

    func testReducedAccuracyCancelsWindowAndRestoringPermissionDoesNotRestartIt() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        XCTAssertFalse(capture.updateAuthorization(isAuthorized: true, hasFullAccuracy: true))
        XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
        XCTAssertTrue(capture.updateAuthorization(isAuthorized: true, hasFullAccuracy: false))
        XCTAssertFalse(capture.isActive)
        XCTAssertNil(capture.deadline)
        XCTAssertFalse(capture.updateAuthorization(isAuthorized: true, hasFullAccuracy: true))
        XCTAssertFalse(capture.isActive)
        XCTAssertEqual(capture.progress(
            afterPersisting: [point(at: start.addingTimeInterval(2))],
            at: start.addingTimeInterval(2), hasOutstandingRequests: false
        ), .idle)
    }

    func testRevokedLocationAccessCancelsEvenWithFullAccuracyFlag() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        XCTAssertTrue(capture.updateAuthorization(isAuthorized: false, hasFullAccuracy: true))
        XCTAssertFalse(capture.isActive)
    }

    @MainActor
    private func withTemporaryStore(
        _ body: @MainActor (TrackStore, URL, UserDefaults) throws -> Void
    ) throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocationAccuracy-\(identifier)", isDirectory: true)
        let suite = "LocationAccuracy.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try body(TrackStore(storageDirectory: directory, defaults: defaults), directory, defaults)
    }

    @MainActor
    func testFreshCaptureThirtySecondsAfterMovingPreservesBothLocations() throws {
        // Equal accuracy previously discarded this point; better accuracy
        // replaced the earlier, genuinely different place. Both must append.
        for accuracy in [8.0, 4.0] {
            try withTemporaryStore { store, directory, defaults in
                let previous = point(at: start)
                let current = LocationPoint(
                    timestamp: start.addingTimeInterval(30), latitude: 51.5083,
                    longitude: previous.longitude, horizontalAccuracy: accuracy,
                    source: .refinedGPS
                )
                XCTAssertGreaterThan(previous.distance(to: current), 99)
                XCTAssertLessThan(previous.distance(to: current), 101)
                XCTAssertTrue(store.append(previous))
                XCTAssertTrue(store.appendLiveObservation(
                    current, requestedAt: start.addingTimeInterval(29),
                    responseAt: current.timestamp
                ))
                XCTAssertEqual(store.points.map(\.id), [previous.id, current.id])
                XCTAssertEqual(store.points.first?.latitude, previous.latitude)
                XCTAssertEqual(store.points.last?.latitude, current.latitude)
                let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertEqual(reloaded.points.map(\.id), [previous.id, current.id])
                XCTAssertEqual(reloaded.points.map(\.timestamp), [previous.timestamp, current.timestamp])
            }
        }
    }

    @MainActor
    func testSamePlaceFreshObservationIsDurableBeforeRequestSucceeds() throws {
        try withTemporaryStore { store, directory, defaults in
            let previous = point(at: start)
            let requestedAt = start.addingTimeInterval(29)
            let current = point(at: start.addingTimeInterval(30))
            var capture = PreciseLocationCaptureState()
            capture.begin(at: requestedAt)
            XCTAssertTrue(store.append(previous))
            XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: store.points, requestedAt: requestedAt,
                responseAt: current.timestamp
            ))
            XCTAssertTrue(store.appendLiveObservation(
                current, requestedAt: requestedAt, responseAt: current.timestamp
            ))
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            let committed = reloaded.points.filter { $0.id == current.id }
            XCTAssertEqual(reloaded.points.count, 2)
            XCTAssertEqual(committed.first?.timestamp, current.timestamp)
            XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: committed, requestedAt: requestedAt,
                responseAt: current.timestamp
            ))
            XCTAssertEqual(capture.progress(
                afterPersisting: committed, at: current.timestamp, hasOutstandingRequests: false
            ), .succeeded)
        }
    }

    @MainActor
    func testLiveObservationRejectsOldOverLimitAndRepeatedIdentity() throws {
        try withTemporaryStore { store, _, _ in
            XCTAssertFalse(store.appendLiveObservation(
                point(at: start.addingTimeInterval(-540)),
                requestedAt: start, responseAt: start.addingTimeInterval(1)
            ))
            for accuracy in [-1.0, 3_001.0, Double.nan] {
                XCTAssertFalse(store.appendLiveObservation(
                    point(at: start.addingTimeInterval(1), accuracy: accuracy),
                    requestedAt: start, responseAt: start.addingTimeInterval(1)
                ))
            }
            XCTAssertTrue(store.points.isEmpty)
            let fresh = point(at: start.addingTimeInterval(1))
            XCTAssertTrue(store.appendLiveObservation(
                fresh, requestedAt: start, responseAt: fresh.timestamp
            ))
            XCTAssertFalse(store.appendLiveObservation(
                fresh, requestedAt: start, responseAt: fresh.timestamp
            ))
            XCTAssertEqual(store.points.map(\.id), [fresh.id])
        }
    }

    @MainActor
    func testSameTimestampCoarseRefinementPreservesIdentityAndDurableBestFix() throws {
        try withTemporaryStore { store, directory, defaults in
            let timestamp = start.addingTimeInterval(1)
            let coarse = point(at: timestamp, accuracy: 600)
            let precise = LocationPoint(
                timestamp: timestamp, latitude: coarse.latitude + 0.01,
                longitude: coarse.longitude, horizontalAccuracy: 8, source: .refinedGPS
            )
            XCTAssertTrue(store.appendLiveObservation(
                coarse, requestedAt: start, responseAt: timestamp
            ))
            XCTAssertTrue(store.appendLiveObservation(
                precise, requestedAt: start, responseAt: timestamp
            ))
            XCTAssertEqual(store.points.count, 1)
            let retained = try XCTUnwrap(store.points.first)
            XCTAssertEqual(retained.id, coarse.id)
            XCTAssertEqual(retained.horizontalAccuracy, 8)
            XCTAssertEqual(retained.latitude, precise.latitude)
            XCTAssertFalse(store.appendLiveObservation(
                point(at: timestamp, accuracy: 1_200), requestedAt: start,
                responseAt: timestamp
            ), "A later coarse callback for the same sample must not restore the approximation.")
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.points.map(\.cloudPayloadVersion), [retained.cloudPayloadVersion])
        }
    }

    @MainActor
    func testRepeatedSystemSampleWithNewUUIDAndBatchRoleIsStoredOnlyOnce() throws {
        try withTemporaryStore { store, directory, defaults in
            let sample = LocationUpdateSample(
                timestamp: start.addingTimeInterval(1), latitude: 51.5074,
                longitude: -0.1278, altitude: 30, horizontalAccuracy: 8
            )
            let laterSample = LocationUpdateSample(
                timestamp: start.addingTimeInterval(2), latitude: sample.latitude,
                longitude: sample.longitude, altitude: sample.altitude,
                horizontalAccuracy: sample.horizontalAccuracy
            )
            let first = try XCTUnwrap(plan([sample, laterSample], at: start.addingTimeInterval(3)).points.first)
            let repeated = try XCTUnwrap(plan([sample], at: start.addingTimeInterval(4)).points.first)
            XCTAssertNotEqual(first.id, repeated.id)
            XCTAssertNotEqual(first.source, repeated.source)
            XCTAssertTrue(store.appendLiveObservation(
                first, requestedAt: start, responseAt: start.addingTimeInterval(3)
            ))
            XCTAssertFalse(store.appendLiveObservation(
                repeated, requestedAt: start, responseAt: start.addingTimeInterval(4)
            ))
            XCTAssertEqual(store.points.map(\.id), [first.id])
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.points.map(\.id), [first.id])
            XCTAssertFalse(reloaded.appendLiveObservation(
                repeated, requestedAt: start, responseAt: start.addingTimeInterval(5)
            ))
        }
    }

    @MainActor
    func testSamePlaceLaterSampleRemainsDistinctAndCompletesOnlyFreshWaiter() throws {
        try withTemporaryStore { store, directory, defaults in
            var capture = PreciseLocationCaptureState()
            capture.begin(at: start)
            let laterRequest = start.addingTimeInterval(6)
            XCTAssertFalse(capture.begin(at: laterRequest))
            let initialSample = LocationUpdateSample(
                timestamp: start.addingTimeInterval(1), latitude: 51.5074,
                longitude: -0.1278, altitude: 30, horizontalAccuracy: 8
            )
            let initial = try XCTUnwrap(plan([initialSample], at: laterRequest).points.first)
            XCTAssertTrue(store.appendLiveObservation(
                initial, requestedAt: start, responseAt: laterRequest
            ))
            XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: [initial], requestedAt: laterRequest, responseAt: laterRequest
            ))
            let replay = try XCTUnwrap(plan([initialSample], at: laterRequest).points.first)
            XCTAssertNotEqual(initial.id, replay.id)
            XCTAssertFalse(store.appendLiveObservation(
                replay, requestedAt: start, responseAt: laterRequest
            ))
            XCTAssertEqual(capture.progress(
                afterPersisting: [], at: laterRequest, hasOutstandingRequests: true
            ), .waiting)

            let freshSample = LocationUpdateSample(
                timestamp: start.addingTimeInterval(7), latitude: initialSample.latitude,
                longitude: initialSample.longitude, altitude: initialSample.altitude,
                horizontalAccuracy: initialSample.horizontalAccuracy
            )
            let fresh = try XCTUnwrap(plan([freshSample], at: freshSample.timestamp).points.first)
            XCTAssertTrue(store.appendLiveObservation(
                fresh, requestedAt: start, responseAt: fresh.timestamp
            ))
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.points.map(\.timestamp), [initial.timestamp, fresh.timestamp])
            let newlyCommitted = reloaded.points.filter { $0.id == fresh.id }
            XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: newlyCommitted, requestedAt: laterRequest, responseAt: fresh.timestamp
            ))
            XCTAssertEqual(capture.progress(
                afterPersisting: newlyCommitted, at: fresh.timestamp, hasOutstandingRequests: false
            ), .succeeded)
            XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
        }
    }

    @MainActor
    func testDefaultCoarseRefinementStillPreservesRecordIdentity() throws {
        try withTemporaryStore { store, directory, defaults in
            let coarse = LocationPoint(
                timestamp: start, latitude: 51.5074, longitude: -0.1278,
                horizontalAccuracy: 100, source: .significantChange
            )
            let refined = point(at: start.addingTimeInterval(10))
            XCTAssertTrue(store.append(coarse))
            XCTAssertTrue(store.append(refined))
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.points.map(\.id), [coarse.id])
            XCTAssertEqual(reloaded.points.first?.horizontalAccuracy, refined.horizontalAccuracy)
            XCTAssertEqual(reloaded.points.first?.timestamp, refined.timestamp)
        }
    }

    @MainActor
    func testMixedPreciseAndPassiveBatchPreservesHistoryBeforeFreshObservation() throws {
        try withTemporaryStore { store, directory, defaults in
            let baseline = point(at: start.addingTimeInterval(-600))
            XCTAssertTrue(store.append(baseline))
            let history = LocationUpdateSample(
                timestamp: start.addingTimeInterval(-300), latitude: 51.5174,
                longitude: -0.1278, altitude: 0, horizontalAccuracy: 20
            )
            let fresh = LocationUpdateSample(
                timestamp: start.addingTimeInterval(1), latitude: 51.5274,
                longitude: -0.1278, altitude: 0, horizontalAccuracy: 8
            )
            let samples = [fresh, history]
            let now = start.addingTimeInterval(2)
            let delayed = LocationUpdateBatch.delayedPassivePointsDuringPreciseCapture(
                samples: samples, relativeTo: now, preciseStartedAt: start,
                enabledAt: start.addingTimeInterval(-7_200),
                lastPersistedAt: store.latestPoint(notAfter: now)?.timestamp
            )
            let current = plan(samples, at: now).points
            XCTAssertEqual(delayed.map(\.timestamp), [history.timestamp])
            XCTAssertEqual(delayed.map(\.source), [.significantChange])
            XCTAssertEqual(current.map(\.timestamp), [fresh.timestamp])
            XCTAssertTrue(Set(delayed.map(\.timestamp)).isDisjoint(with: current.map(\.timestamp)))
            for candidate in delayed { XCTAssertTrue(store.appendLowPowerEvent(candidate)) }
            for candidate in current {
                XCTAssertTrue(store.appendLiveObservation(candidate, requestedAt: start, responseAt: now))
            }
            let reloaded = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.points.map(\.timestamp), [baseline.timestamp, history.timestamp, fresh.timestamp])
            XCTAssertTrue(LocationUpdateBatch.persistedOneShotSucceeded(
                persistedPoints: current, requestedAt: start, responseAt: now
            ))
        }
    }

    func testOnlyDelayedHistoryCannotCompletePreciseRequestOrExtendItsDeadline() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        let now = start.addingTimeInterval(5)
        let historical = LocationUpdateSample(
            timestamp: start.addingTimeInterval(-300), latitude: 51.5174,
            longitude: -0.1278, altitude: 0, horizontalAccuracy: 20
        )
        let delayed = LocationUpdateBatch.delayedPassivePointsDuringPreciseCapture(
            samples: [historical], relativeTo: now, preciseStartedAt: start,
            enabledAt: start.addingTimeInterval(-7_200),
            lastPersistedAt: start.addingTimeInterval(-600)
        )
        let current = plan([historical], at: now)
        XCTAssertEqual(delayed.count, 1)
        XCTAssertTrue(current.points.isEmpty)
        XCTAssertFalse(current.shouldRequestRefinement)
        XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: current.points, requestedAt: start.addingTimeInterval(-600),
            responseAt: now
        ))
        XCTAssertEqual(capture.progress(
            afterPersisting: current.points, at: now, hasOutstandingRequests: true
        ), .waiting)
        XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
    }

    func testBorrowedContinuousStreamRestoresDistanceFilterAfterSuccess() {
        var capture = PreciseLocationCaptureState()
        XCTAssertEqual(capture.standardUpdateDistanceFilterMeters, 20)
        capture.begin(at: start)
        XCTAssertNil(capture.standardUpdateDistanceFilterMeters)
        XCTAssertFalse(capture.begin(at: start.addingTimeInterval(8)))
        XCTAssertEqual(capture.deadline, start.addingTimeInterval(12))
        XCTAssertEqual(capture.progress(
            afterPersisting: [point(at: start.addingTimeInterval(9))],
            at: start.addingTimeInterval(9), hasOutstandingRequests: false
        ), .succeeded)
        capture.cancel()
        XCTAssertEqual(capture.standardUpdateDistanceFilterMeters, 20)
        XCTAssertFalse(PreciseLocationCaptureState.shouldStopStandardUpdates(hasTimedRecording: true))
    }

    func testBorrowedContinuousStreamRestoresDistanceFilterAfterTimeoutOrCancellation() {
        var capture = PreciseLocationCaptureState()
        capture.begin(at: start)
        XCTAssertNil(capture.standardUpdateDistanceFilterMeters)
        XCTAssertEqual(capture.progress(
            afterPersisting: [], at: start.addingTimeInterval(12), hasOutstandingRequests: true
        ), .timedOut)
        capture.cancel()
        XCTAssertEqual(capture.standardUpdateDistanceFilterMeters, 20)
        XCTAssertFalse(PreciseLocationCaptureState.shouldStopStandardUpdates(hasTimedRecording: true))

        capture.begin(at: start.addingTimeInterval(20))
        XCTAssertNil(capture.standardUpdateDistanceFilterMeters)
        capture.cancel()
        XCTAssertEqual(capture.standardUpdateDistanceFilterMeters, 20)
        XCTAssertFalse(PreciseLocationCaptureState.shouldStopStandardUpdates(hasTimedRecording: true))
    }

    func testLowPowerDepartureRegionPolicyAdaptsRadiusAndSkipsSmallJitter() throws {
        XCTAssertEqual(
            LowPowerDepartureRegionPolicy.targetRadius(forHorizontalAccuracy: 10, maximumSupportedDistance: 5_000),
            200
        )
        XCTAssertEqual(
            LowPowerDepartureRegionPolicy.targetRadius(forHorizontalAccuracy: 260, maximumSupportedDistance: 5_000),
            360
        )
        XCTAssertEqual(
            LowPowerDepartureRegionPolicy.targetRadius(forHorizontalAccuracy: 800, maximumSupportedDistance: 5_000),
            500
        )
        XCTAssertEqual(
            LowPowerDepartureRegionPolicy.targetRadius(forHorizontalAccuracy: 800, maximumSupportedDistance: 300),
            300
        )

        let anchor = point(at: start, accuracy: 12)
        let initial = try XCTUnwrap(LowPowerDepartureRegionPolicy.updatedRegion(
            for: anchor, existingCenter: nil, existingRadius: nil, maximumSupportedDistance: 5_000
        ))
        XCTAssertEqual(initial.latitude, anchor.latitude)
        XCTAssertEqual(initial.longitude, anchor.longitude)
        XCTAssertEqual(initial.radiusMeters, 200)

        let tinyJitter = LocationPoint(
            timestamp: start.addingTimeInterval(60),
            latitude: anchor.latitude + 0.0001, longitude: anchor.longitude,
            horizontalAccuracy: 15, source: .refinedGPS
        )
        XCTAssertNil(LowPowerDepartureRegionPolicy.updatedRegion(
            for: tinyJitter,
            existingCenter: (initial.latitude, initial.longitude),
            existingRadius: initial.radiusMeters,
            maximumSupportedDistance: 5_000
        ), "Minor coordinate jitter inside 50 m must not churn region monitoring.")

        let moved = LocationPoint(
            timestamp: start.addingTimeInterval(300),
            latitude: anchor.latitude + 0.003, longitude: anchor.longitude,
            horizontalAccuracy: 10, source: .refinedGPS
        )
        let recentered = try XCTUnwrap(LowPowerDepartureRegionPolicy.updatedRegion(
            for: moved,
            existingCenter: (initial.latitude, initial.longitude),
            existingRadius: initial.radiusMeters,
            maximumSupportedDistance: 5_000
        ))
        XCTAssertEqual(recentered.latitude, moved.latitude)
        XCTAssertEqual(recentered.radiusMeters, 200)
    }

    func testPassiveLowPowerAcceptsMinorForwardClockSkewAndRetroactiveVisits() {
        let enabledAt = start.addingTimeInterval(-3_600)
        let lastPersistedAt = start.addingTimeInterval(-60)
        XCTAssertTrue(PassiveLocationSamplePolicy.accepts(
            timestamp: start.addingTimeInterval(0.25),
            now: start, enabledAt: enabledAt, lastPersistedAt: lastPersistedAt
        ))
        XCTAssertFalse(PassiveLocationSamplePolicy.accepts(
            timestamp: start.addingTimeInterval(1.0),
            now: start, enabledAt: enabledAt, lastPersistedAt: lastPersistedAt
        ))
        XCTAssertTrue(PassiveLocationSamplePolicy.acceptsVisit(
            timestamp: start.addingTimeInterval(-600),
            now: start, enabledAt: enabledAt
        ))
        XCTAssertTrue(PassiveLocationSamplePolicy.acceptsVisit(
            timestamp: start.addingTimeInterval(0.25),
            now: start, enabledAt: enabledAt
        ))
        XCTAssertFalse(PassiveLocationSamplePolicy.acceptsVisit(
            timestamp: enabledAt.addingTimeInterval(-1),
            now: start, enabledAt: enabledAt
        ))
        XCTAssertFalse(PassiveLocationSamplePolicy.acceptsVisit(
            timestamp: start.addingTimeInterval(1.0),
            now: start, enabledAt: enabledAt
        ))
    }

    @MainActor
    func testTrackStoreAwaitInitialLocalLoadCompletesDeferredSQLiteRead() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeferredLoad-\(identifier)", isDirectory: true)
        let suite = "DeferredLoad.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let saved = point(at: start)
        do {
            let writer = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertTrue(writer.append(saved))
        }
        let deferred = TrackStore(storageDirectory: directory, defaults: defaults, deferInitialLocalLoad: true)
        await deferred.awaitInitialLocalLoadIfNeeded()
        XCTAssertFalse(deferred.isLoadingHistory)
        XCTAssertEqual(deferred.latestPoint(notAfter: start.addingTimeInterval(60))?.id, saved.id)
    }

    #if os(iOS)
    private final class RecorderManager: CLLocationManager {
        private weak var storedDelegate: (any CLLocationManagerDelegate)?
        override var delegate: (any CLLocationManagerDelegate)? {
            get { storedDelegate }
            set { storedDelegate = newValue }
        }
        var suppliedAuthorization: CLAuthorizationStatus = .authorizedWhenInUse
        var suppliedAccuracy: CLAccuracyAuthorization = .fullAccuracy
        var suppliedLocation: CLLocation?
        var suppliedMaximumRegionMonitoringDistance: CLLocationDistance = 5_000
        var starts = 0
        var stops = 0
        var authorizationRequests = 0
        var regionMonitoringStarts = 0
        private(set) var isUpdating = false
        private(set) var isPaused = false
        private(set) var monitorsSignificantChanges = false
        private(set) var monitorsVisits = false
        private(set) var monitoredRegionsByID: [String: CLRegion] = [:]
        override var authorizationStatus: CLAuthorizationStatus { suppliedAuthorization }
        override var accuracyAuthorization: CLAccuracyAuthorization { suppliedAccuracy }
        override var location: CLLocation? { suppliedLocation }
        override var maximumRegionMonitoringDistance: CLLocationDistance { suppliedMaximumRegionMonitoringDistance }
        override var monitoredRegions: Set<CLRegion> { Set(monitoredRegionsByID.values) }
        override var allowsBackgroundLocationUpdates: Bool {
            get { simulatesBackgroundUpdates }
            set { simulatesBackgroundUpdates = newValue }
        }
        private var simulatesBackgroundUpdates = false
        override func startUpdatingLocation() { starts += 1; isUpdating = true; isPaused = false }
        override func stopUpdatingLocation() { stops += 1; isUpdating = false; isPaused = false }
        override func requestWhenInUseAuthorization() { authorizationRequests += 1 }
        override func requestAlwaysAuthorization() { authorizationRequests += 1 }
        override func startMonitoringSignificantLocationChanges() { monitorsSignificantChanges = true }
        override func stopMonitoringSignificantLocationChanges() { monitorsSignificantChanges = false }
        override func startMonitoringVisits() { monitorsVisits = true }
        override func stopMonitoringVisits() { monitorsVisits = false }
        override func startMonitoring(for region: CLRegion) {
            regionMonitoringStarts += 1
            monitoredRegionsByID[region.identifier] = region
        }
        override func stopMonitoring(for region: CLRegion) {
            monitoredRegionsByID.removeValue(forKey: region.identifier)
        }

        var departureRegion: CLCircularRegion? {
            monitoredRegionsByID[LowPowerDepartureRegionPolicy.regionIdentifier] as? CLCircularRegion
        }

        @discardableResult
        func emitDepartureRegionExit() -> Bool {
            guard let region = departureRegion, let delegate else { return false }
            delegate.locationManager?(self, didExitRegion: region)
            return true
        }

        @discardableResult
        func emitDepartureRegionMonitoringFailure() -> Bool {
            guard let region = departureRegion, let delegate else { return false }
            let error = NSError(domain: kCLErrorDomain, code: CLError.regionMonitoringFailure.rawValue)
            delegate.locationManager?(self, monitoringDidFailFor: region, withError: error)
            return true
        }

        @discardableResult
        func emitStandard(_ locations: [CLLocation]) -> Bool {
            guard isUpdating, !isPaused, let delegate else { return false }
            delegate.locationManager?(self, didUpdateLocations: locations)
            return true
        }

        @discardableResult
        func emitActiveService(_ locations: [CLLocation]) -> Bool {
            guard isUpdating || monitorsSignificantChanges || monitorsVisits,
                  let delegate else { return false }
            delegate.locationManager?(self, didUpdateLocations: locations)
            return true
        }

        func queuedStandardDelivery(_ locations: [CLLocation]) -> (() -> Void)? {
            guard isUpdating, !isPaused, let delegate else { return nil }
            // Core Location may already have queued this callback before stop.
            return { [unowned self] in
                delegate.locationManager?(self, didUpdateLocations: locations)
            }
        }

        func queuedPauseNotification() -> (() -> Void)? {
            guard isUpdating, let delegate else { return nil }
            return { [unowned self] in
                delegate.locationManagerDidPauseLocationUpdates?(self)
            }
        }

        func pauseStandardUpdates() {
            guard isUpdating else { return }
            isPaused = true
            delegate?.locationManagerDidPauseLocationUpdates?(self)
        }
    }

    private final class RecorderVisit: CLVisit {
        var suppliedArrivalDate = Date.distantPast
        var suppliedDepartureDate = Date.distantFuture
        var suppliedCoordinate = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        var suppliedHorizontalAccuracy: CLLocationAccuracy = 600
        override var arrivalDate: Date { suppliedArrivalDate }
        override var departureDate: Date { suppliedDepartureDate }
        override var coordinate: CLLocationCoordinate2D { suppliedCoordinate }
        override var horizontalAccuracy: CLLocationAccuracy { suppliedHorizontalAccuracy }
    }

    @MainActor
    private final class RecorderClock {
        var date: Date
        init(_ date: Date) { self.date = date }
    }

    @MainActor
    private func withIsolatedRecorder(
        authorization: CLAuthorizationStatus = .authorizedWhenInUse,
        reconcilesPurchaseAccess: Bool = true,
        hasFullAccess: @escaping () -> Bool = { true },
        isForeground: @escaping () -> Bool = { true },
        automaticGPXEnabled: @escaping () -> Bool = { false },
        stationaryIntervalSeconds: @escaping () -> Int = { 3_600 },
        backgroundRefreshStatus: @escaping () -> UIBackgroundRefreshStatus = { .available },
        isLowPowerModeEnabled: @escaping () -> Bool = { false },
        storageDirectory: URL? = nil,
        configureDefaults: @MainActor (UserDefaults) -> Void = { _ in },
        observeMutations: @escaping ([LocationPoint], [LocationPoint], Bool, Bool) -> Void = { _, _, _, _ in },
        resumeDeferredPublication: @escaping (Bool) -> Void = { _ in },
        beginBackgroundTask: @escaping @MainActor (@escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { _ in .invalid },
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { _ in },
        _ body: @MainActor (LocationRecorder, RecorderManager, TrackStore, RecorderClock) async throws -> Void
    ) async throws {
        let identifier = UUID().uuidString
        let directory = storageDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("RecorderAccuracy-\(identifier)", isDirectory: true)
        let suite = "RecorderAccuracy.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        configureDefaults(defaults)
        let manager = RecorderManager()
        manager.suppliedAuthorization = authorization
        var store: TrackStore? = TrackStore(storageDirectory: directory, defaults: defaults)
        let clock = RecorderClock(start)
        var recorder: LocationRecorder? = LocationRecorder(
            testing: manager, store: try XCTUnwrap(store), defaults: defaults,
            hasFullAccess: hasFullAccess, now: { clock.date }, isForeground: isForeground,
            automaticGPXEnabled: automaticGPXEnabled, stationaryIntervalSeconds: stationaryIntervalSeconds,
            backgroundRefreshStatus: backgroundRefreshStatus,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            observeMutations: observeMutations,
            resumeDeferredPublication: resumeDeferredPublication,
            beginBackgroundTask: beginBackgroundTask,
            endBackgroundTask: endBackgroundTask
        )
        if reconcilesPurchaseAccess {
            recorder?.reconcilePurchaseAccess(hasFullAccess: true)
        }
        defer {
            recorder?.stopTimedRecording()
            // Release the real SQLite owner before unlinking its WAL group.
            recorder = nil
            store = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(try XCTUnwrap(recorder), manager, try XCTUnwrap(store), clock)
    }

    @MainActor
    func testIPadUpgradeRetiresOldRecordingAndKeepsLocationHistory() async throws {
        let suite = "ShutterMap.RecordingUpgrade.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defaults.set(true, forKey: "automaticGPXExportEnabled")
        defaults.set(true, forKey: "locationRecordingEnabled")
        defaults.set(true, forKey: "locationRecordingActivationPending")
        defaults.set(true, forKey: "locationRecordingInitialAnchorPending")
        defaults.set(start, forKey: "locationRecordingEnabledAt")
        defaults.set(start, forKey: "timedLocationRecordingStartedAt")
        defaults.set(Date.distantFuture, forKey: "timedLocationRecordingEndsAt")
        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        let saved = point(at: start)
        XCTAssertTrue(store.append(saved))
        let manager = RecorderManager()
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
        manager.startMonitoring(for: CLCircularRegion(
            center: .init(latitude: 45.75, longitude: 126.63),
            radius: 200,
            identifier: LowPowerDepartureRegionPolicy.regionIdentifier
        ))
        let recorder = LocationRecorder(
            testing: manager, store: store, defaults: defaults, supportsLocationCapture: false,
            automaticGPXEnabled: { true }
        )
        let settings = AppSettings(defaults: defaults, cloud: nil,
                                   notificationCenter: NotificationCenter(), supportsLocationCapture: false)
        XCTAssertFalse(settings.automaticGPXExportEnabled)
        settings.automaticGPXExportEnabled = true
        recorder.prepareForLocationRelaunch()
        recorder.reconcilePurchaseAccess(hasFullAccess: true)
        recorder.applicationDidBecomeActive()
        recorder.setRecordingEnabled(true)
        recorder.startTimedRecording(for: 600)
        recorder.prepareAutomaticGPXBackgroundAuthorization()
        let automatic = await recorder.requestAutomaticGPXLocationAndWait(in: .background)
        let manual = await recorder.requestManualGPXLocationAndWait()
        recorder.locationManager(manager, didUpdateLocations: [CLLocation(latitude: 30, longitude: 120)])

        XCTAssertFalse(automatic)
        XCTAssertFalse(manual)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isLowPowerRecordingEnabled)
        XCTAssertNil(recorder.timedRecordingEndsAt)
        XCTAssertFalse(settings.automaticGPXExportEnabled)
        XCTAssertFalse(defaults.bool(forKey: "automaticGPXExportEnabled"))
        XCTAssertFalse(manager.monitorsSignificantChanges)
        XCTAssertFalse(manager.monitorsVisits)
        XCTAssertNil(manager.departureRegion)
        XCTAssertEqual(manager.authorizationRequests, 0)
        XCTAssertEqual(manager.starts, 0)
        XCTAssertNil(manager.delegate)
        for key in ["locationRecordingEnabled", "locationRecordingActivationPending",
                    "locationRecordingInitialAnchorPending", "locationRecordingEnabledAt",
                    "timedLocationRecordingStartedAt", "timedLocationRecordingEndsAt"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
        manager.startMonitoringVisits()
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoring(for: CLCircularRegion(
            center: .init(latitude: 45.75, longitude: 126.63),
            radius: 200,
            identifier: LowPowerDepartureRegionPolicy.regionIdentifier
        ))
        LocationRecorder.retireUnsupportedRecording(
            defaults: defaults, manager: manager, wasLaunchedForLocationEvent: true, supportsLocationCapture: false
        )
        XCTAssertFalse(manager.monitorsVisits)
        XCTAssertFalse(manager.monitorsSignificantChanges)
        XCTAssertNil(manager.departureRegion)
        XCTAssertEqual(store.points.map(\.id), [saved.id])
    }

    private func executeRecorderSQL(at url: URL, _ sql: String) throws {
        var connection: OpaquePointer?
        let opened = sqlite3_open(url.path, &connection)
        defer { sqlite3_close(connection) }
        guard opened == SQLITE_OK else {
            throw NSError(domain: "RecorderRegression.SQLite", code: Int(opened))
        }
        sqlite3_busy_timeout(connection, 5_000)
        let result = sqlite3_exec(connection, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw NSError(domain: "RecorderRegression.SQLite", code: Int(result))
        }
    }

    @MainActor
    func testSamePlaceExactCadenceCallbackClosesTheMidnightBoundary() async throws {
        let midnight = Calendar.current.startOfDay(for: start)
        let anchorTime = midnight.addingTimeInterval(-3_600)
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(anchorTime, forKey: "locationRecordingEnabledAt")
            }
        ) { _, manager, store, clock in
            let anchor = point(at: anchorTime)
            XCTAssertTrue(store.append(anchor))
            clock.date = midnight
            let sample = CLLocation(coordinate: .init(latitude: anchor.latitude, longitude: anchor.longitude),
                                    altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: midnight)
            XCTAssertTrue(manager.emitActiveService([sample]))
            XCTAssertEqual(store.points(on: midnight).map(\.timestamp), [midnight])
            XCTAssertTrue(manager.emitActiveService([sample]))
            XCTAssertEqual(store.points(on: midnight).count, 1,
                           "A measured redelivery may replace an estimate, but must not create another timestamp.")
            let retained = store.points.map(\.id)
            XCTAssertTrue(manager.emitActiveService([sample]))
            XCTAssertEqual(store.points.map(\.id), retained)
        }
    }

    @MainActor
    func testUserStopClosesEnabledHistoryAndRestartExcludesTheDisabledGap() async throws {
        var published: [LocationPoint] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }, observeMutations: { points, _, _, _ in published += points }
        ) { recorder, _, store, clock in
            XCTAssertTrue(store.append(point(at: start)))
            clock.date = start.addingTimeInterval(8 * 3_600)
            recorder.setRecordingEnabled(false)
            XCTAssertFalse(recorder.isLowPowerRecordingEnabled)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.map(\.timestamp),
                           (1...8).map { start.addingTimeInterval(TimeInterval($0 * 3_600)) })
            XCTAssertEqual(published.count, 8)
            clock.date = start.addingTimeInterval(10 * 3_600)
            recorder.setRecordingEnabled(true)
            XCTAssertEqual(recorder.lowPowerMonitoringStartDate, clock.date)
            clock.date = start.addingTimeInterval(12 * 3_600)
            recorder.setRecordingEnabled(false)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.map(\.timestamp),
                           (Array(1...8) + [11, 12]).map { start.addingTimeInterval(TimeInterval($0 * 3_600)) })
        }
    }

    @MainActor
    func testUserStopDoesNotBackfillAnUnavailableOrNeverEnabledService() async throws {
        let scenarios: [(CLAuthorizationStatus, UIBackgroundRefreshStatus, Bool, Bool)] = [
            (.authorizedWhenInUse, .available, true, true),
            (.denied, .available, true, true),
            (.authorizedAlways, .available, true, false),
            (.authorizedAlways, .available, false, true)
        ]
        for (authorization, background, enabled, access) in scenarios {
            try await withIsolatedRecorder(
                authorization: authorization, reconcilesPurchaseAccess: access,
                hasFullAccess: { access }, backgroundRefreshStatus: { background },
                configureDefaults: {
                    $0.set(enabled, forKey: "locationRecordingEnabled")
                    $0.set(self.start, forKey: "locationRecordingEnabledAt")
                }
            ) { recorder, manager, store, clock in
                XCTAssertTrue(store.append(point(at: start)))
                clock.date = start.addingTimeInterval(8 * 3_600)
                recorder.setRecordingEnabled(false)
                XCTAssertFalse(recorder.isRecording)
                XCTAssertFalse(recorder.isLowPowerRecordingEnabled)
                XCTAssertFalse(manager.monitorsSignificantChanges)
                XCTAssertFalse(manager.monitorsVisits)
                XCTAssertEqual(store.points.count, 1)
            }
        }
    }

    @MainActor
    func testUserStopWriteFailureStillStopsRecordingAndReportsTheStorageError() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecorderStopRetry-\(UUID().uuidString)")
        try await withIsolatedRecorder(
            authorization: .authorizedAlways, storageDirectory: directory,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { recorder, _, store, clock in
            XCTAssertTrue(store.append(point(at: start)))
            let databaseURL = directory.appendingPathComponent("locations-local.sqlite")
            try executeRecorderSQL(at: databaseURL, """
                CREATE TRIGGER fail_stop BEFORE INSERT ON location_points
                WHEN NEW.source = 'stationaryInterval'
                BEGIN SELECT RAISE(ABORT, 'isolated user-stop failure'); END;
                """)
            clock.date = start.addingTimeInterval(8 * 3_600)
            recorder.setRecordingEnabled(false)
            XCTAssertFalse(recorder.isLowPowerRecordingEnabled)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertNil(recorder.lowPowerMonitoringStartDate)
            XCTAssertNotNil(recorder.lastError)
            XCTAssertEqual(store.points.count, 1,
                           "A failed catch-up must not invent records or prevent the user's stop action.")
            try executeRecorderSQL(at: databaseURL, "DROP TRIGGER fail_stop")
        }
    }

    @MainActor
    func testSameBatchAccuracyReplacementPublishesOnlyTheFinalCommittedVersion() async throws {
        var published: [LocationPoint] = []
        var replaced: [LocationPoint] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start.addingTimeInterval(-4 * 3_600), forKey: "locationRecordingEnabledAt")
            }, observeMutations: { points, previous, _, _ in
                published += points
                replaced += previous
            }
        ) { _, manager, store, clock in
            XCTAssertTrue(store.append(point(at: start.addingTimeInterval(-4 * 3_600))))
            let samples = [40.0, 8.0].map {
                CLLocation(coordinate: .init(latitude: 51.52, longitude: -0.1278),
                           altitude: 0, horizontalAccuracy: $0, verticalAccuracy: 10,
                           timestamp: clock.date)
            }
            XCTAssertTrue(manager.emitActiveService(samples))
            let final = try XCTUnwrap(store.points.last)
            XCTAssertEqual(final.horizontalAccuracy, 8)
            XCTAssertEqual(published.filter { $0.source != .stationaryInterval }.map(\.cloudPayloadVersion),
                           [final.cloudPayloadVersion])
            XCTAssertEqual(Set(published.map(\.cloudPayloadVersion)),
                           Set(store.points.dropFirst().map(\.cloudPayloadVersion)))
            XCTAssertTrue(replaced.contains { $0.id == final.id && $0.horizontalAccuracy == 40 },
                          "GPX must retain the former payload even though publication uses only its final version.")
        }
    }

    @MainActor
    func testMinuteCadencePreservesTheAnchorInsideOrdinaryRefinementWindow() async throws {
        for elapsed: TimeInterval in [60, 90] {
            try await withIsolatedRecorder { _, _, store, _ in
                let anchor = point(at: start, accuracy: 40)
                XCTAssertTrue(store.append(anchor))
                let observed = point(at: start.addingTimeInterval(elapsed), accuracy: 8)
                let intervals = StationaryCarryForwardPolicy.points(
                    from: anchor, through: observed.timestamp, intervalSeconds: 60, isEnabled: true
                )
                let mutation = try XCTUnwrap(store.appendMutation(observed, stationaryIntervals: intervals))
                XCTAssertNil(mutation.replaced)
                XCTAssertTrue(store.points.contains { $0.id == anchor.id && $0.timestamp == anchor.timestamp })
                XCTAssertEqual(store.points.last?.id, observed.id)
                XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, elapsed == 90 ? 1 : 0)
            }
        }
    }

    @MainActor
    func testOvernightWriteFailureRollsBackObservationIntervalsAndGPXJournalTogether() async throws {
        for failsJournal in [false, true] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("RecorderAtomic-\(UUID().uuidString)")
            var isolatedDefaults: UserDefaults?
            var published: [LocationPoint] = []
            try await withIsolatedRecorder(
                authorization: .authorizedAlways, storageDirectory: directory,
                configureDefaults: {
                    isolatedDefaults = $0
                    $0.set(true, forKey: "locationRecordingEnabled")
                    $0.set(self.start, forKey: "locationRecordingEnabledAt")
                }, observeMutations: { points, _, _, _ in published += points }
            ) { _, manager, store, clock in
                XCTAssertTrue(store.append(point(at: start)))
                let original = store.points.map(\.cloudPayloadVersion)
                let originalJournal = try store.pendingGPXMutationJournal()?.entries
                let databaseURL = directory.appendingPathComponent("locations-local.sqlite")
                let table = failsJournal ? "gpx_mutation_journal" : "location_points"
                let condition = failsJournal
                    ? "NEW.timestamp = \(start.addingTimeInterval(3_600).timeIntervalSince1970)"
                    : "NEW.source = 'stationaryInterval'"
                try executeRecorderSQL(at: databaseURL, """
                    CREATE TRIGGER fail_overnight BEFORE INSERT ON \(table)
                    WHEN \(condition)
                    BEGIN SELECT RAISE(ABORT, 'isolated overnight failure'); END;
                    """)
                clock.date = start.addingTimeInterval(8 * 3_600)
                let sample = CLLocation(
                    coordinate: .init(latitude: 51.52, longitude: -0.1278),
                    altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
                )
                XCTAssertTrue(manager.emitActiveService([sample]))
                XCTAssertEqual(store.points.map(\.cloudPayloadVersion), original)
                XCTAssertEqual(try LocationPointDatabase(url: databaseURL).loadAll().map(\.cloudPayloadVersion), original)
                XCTAssertEqual(try store.pendingGPXMutationJournal()?.entries, originalJournal)
                XCTAssertTrue(published.isEmpty, "A rolled-back observation must not be published or uploaded.")
                let reopened = TrackStore(storageDirectory: directory, defaults: try XCTUnwrap(isolatedDefaults))
                XCTAssertEqual(reopened.points.map(\.cloudPayloadVersion), original)

                try executeRecorderSQL(at: databaseURL, "DROP TRIGGER fail_overnight")
                XCTAssertTrue(manager.emitActiveService([sample]))
                XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 7)
                XCTAssertEqual(store.points.last?.timestamp, clock.date)
                XCTAssertEqual(try LocationPointDatabase(url: databaseURL).loadAll().map(\.cloudPayloadVersion),
                               store.points.map(\.cloudPayloadVersion))
                XCTAssertEqual(Set(published.map(\.id)), Set(store.points.dropFirst().map(\.id)))
                XCTAssertNil(store.persistenceError)
            }
        }
    }

    @MainActor
    func testRealOneShotSupersedesAnIdenticalStationaryPointAtTheSameTimestamp() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let anchor = point(at: start.addingTimeInterval(-3_600))
            XCTAssertTrue(store.append(anchor))
            let estimate = LocationPoint(
                timestamp: start, latitude: anchor.latitude, longitude: anchor.longitude,
                altitude: anchor.altitude, horizontalAccuracy: anchor.horizontalAccuracy,
                source: .stationaryInterval
            )
            XCTAssertTrue(store.append(estimate))
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait(timeout: 0.05) }
            await Task.yield()
            XCTAssertTrue(manager.emitStandard([CLLocation(
                coordinate: .init(latitude: anchor.latitude, longitude: anchor.longitude),
                altitude: anchor.altitude, horizontalAccuracy: anchor.horizontalAccuracy,
                verticalAccuracy: 10, timestamp: clock.date
            )]))
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.points.last?.source, .refinedGPS)
            XCTAssertEqual(recorder.lastManualCapturePoint?.id, store.points.last?.id)
            XCTAssertFalse(store.points.contains { $0.id == estimate.id })
            XCTAssertTrue(try XCTUnwrap(store.pendingGPXMutationJournal()).entries.contains {
                $0.supersededID == estimate.id && $0.supersededPayload != nil
            })
        }
    }

    @MainActor
    func testPassiveAndVisitObservationsSupersedeSameTimestampStationaryEstimates() async throws {
        for usesVisit in [false, true] {
            try await withIsolatedRecorder(
                authorization: .authorizedAlways,
                configureDefaults: {
                    $0.set(true, forKey: "locationRecordingEnabled")
                    $0.set(self.start.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
                }
            ) { recorder, manager, store, clock in
                let anchor = point(at: start.addingTimeInterval(-3_600))
                XCTAssertTrue(store.append(anchor))
                let estimate = LocationPoint(timestamp: start, latitude: anchor.latitude, longitude: anchor.longitude,
                                             horizontalAccuracy: 8, source: .stationaryInterval)
                XCTAssertTrue(store.append(estimate))
                if usesVisit {
                    let visit = RecorderVisit()
                    visit.suppliedArrivalDate = start
                    visit.suppliedHorizontalAccuracy = 8
                    recorder.locationManager(manager, didVisit: visit)
                } else {
                    XCTAssertTrue(manager.emitActiveService([CLLocation(
                        coordinate: .init(latitude: anchor.latitude, longitude: anchor.longitude),
                        altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
                    )]))
                }
                XCTAssertFalse(store.points.contains { $0.id == estimate.id })
                XCTAssertEqual(store.points.last?.source, usesVisit ? .visitArrival : .significantChange)
                XCTAssertEqual(store.points.last?.measuredAltitude, usesVisit ? nil : 0)
                XCTAssertEqual(store.points.last?.timestamp, start)
                let ids = store.points.map(\.id)
                if !usesVisit {
                    XCTAssertTrue(manager.emitActiveService([CLLocation(
                        coordinate: .init(latitude: anchor.latitude, longitude: anchor.longitude),
                        altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
                    )]))
                    XCTAssertEqual(store.points.map(\.id), ids)
                }
            }
        }
    }

    @MainActor
    func testOrdinaryObservedAppendSupersedesSameTimestampStationaryEstimate() async throws {
        try await withIsolatedRecorder { _, _, store, _ in
            let anchor = point(at: start.addingTimeInterval(-3_600))
            XCTAssertTrue(store.append(anchor))
            let estimate = LocationPoint(timestamp: start, latitude: anchor.latitude, longitude: anchor.longitude,
                                         horizontalAccuracy: 8, source: .stationaryInterval)
            XCTAssertTrue(store.append(estimate))
            XCTAssertNotNil(store.appendMutation(point(at: start)))
            XCTAssertFalse(store.points.contains { $0.id == estimate.id })
            XCTAssertEqual(store.points.last?.source, .refinedGPS)
        }
    }

    @MainActor
    func testOvernightPassiveObservationRestoresIntervalsBeforeTheMorningAnchor() async throws {
        let midnight = Calendar.current.startOfDay(for: start)
        let anchorTime = midnight.addingTimeInterval(-82 * 60) // 22:38 yesterday
        let morning = midnight.addingTimeInterval(7 * 3_600 + 50 * 60)
        for scheduled in [false, true] {
            for moved in [false, true] {
                var published: [LocationPoint] = []
                try await withIsolatedRecorder(
                    authorization: .authorizedAlways, automaticGPXEnabled: { scheduled },
                    configureDefaults: {
                        $0.set(true, forKey: "locationRecordingEnabled")
                        $0.set(anchorTime, forKey: "locationRecordingEnabledAt")
                    }, observeMutations: { points, _, _, _ in published += points }
                ) { recorder, manager, store, clock in
                    let anchor = point(at: anchorTime)
                    XCTAssertTrue(store.append(anchor))
                    XCTAssertTrue(recorder.isRecording)
                    clock.date = morning
                    let sample = CLLocation(
                        coordinate: .init(latitude: moved ? 51.52 : anchor.latitude, longitude: anchor.longitude),
                        altitude: anchor.altitude, horizontalAccuracy: 8, verticalAccuracy: 10,
                        timestamp: morning
                    )
                    XCTAssertTrue(manager.emitActiveService([sample]))
                    let carried = store.points.filter { $0.source == .stationaryInterval }
                    XCTAssertEqual(carried.map(\.timestamp), (1...9).map {
                        anchorTime.addingTimeInterval(TimeInterval($0 * 3_600))
                    })
                    XCTAssertTrue(carried.allSatisfy { $0.latitude == anchor.latitude })
                    XCTAssertEqual(store.points(on: morning).first?.timestamp,
                                   midnight.addingTimeInterval(38 * 60))
                    XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, moved ? 2 : 1,
                                   "Catch-up must preserve the original nearby-observation merge rules.")
                    XCTAssertEqual(Set(published.map(\.id)), Set(store.points.filter { $0.id != anchor.id }.map(\.id)))
                    let savedIDs = store.points.map(\.id)
                    XCTAssertTrue(manager.emitActiveService([sample]))
                    XCTAssertEqual(store.points.map(\.id), savedIDs, "Redelivery must not duplicate restored intervals.")
                }
            }
        }
    }

    @MainActor
    func testOvernightAccuracyImprovementPreservesTheHistoricalAnchorAndItsIntervals() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            }
        ) { _, manager, store, clock in
            let earlier = LocationPoint(timestamp: start.addingTimeInterval(-3_600),
                                        latitude: 51.49, longitude: -0.1278,
                                        horizontalAccuracy: 8, source: .significantChange)
            let anchor = point(at: start, accuracy: 40)
            XCTAssertTrue(store.append(earlier))
            XCTAssertTrue(store.append(anchor))
            clock.date = start.addingTimeInterval(8 * 3_600)
            XCTAssertTrue(manager.emitActiveService([CLLocation(
                coordinate: .init(latitude: anchor.latitude, longitude: anchor.longitude),
                altitude: anchor.altitude, horizontalAccuracy: 8, verticalAccuracy: 10,
                timestamp: clock.date
            )]))
            XCTAssertTrue(store.points.contains { $0.id == anchor.id && $0.timestamp == anchor.timestamp })
            let carried = store.points.filter { $0.source == .stationaryInterval }
            XCTAssertEqual(carried.count, 7)
            XCTAssertTrue(carried.allSatisfy { $0.latitude == anchor.latitude && $0.horizontalAccuracy == 40 })
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
            XCTAssertEqual(store.points.last?.timestamp, clock.date)
            XCTAssertNotEqual(store.points.last?.id, anchor.id,
                              "A new-day improvement must not move yesterday's historical anchor into today.")
        }
    }

    @MainActor
    func testOvernightDelayedBatchSplitsCarryForwardAtEachObservedLocation() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { _, manager, store, clock in
            XCTAssertTrue(store.append(point(at: start)))
            clock.date = start.addingTimeInterval(8 * 3_600)
            func sample(_ hours: Int, _ latitude: Double) -> CLLocation {
                CLLocation(coordinate: .init(latitude: latitude, longitude: -0.1278),
                           altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10,
                           timestamp: start.addingTimeInterval(TimeInterval(hours * 3_600)))
            }
            XCTAssertTrue(manager.emitActiveService([sample(8, 51.54), sample(2, 51.52)]))
            let carried = store.points.filter { $0.source == .stationaryInterval }
            XCTAssertEqual(carried.map(\.timestamp), [1, 3, 4, 5, 6, 7].map {
                start.addingTimeInterval(TimeInterval($0 * 3_600))
            })
            XCTAssertEqual(carried.map(\.latitude), [51.5074] + Array(repeating: 51.52, count: 5))
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.map(\.latitude),
                           [51.5074, 51.52, 51.54])
        }
    }

    @MainActor
    func testOvernightVisitRestoresIntervalsBeforeArrivalAndThroughSamePlaceDeparture() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { recorder, manager, store, clock in
            XCTAssertTrue(store.append(point(at: start)))
            clock.date = start.addingTimeInterval(8 * 3_600)
            let visit = RecorderVisit()
            visit.suppliedArrivalDate = start.addingTimeInterval(2 * 3_600)
            visit.suppliedDepartureDate = start.addingTimeInterval(7 * 3_600)
            visit.suppliedCoordinate = .init(latitude: 51.52, longitude: -0.1278)
            visit.suppliedHorizontalAccuracy = 8
            recorder.locationManager(manager, didVisit: visit)
            let carried = store.points.filter { $0.source == .stationaryInterval }
            XCTAssertEqual(carried.map(\.timestamp), [1, 3, 4, 5, 6, 7].map {
                start.addingTimeInterval(TimeInterval($0 * 3_600))
            })
            XCTAssertEqual(carried.map(\.latitude), [51.5074] + Array(repeating: 51.52, count: 5))
            XCTAssertEqual(store.points.last?.timestamp, start.addingTimeInterval(7 * 3_600),
                           "The discarded same-place departure must also close its exact cadence boundary.")
        }
    }

    @MainActor
    func testOvernightCatchUpHonorsActivationBoundaryAndDisabledRecording() async throws {
        for enabled in [false, true] {
            let activation = start
            try await withIsolatedRecorder(
                authorization: .authorizedAlways,
                configureDefaults: {
                    $0.set(enabled, forKey: "locationRecordingEnabled")
                    $0.set(activation, forKey: "locationRecordingEnabledAt")
                }
            ) { recorder, manager, store, clock in
                XCTAssertTrue(store.append(point(at: start.addingTimeInterval(-4 * 3_600))))
                clock.date = start.addingTimeInterval(3 * 3_600)
                // Use a real foreground capture so disabled all-day recording
                // still receives the observation without enabling passive services.
                recorder.startTimedRecording(for: 60)
                XCTAssertTrue(manager.emitStandard([CLLocation(
                    coordinate: .init(latitude: 51.52, longitude: -0.1278),
                    altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
                )]))
                XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.map(\.timestamp),
                               enabled ? [1, 2].map { start.addingTimeInterval(TimeInterval($0 * 3_600)) } : [])
                XCTAssertEqual(store.points.last?.source, .timedGPS)
            }
        }
    }

    @MainActor
    func testOvernightPreciseCaptureRetainsRealObservationAtAnExactIntervalBoundary() async throws {
        var published: [LocationPoint] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }, observeMutations: { points, _, _, _ in published += points }
        ) { recorder, manager, store, clock in
            XCTAssertTrue(store.append(point(at: start)))
            clock.date = start.addingTimeInterval(8 * 3_600)
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            XCTAssertTrue(manager.emitStandard([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
            )]))
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 7)
            XCTAssertEqual(store.points.last?.source, .refinedGPS)
            XCTAssertEqual(recorder.lastManualCapturePoint?.id, store.points.last?.id)
            XCTAssertEqual(Set(published.map(\.id)), Set(store.points.dropFirst().map(\.id)))
        }
    }

    @MainActor
    func testRecorderForegroundReadsBackgroundAccessRevocationBeforeNotificationArrives() async throws {
        var backgroundStatus = UIBackgroundRefreshStatus.available
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            backgroundRefreshStatus: { backgroundStatus }
        ) { recorder, manager, _, _ in
            recorder.setRecordingEnabled(true)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNil(recorder.lowPowerBackgroundRefreshGuidance)

            // Background App Refresh / Low Power Mode is read on activation,
            // surfacing guidance without tearing down Always-authorized
            // Core Location significant-change and visit monitors.
            backgroundStatus = .denied
            recorder.applicationDidBecomeActive()

            XCTAssertEqual(recorder.backgroundLocationAvailability, .denied)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertTrue(recorder.isLowPowerRecordingEnabled)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertTrue(manager.monitorsSignificantChanges)
            XCTAssertNotNil(recorder.lowPowerBackgroundRefreshGuidance)
        }
    }

    @MainActor
    func testRecorderForegroundRestoresBackgroundAccessWithoutRequiringANotification() async throws {
        var backgroundStatus = UIBackgroundRefreshStatus.denied
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            backgroundRefreshStatus: { backgroundStatus }
        ) { recorder, manager, _, _ in
            recorder.setRecordingEnabled(true)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNotNil(recorder.lowPowerBackgroundRefreshGuidance)

            backgroundStatus = .available
            recorder.applicationDidBecomeActive()

            XCTAssertEqual(recorder.backgroundLocationAvailability, .available)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertTrue(recorder.isLowPowerRecordingEnabled)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNil(recorder.lowPowerBackgroundRefreshGuidance)
        }
    }

    @MainActor
    func testRecorderForegroundDoesNotRestartAnExpiredContinuousSession() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            XCTAssertNotNil(recorder.timedRecordingEndsAt)
            let starts = manager.starts

            // Resume before the suspended stop Task gets its actor turn.
            clock.date = start.addingTimeInterval(61)
            recorder.applicationDidBecomeActive()

            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertEqual(manager.starts, starts)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testRecorderForegroundReadsRevokedLocationAccessBeforeDelegateArrives() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, _, _ in
            recorder.setRecordingEnabled(true)
            recorder.startTimedRecording(for: 60)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertTrue(manager.isUpdating)

            manager.suppliedAuthorization = .denied
            recorder.applicationDidBecomeActive()

            XCTAssertEqual(recorder.authorizationStatus, .denied)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertTrue(recorder.isLowPowerRecordingEnabled)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertFalse(manager.monitorsVisits)
            XCTAssertFalse(manager.monitorsSignificantChanges)
        }
    }

    @MainActor
    func testRecorderForegroundBackgroundRecoveryKeepsTheUserDisabledIntent() async throws {
        var backgroundStatus = UIBackgroundRefreshStatus.denied
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            backgroundRefreshStatus: { backgroundStatus }
        ) { recorder, manager, _, _ in
            recorder.setRecordingEnabled(true)
            recorder.setRecordingEnabled(false)
            let authorizationRequests = manager.authorizationRequests

            backgroundStatus = .available
            recorder.applicationDidBecomeActive()

            XCTAssertFalse(recorder.isLowPowerRecordingEnabled)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(manager.monitorsVisits)
            XCTAssertFalse(manager.monitorsSignificantChanges)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(manager.authorizationRequests, authorizationRequests)
        }
    }

    @MainActor
    func testRecorderForegroundExpiryPreservesTheManualCaptureOwner() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            clock.date = start.addingTimeInterval(59)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()

            clock.date = start.addingTimeInterval(61)
            recorder.applicationDidBecomeActive()

            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points.first?.source, .refinedGPS)
            XCTAssertFalse(manager.isUpdating)
        }
    }

    @MainActor
    private func deliver(
        accuracy: Double, to recorder: LocationRecorder,
        manager: RecorderManager, clock: RecorderClock,
        usesPassiveMonitor: Bool = false
    ) {
        clock.date = clock.date.addingTimeInterval(0.001)
        let samples = [CLLocation(
            coordinate: .init(latitude: 51.5074, longitude: -0.1278),
            altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 10,
            timestamp: clock.date
        )]
        let delivered = usesPassiveMonitor
            ? manager.emitActiveService(samples) : manager.emitStandard(samples)
        XCTAssertTrue(delivered, "Only the requested active manager service may deliver through its installed delegate.")
    }

    @MainActor
    @discardableResult
    private func persistAccuracyObservation(
        accuracy: Double, to recorder: LocationRecorder, store: TrackStore,
        clock: RecorderClock, timestamp: Date? = nil
    ) throws -> LocationPoint {
        if timestamp == nil { clock.date = clock.date.addingTimeInterval(0.001) }
        let observation = LocationPoint(
            timestamp: timestamp ?? clock.date, latitude: 51.5074, longitude: -0.1278,
            horizontalAccuracy: accuracy, source: .timedGPS
        )
        let mutation = try XCTUnwrap(store.appendLiveObservationMutation(
            observation, requestedAt: start, responseAt: clock.date
        ))
        recorder.observeLocationAccuracy(mutation.committed, isPersisted: true)
        return mutation.committed
    }

    @MainActor
    func testRecorderRestoreClearsInvalidDeadlineWhileOtherRecordingModesStayEnabled() async throws {
        let invalidDeadlines = [
            Date.distantFuture,
            start.addingTimeInterval(LocationRecordingDurationPolicy.maximumDuration + 0.25)
        ]
        for deadline in invalidDeadlines {
            for (lowPower, scheduled) in [(true, false), (false, true), (true, true)] {
                var preparedDefaults: UserDefaults?
                try await withIsolatedRecorder(
                    authorization: .authorizedAlways,
                    automaticGPXEnabled: { scheduled },
                    configureDefaults: { defaults in
                        preparedDefaults = defaults
                        defaults.set(lowPower, forKey: "locationRecordingEnabled")
                        defaults.set(self.start, forKey: "timedLocationRecordingStartedAt")
                        defaults.set(deadline, forKey: "timedLocationRecordingEndsAt")
                    }
                ) { recorder, manager, store, _ in
                    let defaults = try XCTUnwrap(preparedDefaults)
                    // Let any incorrectly restored stop task run: the old
                    // distant-future conversion traps inside that task.
                    await Task.yield()
                    XCTAssertNil(recorder.timedRecordingEndsAt)
                    XCTAssertNil(defaults.object(forKey: "timedLocationRecordingStartedAt"))
                    XCTAssertNil(defaults.object(forKey: "timedLocationRecordingEndsAt"))
                    XCTAssertEqual(recorder.isLowPowerRecordingEnabled, lowPower)
                    XCTAssertEqual(defaults.bool(forKey: "locationRecordingEnabled"), lowPower)
                    XCTAssertEqual(recorder.isRecording, lowPower)
                    XCTAssertFalse(manager.isUpdating,
                                   "Clearing the invalid continuous deadline stops the primary stream; scheduled recording uses its own manager.")
                    XCTAssertTrue(store.points.isEmpty)
                }
            }
        }
    }

    @MainActor
    func testRecorderRestoreRetainsSupportedDeadlineNearMaximumDuration() async throws {
        for remaining in [LocationRecordingDurationPolicy.maximumDuration - 0.25,
                          LocationRecordingDurationPolicy.maximumDuration] {
            let deadline = start.addingTimeInterval(remaining)
            var preparedDefaults: UserDefaults?
            try await withIsolatedRecorder(configureDefaults: { defaults in
                preparedDefaults = defaults
                defaults.set(self.start, forKey: "timedLocationRecordingStartedAt")
                defaults.set(deadline, forKey: "timedLocationRecordingEndsAt")
            }) { recorder, manager, store, _ in
                let defaults = try XCTUnwrap(preparedDefaults)
                XCTAssertEqual(recorder.timedRecordingEndsAt, deadline)
                XCTAssertEqual(defaults.object(forKey: "timedLocationRecordingEndsAt") as? Date, deadline)
                XCTAssertTrue(manager.isUpdating)
                XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
                XCTAssertTrue(store.points.isEmpty)
            }
        }
    }

    @MainActor
    func testRecorderRelaunchGateExpiryKeepsUnresolvedManualStandardStreamRunning() async throws {
        try await withIsolatedRecorder(reconcilesPurchaseAccess: false) { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.05)
            }
            await Task.yield()
            XCTAssertTrue(manager.isUpdating)
            let stopCount = manager.stops
            recorder.cancelLocationRelaunchPreparation()
            XCTAssertTrue(manager.isUpdating,
                          "Expiration of a passive relaunch gate must not stop an explicit manual standard-location request.")
            XCTAssertEqual(manager.stops, stopCount)
            XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
            clock.date = start.addingTimeInterval(0.001)
            let delivered = manager.emitStandard([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: clock.date
            )])
            XCTAssertTrue(delivered, "A stopped standard stream cannot deliver the new GPS fix.")
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
        }
    }

    @MainActor
    func testRecorderPurchaseResolutionKeepsManualBufferedFallbackUntilOriginalDeadline() async throws {
        try await withIsolatedRecorder(
            reconcilesPurchaseAccess: false, hasFullAccess: { false }
        ) { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.08)
                completed = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 80, to: recorder, manager: manager, clock: clock)
            let observedAt = clock.date
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertNil(completed, "An 80 m candidate waits for the next stage or the request deadline.")
            clock.date = start.addingTimeInterval(0.025)
            recorder.reconcilePurchaseAccess(hasFullAccess: false)
            XCTAssertTrue(manager.isUpdating, "The free manual request survives purchase resolution.")
            XCTAssertNil(completed)
            let result = await request.value
            XCTAssertTrue(result,
                          "Purchase resolution must not erase the manual request's fresh buffered fallback.")
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points.last?.timestamp, observedAt)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 80)
        }
    }

    @MainActor
    func testRecorderManualCoarseFixWaitsThenUsesPreciseResultWithoutAutomaticNotice() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
                completed = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(store.points.isEmpty, "The coarse candidate is not yet admitted by the current stage.")
            XCTAssertNil(completed, "A usable approximation must not end the precision search early.")
            XCTAssertNil(recorder.lastManualCapturePoint)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "The manual action owns its result presentation.")
            XCTAssertTrue(manager.isUpdating)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            let captured = try XCTUnwrap(recorder.lastManualCapturePoint)
            XCTAssertEqual(captured.horizontalAccuracy, 8)
            XCTAssertEqual(captured.timestamp, clock.date)
            XCTAssertTrue(store.points.contains { $0.cloudPayloadVersion == captured.cloudPayloadVersion })
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testRecorderManualDeadlineReturnsCommittedCoarsePointAndItsObservationTime() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.08)
                completed = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            let observedAt = clock.date
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertNil(completed)
            XCTAssertNil(recorder.lastManualCapturePoint)
            XCTAssertNil(recorder.approximateLocationNotice)
            let result = await request.value
            XCTAssertTrue(result)
            let observed = try XCTUnwrap(store.points.last)
            XCTAssertEqual(recorder.lastManualCapturePoint?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertEqual(recorder.lastManualCapturePoint?.timestamp, observedAt)
            XCTAssertNil(recorder.lastError)
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testRecorderAutomaticNoticeRepeatsOnlyAfterPrecisionRecovers() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            let observed = try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            XCTAssertEqual(recorder.approximateLocationNotice?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertTrue(recorder.approximateLocationNoticeIsSaved)
            recorder.acknowledgeApproximateLocationNotice()
            try persistAccuracyObservation(accuracy: 900, to: recorder, store: store, clock: clock)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "An uninterrupted approximate period must not repeatedly interrupt the user.")
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock)
            let recoveredNotice = try persistAccuracyObservation(accuracy: 900, to: recorder, store: store, clock: clock)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, recoveredNotice.id)
            recorder.acknowledgeApproximateLocationNotice()
            try persistAccuracyObservation(accuracy: 150, to: recorder, store: store, clock: clock)
            try persistAccuracyObservation(accuracy: 151, to: recorder, store: store, clock: clock)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "One borderline precise observation must not rearm a poor-accuracy episode.")
            try persistAccuracyObservation(accuracy: 120, to: recorder, store: store, clock: clock)
            clock.date = clock.date.addingTimeInterval(2)
            try persistAccuracyObservation(accuracy: 120, to: recorder, store: store, clock: clock)
            let afterStableRecovery = try persistAccuracyObservation(accuracy: 151, to: recorder, store: store, clock: clock)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, afterStableRecovery.id)
        }
    }

    @MainActor
    func testPreciseRecoveryWithinOneSystemBatchRearmsApproximateReminder() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            recorder.acknowledgeApproximateLocationNotice()
            clock.date = start.addingTimeInterval(4)
            let preciseTimestamp = start.addingTimeInterval(2)
            let approximateTimestamp = start.addingTimeInterval(3)
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock,
                                           timestamp: preciseTimestamp)
            try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock,
                                           timestamp: approximateTimestamp)
            XCTAssertTrue(store.points.contains { $0.timestamp == preciseTimestamp && $0.horizontalAccuracy == 8 })
            XCTAssertEqual(recorder.approximateLocationNotice?.timestamp, approximateTimestamp)
            XCTAssertEqual(recorder.approximateLocationNotice?.horizontalAccuracy, 600,
                           "Chronological observations from one batch must preserve recovery followed by poor reception.")
        }
    }

    @MainActor
    func testOlderManualAlertCannotAcknowledgeApproximationAfterRecovery() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            let manualSnapshot = try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock)
            let newNotice = try persistAccuracyObservation(accuracy: 900, to: recorder, store: store, clock: clock)
            recorder.acknowledgeApproximateLocationNotice(for: manualSnapshot)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, newNotice.id,
                           "Dismissing an old manual result must not consume the new automatic reminder.")
            recorder.acknowledgeApproximateLocationNotice(for: newNotice)
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testDelayedPreciseObservationCannotRearmCurrentApproximatePeriod() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            clock.date = start.addingTimeInterval(3)
            let currentApproximation = try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            recorder.acknowledgeApproximateLocationNotice()
            clock.date = start.addingTimeInterval(4)
            let delayedTimestamp = start.addingTimeInterval(1)
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock,
                                           timestamp: delayedTimestamp)
            XCTAssertTrue(store.points.contains { $0.timestamp == delayedTimestamp && $0.horizontalAccuracy == 8 })
            XCTAssertEqual(store.points.last?.id, currentApproximation.id)
            try persistAccuracyObservation(accuracy: 900, to: recorder, store: store, clock: clock)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "An older precise observation cannot establish recovery from current poor reception.")
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock)
            let newNotice = try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, newNotice.id)
        }
    }

    @MainActor
    func testRecorderPreciseAutomaticObservationClearsPendingApproximateNotice() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            try persistAccuracyObservation(accuracy: 600, to: recorder, store: store, clock: clock)
            XCTAssertNotNil(recorder.approximateLocationNotice)
            try persistAccuracyObservation(accuracy: 8, to: recorder, store: store, clock: clock)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "The next strong precise durable observation removes a pending warning.")
        }
    }

    @MainActor
    func testRecorderManualTimeoutReportsWhetherSystemReturnedAnyLocation() async throws {
        for receivesCoarseFix in [false, true] {
            try await withIsolatedRecorder { recorder, manager, _, clock in
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
                }
                await Task.yield()
                if receivesCoarseFix {
                    deliver(accuracy: 3_001, to: recorder, manager: manager, clock: clock)
                }
                let result = await request.value
                XCTAssertFalse(result)
                let expected = receivesCoarseFix
                    ? L10n.text("定位超时：系统返回的新位置精度不足，请重试。")
                    : L10n.text("定位超时：未收到系统定位回调，请重试。")
                XCTAssertEqual(recorder.lastError, expected)
            }
        }
    }

    @MainActor
    func testRecorderManualTimeoutReportsOldOrFutureSystemSamples() async throws {
        for offset in [-10.0, 1.0] {
            try await withIsolatedRecorder { recorder, manager, store, _ in
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
                }
                await Task.yield()
                XCTAssertTrue(manager.emitStandard([CLLocation(
                    coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                    altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 5,
                    timestamp: start.addingTimeInterval(offset)
                )]))
                let result = await request.value
                XCTAssertFalse(result)
                XCTAssertTrue(store.points.isEmpty)
                let expected = offset < 0
                    ? L10n.text("定位超时：系统仅返回了较早的位置，请重试。")
                    : L10n.text("定位超时：系统返回的位置时间异常，请重试。")
                XCTAssertEqual(recorder.lastError, expected)
            }
        }
    }

    @MainActor
    func testRecorderManualTimeoutAfterPauseRecoveryReportsMissingCallbacksAndClearsItOnRetry() async throws {
        try await withIsolatedRecorder { recorder, manager, _, _ in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
            }
            await Task.yield()
            manager.pauseStandardUpdates()
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertEqual(recorder.lastError, L10n.text("定位超时：未收到系统定位回调，请重试。"))
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
            }
            await Task.yield()
            XCTAssertNil(recorder.lastError)
            let retryResult = await retry.value
            XCTAssertFalse(retryResult)
            XCTAssertEqual(recorder.lastError, L10n.text("定位超时：未收到系统定位回调，请重试。"))
        }
    }

    @MainActor
    func testRecorderManualTimeoutReportsEmptyOrInvalidSystemData() async throws {
        for receivesInvalidSample in [false, true] {
            try await withIsolatedRecorder { recorder, manager, store, _ in
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
                }
                await Task.yield()
                let samples: [CLLocation] = receivesInvalidSample ? [CLLocation(
                    coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                    altitude: .nan, horizontalAccuracy: 8, verticalAccuracy: -1,
                    timestamp: start
                )] : []
                XCTAssertTrue(manager.emitStandard(samples))
                let result = await request.value
                XCTAssertFalse(result)
                XCTAssertTrue(store.points.isEmpty, "Invalid altitude is reported without inventing a replacement height.")
                let expected = receivesInvalidSample
                    ? L10n.text("定位超时：系统返回的位置数据无效，请重试。")
                    : L10n.text("定位超时：系统未返回位置数据，请重试。")
                XCTAssertEqual(recorder.lastError, expected)
            }
        }
    }

    @MainActor
    func testRecorderAcceptsValidCoordinatesWithoutMeasuredAltitude() async throws {
        try await withIsolatedRecorder { recorder, manager, store, _ in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 1)
            }
            await Task.yield()
            XCTAssertTrue(manager.emitStandard([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: -1, timestamp: start
            )]))
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            let point = try XCTUnwrap(store.points.first)
            XCTAssertNil(point.measuredAltitude)
            XCTAssertEqual(point.measuredHorizontalAccuracy, 8)
        }
    }

    @MainActor
    func testRecorderCoarseVisitIsStoredAndStartsBoundedRefinement() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            clock.date = start.addingTimeInterval(1)
            let visit = RecorderVisit()
            visit.suppliedArrivalDate = clock.date
            recorder.locationManager(manager, didVisit: visit)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600],
                           "A valid <=1000 m visit must persist immediately so brief background wakes never drop it.")
            XCTAssertNil(recorder.approximateLocationNotice,
                         "Hold the approximate notice while bounded refinement is still running.")
            XCTAssertFalse(recorder.approximateLocationNoticeIsSaved)
            XCTAssertTrue(manager.isUpdating,
                          "A coarse visit still starts one bounded attempt to improve precision.")
            XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
            let startCount = manager.starts
            recorder.locationManager(manager, didVisit: visit)
            XCTAssertEqual(manager.starts, startCount,
                           "Redelivery of the same coarse visit cannot restart or extend precision capture.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertFalse(manager.isUpdating)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testRecorderManualRequestGetsItsOwnWindowAfterPassiveLowPowerRefinement() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            XCTAssertTrue(recorder.isRecording)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600],
                           "The passive 600 m event persists immediately instead of risking loss in background memory.")
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertFalse(recorder.approximateLocationNoticeIsSaved)
            let passiveStarts = manager.starts
            let passiveStops = manager.stops
            XCTAssertGreaterThan(passiveStarts, 0)
            clock.date = start.addingTimeInterval(11)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            XCTAssertGreaterThan(manager.starts, passiveStarts,
                                 "The explicit action must start the standard-location stream.")
            XCTAssertGreaterThan(manager.stops, passiveStops,
                                 "Restarting an existing passive standard stream requires stop then start to request a new initial fix.")
            XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
            XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
            XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
            clock.date = start.addingTimeInterval(13)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result,
                          "An explicit request must receive its full acquisition window instead of inheriting an almost-expired passive deadline.")
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
            XCTAssertGreaterThan(try XCTUnwrap(store.points.last?.timestamp), start.addingTimeInterval(11))
            XCTAssertTrue(recorder.isRecording)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testRecorderFreshAlreadyDurableSystemObservationCompletesWithoutDuplicate() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.05)
            }
            await Task.yield()
            clock.date = start.addingTimeInterval(0.001)
            let observed = point(at: clock.date)
            XCTAssertTrue(store.appendLiveObservation(
                observed, requestedAt: start, responseAt: clock.date
            ))
            recorder.locationManager(manager, didUpdateLocations: [CLLocation(
                coordinate: .init(latitude: observed.latitude, longitude: observed.longitude),
                altitude: observed.altitude, horizontalAccuracy: observed.horizontalAccuracy,
                verticalAccuracy: 10, timestamp: observed.timestamp
            )])
            let result = await request.value
            XCTAssertTrue(result,
                          "The actual callback is fresh for this request and exactly matches a durable observation; deduplication must not turn it into a failed capture.")
            XCTAssertEqual(store.points.map(\.id), [observed.id])
            XCTAssertEqual(store.points.last?.timestamp, observed.timestamp)
        }
    }

    @MainActor
    func testAutomaticCaptureEntryRequiresTheEnabledLocalSchedule() async throws {
        try await withIsolatedRecorder { recorder, manager, store, _ in
            let starts = manager.starts
            let succeeded = await recorder.requestAutomaticGPXLocationAndWait(in: .foreground)
            XCTAssertFalse(succeeded)
            XCTAssertEqual(manager.starts, starts)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testDisablingScheduledCaptureEndsItsWaiterBeforeAQueuedCallbackCanPersist() async throws {
        for context in [GPXLocationCaptureContext.foreground, .background] {
            for notifiesSettingChange in [false, true] {
                for pausesBeforeDelivery in [false, true] {
                    var enabled = false
                    var publicationCount = 0
                    try await withIsolatedRecorder(
                        authorization: .authorizedAlways, automaticGPXEnabled: { enabled },
                        observeMutations: { _, _, _, _ in publicationCount += 1 }
                    ) { recorder, manager, store, clock in
                        enabled = true
                        let request = Task { @MainActor in
                            await recorder.requestAutomaticGPXLocationAndWait(in: context, timeout: 0.5)
                        }
                        await Task.yield()
                        clock.date = clock.date.addingTimeInterval(0.001)
                        let queued = try XCTUnwrap(manager.queuedStandardDelivery([CLLocation(
                            coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                            altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
                        )]))
                        let queuedPause = try XCTUnwrap(manager.queuedPauseNotification())
                        enabled = false
                        if notifiesSettingChange { recorder.automaticGPXSettingDidChange(enabled: false) }
                        if pausesBeforeDelivery {
                            queuedPause()
                            XCTAssertFalse(manager.isUpdating,
                                           "An already queued pause notification cannot restart a disabled automatic owner.")
                        }
                        queued()
                        let succeeded = await request.value
                        XCTAssertFalse(succeeded)
                        XCTAssertTrue(store.points.isEmpty)
                        XCTAssertEqual(publicationCount, 0)
                        XCTAssertFalse(manager.isUpdating)
                    }
                }
            }
        }
    }

    @MainActor
    func testDisablingScheduledCapturePreservesCoalescedManualContinuousAndLowPowerOwners() async throws {
        for owner in ["manual", "continuous", "lowPower"] {
            var enabled = false
            try await withIsolatedRecorder(
                authorization: .authorizedAlways, automaticGPXEnabled: { enabled }
            ) { recorder, manager, store, clock in
                if owner == "continuous" { recorder.startTimedRecording(for: 60) }
                if owner == "lowPower" { recorder.setRecordingEnabled(true) }
                let originalEnd = recorder.timedRecordingEndsAt
                enabled = true
                let automatic = Task { @MainActor in
                    await recorder.requestAutomaticGPXLocationAndWait(in: .foreground, timeout: 0.5)
                }
                await Task.yield()
                let manual: Task<Bool, Never>?
                if owner == "manual" {
                    manual = Task { @MainActor in await recorder.requestManualGPXLocationAndWait(timeout: 0.5) }
                    await Task.yield()
                } else { manual = nil }
                enabled = false
                recorder.automaticGPXSettingDidChange(enabled: false)
                let automaticResult = await automatic.value
                XCTAssertFalse(automaticResult)
                if owner == "lowPower" {
                    XCTAssertTrue(recorder.isRecording)
                    XCTAssertTrue(manager.monitorsSignificantChanges)
                    XCTAssertTrue(manager.monitorsVisits)
                    deliver(accuracy: 8, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
                    XCTAssertEqual(store.points.last?.source, .significantChange)
                } else {
                    XCTAssertTrue(manager.isUpdating)
                    XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
                    deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                    if let manual {
                        let manualResult = await manual.value
                        XCTAssertTrue(manualResult)
                        XCTAssertEqual(recorder.lastManualCapturePoint?.id, store.points.last?.id)
                    } else {
                        XCTAssertEqual(store.points.last?.source, .timedGPS)
                        XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
                    }
                }
                XCTAssertEqual(store.points.count, 1)
            }
        }
    }

    @MainActor
    func testRecorderManualTakeoverDoesNotRestartAnExistingAutomaticWaiter() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways, automaticGPXEnabled: { true }) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
            clock.date = start.addingTimeInterval(11)
            let automatic = Task { @MainActor in
                await recorder.requestAutomaticGPXLocationAndWait(in: .foreground)
            }
            await Task.yield()
            let stopsBeforeManual = manager.stops
            clock.date = start.addingTimeInterval(11.1)
            let manual = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            XCTAssertEqual(manager.stops, stopsBeforeManual,
                           "An existing explicit waiter owns the shared standard stream.")
            clock.date = start.addingTimeInterval(13)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let automaticResult = await automatic.value
            let manualResult = await manual.value
            XCTAssertFalse(automaticResult)
            XCTAssertFalse(manualResult)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600],
                           "The earlier passive approximation remains; the expired request cannot authorize the late fix.")
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testRecorderOldDurableCacheCannotCompleteNewManualCapture() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let old = point(at: start.addingTimeInterval(-10))
            XCTAssertTrue(store.append(old))
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
            }
            await Task.yield()
            recorder.locationManager(manager, didUpdateLocations: [CLLocation(
                coordinate: .init(latitude: old.latitude, longitude: old.longitude),
                altitude: old.altitude, horizontalAccuracy: old.horizontalAccuracy,
                verticalAccuracy: 10, timestamp: old.timestamp
            )])
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertEqual(store.points.map(\.id), [old.id])
            XCTAssertEqual(recorder.lastError, L10n.text("定位超时：系统仅返回了较早的位置，请重试。"))
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            XCTAssertNil(recorder.lastError, "A new action must clear the previous attempt's error.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let retryResult = await retry.value
            XCTAssertTrue(retryResult)
            XCTAssertNil(recorder.lastError)
        }
    }

    @MainActor
    func testRecorderContinuousWhenInUseKeepsBackgroundStreamUntilExplicitStop() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            recorder.startTimedRecording(for: 60)
            XCTAssertNotNil(recorder.timedRecordingEndsAt)
            XCTAssertTrue(manager.allowsBackgroundLocationUpdates,
                          "A foreground-started continuous session supports WhenInUse background delivery.")
            XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
            XCTAssertGreaterThan(manager.starts, 0)
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone,
                           "A poor first fix must not suppress subsequent stationary improvements.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, 20)
            recorder.stopTimedRecording()
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        }
    }

    @MainActor
    func testRecorderAuthorizationReadingTimeDoesNotConsumeCaptureTimeout() async throws {
        try await withIsolatedRecorder(authorization: .notDetermined) { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.05)
                completed = result
                return result
            }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(90))
            XCTAssertGreaterThan(manager.authorizationRequests, 0)
            XCTAssertNil(completed, "Reading the permission alert must not consume the GPS acquisition budget.")
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.locationManagerDidChangeAuthorization(manager)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
        }
    }

    @MainActor
    func testRecorderImpreciseFirstFixWaitsForImprovedDurableObservation() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
                completed = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            await Task.yield()
            XCTAssertNil(completed, "A 120 m initial fix must leave the precise stream running.")
            XCTAssertTrue(store.points.isEmpty, "The initial stage buffers a 120 m candidate.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
        }
    }

    @MainActor
    func testRecorderCancellationCannotCommitBufferedCoarseFix() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(store.points.isEmpty)
            request.cancel()
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertNil(recorder.lastManualCapturePoint)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertTrue(store.points.isEmpty)
        }
    }
    @MainActor
    func testRecorderManualUsesRecentContinuousObservationWithoutAnotherCallback() async throws {
        var mutations: [(Bool, Bool)] = []
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            mutations.append((export, sync))
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let observed = try XCTUnwrap(store.points.last)
            XCTAssertEqual(observed.source, .timedGPS)
            XCTAssertEqual(try store.persistedObservation(
                matching: observed, requestedAt: observed.timestamp, responseAt: clock.date
            )?.cloudPayloadVersion, observed.cloudPayloadVersion)
            let originalEnd = recorder.timedRecordingEndsAt
            let originalStarts = manager.starts
            let originalStops = manager.stops
            let originalMutationCount = mutations.count
            clock.date = observed.timestamp.addingTimeInterval(0.1)

            let succeeded = await recorder.requestManualGPXLocationAndWait(timeout: 0.05)

            XCTAssertTrue(succeeded, "A just-committed continuous observation must work even when a stationary system stream sends no second callback.")
            XCTAssertEqual(recorder.lastManualCapturePoint?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertNil(recorder.lastError)
            XCTAssertEqual(store.points.map(\.id), [observed.id])
            XCTAssertEqual(try store.persistedObservation(
                matching: observed, requestedAt: clock.date, responseAt: clock.date
            )?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertEqual(mutations.count, originalMutationCount,
                           "Reusing a durable observation cannot publish another point, GPX mutation or upload demand.")
            XCTAssertTrue(resumedPublication.isEmpty)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            XCTAssertEqual(manager.starts, originalStarts)
            XCTAssertEqual(manager.stops, originalStops)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(manager.distanceFilter, 20)
        }
    }

    @MainActor
    func testRecorderRecentContinuousObservationMustRemainFreshPreciseAndNotFutureDated() async throws {
        for (age, accuracy) in [(2.001, 8.0), (0.1, 120.0), (-0.001, 8.0)] {
            var mutationCount = 0
            try await withIsolatedRecorder(observeMutations: { _, _, _, _ in mutationCount += 1 }) {
                recorder, manager, store, clock in
                recorder.startTimedRecording(for: 60)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                if accuracy != 8 {
                    clock.date = start.addingTimeInterval(3)
                    deliver(accuracy: accuracy, to: recorder, manager: manager, clock: clock)
                    clock.date = start.addingTimeInterval(7.001)
                    recorder.advanceStagedCaptureForTesting()
                    deliver(accuracy: accuracy, to: recorder, manager: manager, clock: clock)
                }
                let observed = try XCTUnwrap(store.points.last)
                let originalIDs = store.points.map(\.id)
                let originalEnd = recorder.timedRecordingEndsAt
                let originalStarts = manager.starts
                let originalStops = manager.stops
                let originalMutations = mutationCount
                let originalDistanceFilter = manager.distanceFilter
                clock.date = observed.timestamp.addingTimeInterval(age)

                let succeeded = await recorder.requestManualGPXLocationAndWait(timeout: 0.02)

                XCTAssertFalse(succeeded, "A sample with age \(age) and accuracy \(accuracy) cannot satisfy a new action without another callback.")
                XCTAssertNil(recorder.lastManualCapturePoint)
                XCTAssertEqual(recorder.lastError, L10n.text("定位超时：未收到系统定位回调，请重试。"))
                XCTAssertEqual(store.points.map(\.id), originalIDs)
                XCTAssertEqual(store.points.last?.timestamp, observed.timestamp,
                               "Clock changes cannot retimestamp an earlier observation.")
                XCTAssertEqual(mutationCount, originalMutations)
                XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
                XCTAssertEqual(manager.starts, originalStarts)
                XCTAssertEqual(manager.stops, originalStops)
                XCTAssertTrue(manager.isUpdating)
                XCTAssertEqual(manager.distanceFilter, originalDistanceFilter)
            }
        }
    }

    @MainActor
    func testRecorderManualRejectsDeletedOrReplacedRecentContinuousObservation() async throws {
        for replacesPayload in [false, true] {
            var mutationCount = 0
            try await withIsolatedRecorder(observeMutations: { _, _, _, _ in mutationCount += 1 }) {
                recorder, manager, store, clock in
                recorder.startTimedRecording(for: 60)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                let observed = try XCTUnwrap(store.points.last)
                XCTAssertTrue(store.removeAll())
                if replacesPayload {
                    XCTAssertTrue(store.append(LocationPoint(
                        id: observed.id, timestamp: observed.timestamp,
                        latitude: observed.latitude + 0.01, longitude: observed.longitude,
                        altitude: observed.altitude, horizontalAccuracy: observed.horizontalAccuracy,
                        source: observed.source
                    )))
                }
                XCTAssertNil(try store.persistedObservation(
                    matching: observed, requestedAt: observed.timestamp, responseAt: clock.date
                ))
                let currentPayloads = store.points.map(\.cloudPayloadVersion)
                let originalMutationCount = mutationCount
                clock.date = observed.timestamp.addingTimeInterval(0.1)

                let succeeded = await recorder.requestManualGPXLocationAndWait(timeout: 0.02)

                XCTAssertFalse(succeeded, "A retained callback cannot certify a deleted or replaced SQLite payload.")
                XCTAssertNil(recorder.lastManualCapturePoint)
                XCTAssertEqual(store.points.map(\.cloudPayloadVersion), currentPayloads)
                XCTAssertEqual(mutationCount, originalMutationCount)
                XCTAssertTrue(manager.isUpdating)
            }
        }
    }

    @MainActor
    func testRecorderManualRejectsRecentContinuousObservationAcrossStorageAndAccountContext() async throws {
        for changesAccount in [false, true] {
            var mutationCount = 0
            try await withIsolatedRecorder(observeMutations: { _, _, _, _ in mutationCount += 1 }) {
                recorder, manager, store, clock in
                let firstScope = String(repeating: "a", count: 64)
                let secondScope = String(repeating: "b", count: 64)
                if changesAccount {
                    try store.setStorageMode(.localAndICloud)
                    try store.bind(toCloudAccountScope: firstScope)
                }
                recorder.startTimedRecording(for: 60)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                let observed = try XCTUnwrap(store.points.last)
                clock.date = observed.timestamp.addingTimeInterval(0.1)
                if changesAccount {
                    try store.bind(toCloudAccountScope: secondScope)
                    XCTAssertTrue(store.points.isEmpty)
                    XCTAssertTrue(store.appendLiveObservation(
                        observed, requestedAt: observed.timestamp, responseAt: clock.date
                    ))
                } else {
                    try store.setStorageMode(.localAndICloud)
                }
                XCTAssertEqual(try store.persistedObservation(
                    matching: observed, requestedAt: clock.date, responseAt: clock.date
                )?.cloudPayloadVersion, observed.cloudPayloadVersion,
                               "The negative case must retain the exact payload in SQLite, so a context mismatch is independently exercised.")
                let currentPayloads = store.points.map(\.cloudPayloadVersion)
                let originalMutations = mutationCount

                let succeeded = await recorder.requestManualGPXLocationAndWait(timeout: 0.02)

                XCTAssertFalse(succeeded, "A location callback belongs to the storage and account context that actually received it.")
                XCTAssertNil(recorder.lastManualCapturePoint)
                XCTAssertEqual(store.points.map(\.cloudPayloadVersion), currentPayloads)
                XCTAssertEqual(mutationCount, originalMutations)
                XCTAssertTrue(manager.isUpdating)
            }
        }
    }

    @MainActor
    func testRecorderRecentContinuousObservationCannotBypassAuthorizationOrCancellation() async throws {
        for interruption in ["reduced", "denied", "restricted", "cancelled"] {
            var mutationCount = 0
            try await withIsolatedRecorder(observeMutations: { _, _, _, _ in mutationCount += 1 }) {
                recorder, manager, store, clock in
                recorder.startTimedRecording(for: 60)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                let observed = try XCTUnwrap(store.points.last)
                clock.date = observed.timestamp.addingTimeInterval(0.1)
                let originalMutationCount = mutationCount
                if interruption == "reduced" { manager.suppliedAccuracy = .reducedAccuracy }
                if interruption == "denied" { manager.suppliedAuthorization = .denied }
                if interruption == "restricted" { manager.suppliedAuthorization = .restricted }
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.02)
                }
                if interruption == "cancelled" { request.cancel() }
                let succeeded = await request.value

                XCTAssertFalse(succeeded, "Recent SQLite data cannot bypass \(interruption) at the explicit capture entrypoint.")
                XCTAssertNil(recorder.lastManualCapturePoint)
                XCTAssertEqual(store.points.map(\.cloudPayloadVersion), [observed.cloudPayloadVersion])
                XCTAssertEqual(mutationCount, originalMutationCount)
            }
        }
    }

    @MainActor
    func testRecorderBorrowedContinuousRedeliveryUsesDurableObservationWithoutDuplicateMutation() async throws {
        var mutationCount = 0
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, _, _ in mutationCount += 1 },
                                       resumeDeferredPublication: { resumedPublication.append($0) }) {
            recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(3)
            let systemObservation = CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 50, verticalAccuracy: 10,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([systemObservation]))
            let observed = try XCTUnwrap(store.points.last)
            let originalIDs = store.points.map(\.id)
            let originalEnd = recorder.timedRecordingEndsAt
            let originalStarts = manager.starts
            let originalStops = manager.stops
            let originalMutations = mutationCount
            clock.date = observed.timestamp.addingTimeInterval(0.1)
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.05)
                completed = result
                return result
            }
            await Task.yield()
            XCTAssertEqual(completed, true, "A durable 50 m observation already satisfies the initial stage.")
            XCTAssertTrue(manager.emitStandard([systemObservation]),
                          "Redeliver the exact CLLocation, including its original timestamp.")
            let succeeded = await request.value

            XCTAssertTrue(succeeded, "A fresh observation at the initial-stage boundary may use its still-durable row.")
            XCTAssertEqual(recorder.lastManualCapturePoint?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertEqual(store.points.map(\.id), originalIDs)
            XCTAssertEqual(try store.persistedObservation(
                matching: observed, requestedAt: clock.date, responseAt: clock.date
            )?.cloudPayloadVersion, observed.cloudPayloadVersion)
            XCTAssertEqual(mutationCount, originalMutations)
            XCTAssertTrue(resumedPublication.isEmpty)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            XCTAssertEqual(manager.starts, originalStarts)
            XCTAssertEqual(manager.stops, originalStops)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(manager.distanceFilter, 20)
        }
    }

    @MainActor
    func testRecorderManualRequestBorrowsAndRestoresContinuousStream() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, 20)
            // This test exercises waiting for a new callback, not reuse of a just-received fix.
            clock.date = clock.date.addingTimeInterval(3)
            let originalEndDate = recorder.timedRecordingEndsAt
            let originalStopCount = manager.stops
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
                completed = result
                return result
            }
            await Task.yield()
            XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            await Task.yield()
            XCTAssertNil(completed)
            XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertEqual(manager.distanceFilter, 20)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEndDate)
            XCTAssertEqual(manager.stops, originalStopCount,
                           "Completing a borrowed manual request must not stop the continuous stream.")
            XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
            recorder.stopTimedRecording()
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
            XCTAssertGreaterThan(manager.stops, originalStopCount)
        }
    }

    @MainActor
    func testRecorderManualIntermediateFixesDeferGPXAndSyncToOwningAction() async throws {
        var publicationRequests: [(Bool, Bool)] = []
        try await withIsolatedRecorder(observeMutations: { _, _, exportGPX, sync in
            publicationRequests.append((exportGPX, sync))
        }) { recorder, manager, _, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(publicationRequests.isEmpty, "The current stage has not admitted the 120 m candidate.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertEqual(publicationRequests.count, 1)
            XCTAssertTrue(publicationRequests.allSatisfy { !$0.0 && !$0.1 })
        }
    }

    @MainActor
    func testRecorderCancelledManualCaptureReturnsContinuousPublicationWithoutReplayingMutations() async throws {
        var mutations: [[UUID]] = []
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { points, _, export, sync in
            mutations.append(points.map(\.id))
            XCTAssertFalse(export)
            XCTAssertFalse(sync)
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let savedIDs = store.points.map(\.id)
            XCTAssertTrue(mutations.isEmpty)
            XCTAssertTrue(resumedPublication.isEmpty)
            request.cancel()
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertTrue(resumedPublication.isEmpty,
                          "A buffered candidate creates no publication work to resume.")
            XCTAssertTrue(mutations.isEmpty, "Cancellation cannot publish an unadmitted observation.")
            XCTAssertEqual(store.points.map(\.id), savedIDs)
            XCTAssertTrue(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderCancelledManualWaitsForOtherManualOwnerBeforeReturningPublication() async throws {
        var mutationCount = 0
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, _, _ in
            mutationCount += 1
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let first = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            let second = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            first.cancel()
            let firstResult = await first.value
            XCTAssertFalse(firstResult)
            XCTAssertTrue(resumedPublication.isEmpty, "A second manual owner still controls publication.")
            second.cancel()
            let secondResult = await second.value
            XCTAssertFalse(secondResult)
            XCTAssertTrue(resumedPublication.isEmpty, "Neither owner committed the buffered candidate.")
            XCTAssertEqual(mutationCount, 0)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderSuccessfulManualCaptureDoesNotDuplicateContinuousPublication() async throws {
        var publicationRequests: [(Bool, Bool)] = []
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            publicationRequests.append((export, sync))
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(publicationRequests.isEmpty, "The current stage has not admitted the 120 m candidate.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertTrue(resumedPublication.isEmpty, "The successful manual action already owns the GPX write and sync.")
            XCTAssertEqual(publicationRequests.count, 1)
            XCTAssertTrue(publicationRequests.allSatisfy { !$0.0 && !$0.1 })
            XCTAssertEqual(store.points.count, 1)
            XCTAssertTrue(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderCancelledStandaloneManualDoesNotStartAutomaticPublication() async throws {
        var mutationCount = 0
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            mutationCount += 1
            XCTAssertFalse(export)
            XCTAssertFalse(sync)
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            request.cancel()
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertTrue(resumedPublication.isEmpty)
            XCTAssertEqual(mutationCount, 0)
            XCTAssertTrue(store.points.isEmpty, "Cancellation must discard the unadmitted candidate.")
            XCTAssertFalse(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderHighSpeedContinuousSequenceSurvivesTemporaryFailureAndCoarseFix() async throws {
        var publicationRequests: [(Bool, Bool)] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            publicationRequests.append((export, sync))
        }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            @MainActor
            func emit(at seconds: TimeInterval, accuracy: Double) {
                clock.date = start.addingTimeInterval(seconds)
                let latitude = 51.5074 + (300.0 / 3.6 * seconds) / 111_195.0
                let sample = CLLocation(
                    coordinate: .init(latitude: latitude, longitude: -0.1278),
                    altitude: 10, horizontalAccuracy: accuracy, verticalAccuracy: 10,
                    course: 0, speed: 300.0 / 3.6, timestamp: clock.date
                )
                XCTAssertTrue(manager.emitStandard([sample]))
            }
            emit(at: 0, accuracy: 8)
            emit(at: 1, accuracy: 8)
            recorder.locationManager(manager, didFailWithError: NSError(
                domain: kCLErrorDomain, code: CLError.locationUnknown.rawValue
            ))
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            emit(at: 2, accuracy: 600)
            XCTAssertEqual(store.points.count, 2, "The 600 m observation is still awaiting admission.")
            emit(at: 3, accuracy: 8)
            emit(at: 4, accuracy: 8)
            XCTAssertEqual(store.points.map { $0.timestamp.timeIntervalSince(start) }, [0, 1, 3, 4])
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [8, 8, 8, 8])
            XCTAssertTrue(store.points.allSatisfy(\.canBeWrittenToGPX))
            XCTAssertGreaterThan(try XCTUnwrap(store.points.first).distance(to: XCTUnwrap(store.points.last)), 330)
            for observation in store.points {
                let durable = try store.persistedObservation(
                    matching: observation, requestedAt: start, responseAt: clock.date
                )
                XCTAssertEqual(durable?.id, observation.id, "Every accepted moving observation must exist in SQLite.")
            }
            XCTAssertEqual(publicationRequests.count, 4)
            XCTAssertTrue(publicationRequests.allSatisfy { $0.0 && $0.1 })
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
        }
    }

    @MainActor
    func testRecorderCancelledSoleManualCannotPersistCallbackBeforeActorCleanup() async throws {
        var publicationCount = 0
        try await withIsolatedRecorder(observeMutations: { _, _, _, _ in
            publicationCount += 1
        }) { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            request.cancel()
            // Cancellation is already observable, but its main-actor cleanup
            // cannot run before this synchronous system callback.
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertTrue(store.points.isEmpty,
                          "A cancelled sole owner cannot authorize a newly arriving observation.")
            XCTAssertEqual(publicationCount, 0,
                           "A callback after cancellation must not turn a manual action into automatic publication.")
            XCTAssertFalse(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderCancelledManualCallbackStillBelongsToLiveContinuousOwner() async throws {
        var publicationRequests: [(Bool, Bool)] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            publicationRequests.append((export, sync))
        }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            request.cancel()
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertEqual(store.points.count, 1)
            let observation = try XCTUnwrap(store.points.first)
            XCTAssertEqual(try store.persistedObservation(
                matching: observation, requestedAt: start, responseAt: clock.date
            )?.id, observation.id)
            XCTAssertEqual(publicationRequests.count, 1)
            XCTAssertTrue(publicationRequests.allSatisfy { $0.0 && $0.1 })
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            XCTAssertTrue(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderExpiredManualWaiterCannotAuthorizeLateCallbackWithoutAnotherOwner() async throws {
        for hasContinuousOwner in [false, true] {
            var publicationRequests: [(Bool, Bool)] = []
            try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
                publicationRequests.append((export, sync))
            }) { recorder, manager, store, clock in
                if hasContinuousOwner { recorder.startTimedRecording(for: 60) }
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
                }
                await Task.yield()
                XCTAssertTrue(manager.isUpdating)
                // The actor was suspended past this waiter's own deadline,
                // while the shared 12-second stream has not expired.
                clock.date = start.addingTimeInterval(0.6)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                let result = await request.value
                XCTAssertFalse(result)
                XCTAssertEqual(store.points.count, hasContinuousOwner ? 1 : 0)
                XCTAssertEqual(publicationRequests.count, hasContinuousOwner ? 1 : 0)
                XCTAssertTrue(publicationRequests.allSatisfy { $0.0 && $0.1 })
                XCTAssertEqual(manager.isUpdating, hasContinuousOwner)
            }
        }
    }

    @MainActor
    func testRecorderPrecisionInterruptionRestoresContinuousWithoutExtendingDeadline() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(3)
            let originalEnd = recorder.timedRecordingEndsAt
            let interrupted = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let oldObservation = try XCTUnwrap(store.points.first)
            manager.suppliedAccuracy = .reducedAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            let interruptedResult = await interrupted.value
            XCTAssertFalse(interruptedResult)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            clock.date = start.addingTimeInterval(5)
            manager.suppliedAccuracy = .fullAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let retryResult = await retry.value
            XCTAssertTrue(retryResult)
            XCTAssertNil(recorder.lastError)
            XCTAssertTrue(store.points.contains { $0.id == oldObservation.id })
            let recovered = try XCTUnwrap(store.points.last)
            XCTAssertEqual(try store.persistedObservation(
                matching: recovered, requestedAt: start.addingTimeInterval(5), responseAt: clock.date
            )?.id, recovered.id)
        }
    }

    @MainActor
    func testRecorderQueuedPreciseCallbackCannotRecordWhileAccuracyAuthorizationIsReduced() async throws {
        var publicationCount = 0
        try await withIsolatedRecorder(observeMutations: { _, _, _, _ in
            publicationCount += 1
        }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let queued = try XCTUnwrap(manager.queuedStandardDelivery([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: clock.date
            )]))
            manager.suppliedAccuracy = .reducedAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertFalse(manager.isUpdating)
            clock.date = start.addingTimeInterval(0.1)
            queued()
            XCTAssertTrue(store.points.isEmpty,
                          "A queued precise callback must respect the current reduced-accuracy authorization.")
            XCTAssertEqual(publicationCount, 0)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            manager.suppliedAccuracy = .fullAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(publicationCount, 1)
            XCTAssertEqual(store.points.first?.timestamp, clock.date)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
        }
    }

    @MainActor
    func testRecorderDeniedPermissionFailsCaptureAndExplicitRetryAfterRestoreWorks() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let interrupted = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            manager.suppliedAuthorization = .denied
            recorder.locationManagerDidChangeAuthorization(manager)
            let interruptedResult = await interrupted.value
            XCTAssertFalse(interruptedResult)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(manager.isUpdating)
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertFalse(manager.isUpdating,
                           "Permission restoration must not recreate a stopped continuous session.")
            clock.date = start.addingTimeInterval(5)
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let retryResult = await retry.value
            XCTAssertTrue(retryResult)
            XCTAssertNil(recorder.lastError)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertFalse(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderPaidInterruptionPreservesManualButDoesNotResumeStoppedContinuous() async throws {
        var access = true
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(hasFullAccess: { access },
                                       resumeDeferredPublication: { resumedPublication.append($0) }) {
            recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(3)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let firstID = try XCTUnwrap(store.points.first?.id)
            access = false
            recorder.reconcilePurchaseAccess(hasFullAccess: false)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertTrue(manager.isUpdating, "The explicit manual request survives paid-service shutdown.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertTrue(resumedPublication.isEmpty)
            XCTAssertTrue(store.points.contains { $0.id == firstID })
            XCTAssertFalse(manager.isUpdating)
            access = true
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(manager.isUpdating)
            recorder.startTimedRecording(for: 60)
            XCTAssertTrue(manager.isUpdating)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.count, 3)
        }
    }

    @MainActor
    func testRecorderDeferredPublicationDoesNotCrossStorageOrAccountContext() async throws {
        for changesAccount in [false, true] {
            var resumedPublication: [Bool] = []
            var mutationCount = 0
            try await withIsolatedRecorder(observeMutations: { _, _, _, _ in
                mutationCount += 1
            }, resumeDeferredPublication: { resumedPublication.append($0) }) {
                recorder, manager, store, clock in
                let firstScope = String(repeating: "a", count: 64)
                let secondScope = String(repeating: "b", count: 64)
                if changesAccount {
                    try store.setStorageMode(.localAndICloud)
                    try store.bind(toCloudAccountScope: firstScope)
                }
                recorder.startTimedRecording(for: 60)
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                clock.date = start.addingTimeInterval(3)
                let request = Task { @MainActor in
                    await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
                }
                await Task.yield()
                deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
                let observation = try XCTUnwrap(store.points.first)
                if changesAccount {
                    try store.bind(toCloudAccountScope: secondScope)
                    XCTAssertTrue(store.points.isEmpty)
                } else {
                    try store.setStorageMode(.localAndICloud)
                }
                request.cancel()
                let result = await request.value
                XCTAssertFalse(result)
                XCTAssertTrue(resumedPublication.isEmpty,
                              "Old-context manual deferral cannot authorize publication in the current context.")
                XCTAssertEqual(mutationCount, 1, "Context changes cannot replay a location mutation.")
                XCTAssertTrue(manager.isUpdating)
                if changesAccount {
                    try store.bind(toCloudAccountScope: firstScope)
                }
                let reloaded = try XCTUnwrap(store.points.first { $0.id == observation.id })
                XCTAssertEqual(reloaded.cloudPayloadVersion, observation.cloudPayloadVersion,
                               "An account reload may normalize Date to SQLite's Unix-epoch precision only.")
                XCTAssertEqual(try store.persistedObservation(
                    matching: reloaded, requestedAt: start, responseAt: clock.date
                )?.id, observation.id, "Context changes must retain the previously committed observation in SQLite.")
            }
        }
    }

    @MainActor
    func testRecorderPermanentManualErrorReturnsPublicationAndContinuousRecovers() async throws {
        var publicationRequests: [(Bool, Bool)] = []
        var resumedPublication: [Bool] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            publicationRequests.append((export, sync))
        }, resumeDeferredPublication: { resumedPublication.append($0) }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.5)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(publicationRequests.isEmpty, "The current stage has not admitted the 120 m candidate.")
            recorder.locationManager(manager, didFailWithError: NSError(
                domain: kCLErrorDomain, code: CLError.network.rawValue
            ))
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertTrue(resumedPublication.isEmpty, "No buffered observation was committed before the error.")
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(publicationRequests.count, 1)
            let recoveredPublication = try XCTUnwrap(publicationRequests.first)
            XCTAssertTrue(recoveredPublication.0)
            XCTAssertTrue(recoveredPublication.1)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertNil(recorder.lastError)
        }
    }

    @MainActor
    func testRecorderReportedPauseRestartsLiveContinuousStreamWithoutExtendingSession() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let originalEnd = recorder.timedRecordingEndsAt
            let startsBeforePause = manager.starts
            XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
            clock.date = start.addingTimeInterval(5)
            manager.pauseStandardUpdates()
            XCTAssertFalse(manager.isPaused,
                           "An actual pause notification must recover a still-authorized continuous owner.")
            XCTAssertEqual(manager.starts, startsBeforePause + 1)
            XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
            XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
            XCTAssertEqual(manager.distanceFilter, 20)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.count, 2)
            let observation = try XCTUnwrap(store.points.last)
            XCTAssertEqual(try store.persistedObservation(
                matching: observation, requestedAt: start, responseAt: clock.date
            )?.id, observation.id)
        }
    }

    @MainActor
    func testRecorderReportedPauseRecoversBorrowedManualAndAutomaticWithoutRestartingHealthyJoins() async throws {
        for isManual in [true, false] {
            try await withIsolatedRecorder(automaticGPXEnabled: { !isManual }) { recorder, manager, store, clock in
                recorder.startTimedRecording(for: 60)
                let originalEnd = recorder.timedRecordingEndsAt
                let healthyStarts = manager.starts
                let healthyStops = manager.stops
                let request = Task { @MainActor in
                    isManual ? await recorder.requestManualGPXLocationAndWait()
                        : await recorder.requestAutomaticGPXLocationAndWait(in: .foreground)
                }
                await Task.yield()
                XCTAssertEqual(manager.starts, healthyStarts,
                               "Joining a healthy continuous stream must not request a second start.")
                XCTAssertEqual(manager.stops, healthyStops)
                clock.date = start.addingTimeInterval(5)
                manager.pauseStandardUpdates()
                XCTAssertFalse(manager.isPaused)
                XCTAssertEqual(manager.starts, healthyStarts + 1)
                XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
                XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
                XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
                if manager.isPaused {
                    request.cancel()
                    _ = await request.value
                    return
                }
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                let result = await request.value
                XCTAssertTrue(result)
                XCTAssertTrue(manager.isUpdating)
                XCTAssertEqual(manager.distanceFilter, 20)
                XCTAssertEqual(store.points.count, 1)
            }
        }
    }

    @MainActor
    func testRecorderReportedPauseDoesNotExtendManualDeadlineOrRestartExpiredOwner() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            let originalStarts = manager.starts
            clock.date = start.addingTimeInterval(11)
            manager.pauseStandardUpdates()
            XCTAssertFalse(manager.isPaused)
            XCTAssertEqual(manager.starts, originalStarts + 1)
            if manager.isPaused {
                request.cancel()
                _ = await request.value
                return
            }
            let restoredStarts = manager.starts
            clock.date = start.addingTimeInterval(13)
            manager.pauseStandardUpdates()
            XCTAssertEqual(manager.starts, restoredStarts,
                           "A pause after the original deadline cannot create another capture window.")
            XCTAssertFalse(manager.isUpdating)
            if manager.isUpdating { request.cancel() }
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testRecorderStalePauseAfterManualCompletionDoesNotStartPassiveStandardStream() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            let queuedPause = try XCTUnwrap(manager.queuedPauseNotification())
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            XCTAssertTrue(result)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertFalse(manager.isUpdating)
            let startsAfterCompletion = manager.starts
            queuedPause()
            XCTAssertEqual(manager.starts, startsAfterCompletion)
            XCTAssertFalse(manager.isUpdating,
                           "A stale callback cannot turn the restored low-power service into a continuous GPS stream.")
            XCTAssertEqual(store.points.count, 1)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testRecorderQueuedPauseAfterAccuracyReductionCannotRestartUntilAuthorizationRestores() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let queuedPause = try XCTUnwrap(manager.queuedPauseNotification())
            manager.suppliedAccuracy = .reducedAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            let startsAfterReduction = manager.starts
            queuedPause()
            XCTAssertEqual(manager.starts, startsAfterReduction)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            manager.suppliedAccuracy = .fullAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
        }
    }

    @MainActor
    func testRecorderCaptureEntrypointsReadRestoredSystemAuthorizationBeforeDelegateArrives() async throws {
        for mode in ["manual", "automatic", "continuous", "lowPower"] {
            try await withIsolatedRecorder(authorization: .denied, automaticGPXEnabled: { mode == "automatic" }) { recorder, manager, store, clock in
                manager.suppliedAuthorization = .authorizedAlways
                if mode == "continuous" {
                    recorder.startTimedRecording(for: 60)
                    XCTAssertEqual(recorder.authorizationStatus, .authorizedAlways)
                    XCTAssertTrue(manager.isUpdating)
                    if manager.isUpdating {
                        deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                    }
                } else if mode == "lowPower" {
                    recorder.setRecordingEnabled(true)
                    XCTAssertEqual(recorder.authorizationStatus, .authorizedAlways)
                    XCTAssertTrue(recorder.isRecording)
                    if recorder.isRecording {
                        deliver(accuracy: 8, to: recorder, manager: manager, clock: clock,
                                usesPassiveMonitor: true)
                    }
                    recorder.setRecordingEnabled(false)
                } else {
                    let request = Task { @MainActor in
                        mode == "manual" ? await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
                            : await recorder.requestAutomaticGPXLocationAndWait(in: .foreground, timeout: 0.2)
                    }
                    await Task.yield()
                    XCTAssertEqual(recorder.authorizationStatus, .authorizedAlways)
                    XCTAssertTrue(manager.isUpdating)
                    if manager.isUpdating {
                        deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                    } else { request.cancel() }
                    let result = await request.value
                    XCTAssertTrue(result, "A restored system permission must work at the explicit capture entrypoint.")
                }
                XCTAssertEqual(store.points.count, 1, "The \(mode) entrypoint must save through real SQLite.")
            }
        }
    }

    @MainActor
    func testRecorderQueuedCallbackReadsRevokedSystemAuthorizationBeforeDelegateArrives() async throws {
        var mutations = 0
        try await withIsolatedRecorder(authorization: .authorizedAlways,
                                       observeMutations: { _, _, _, _ in mutations += 1 }) {
            recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            recorder.startTimedRecording(for: 60)
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            let queued = try XCTUnwrap(manager.queuedStandardDelivery([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278), altitude: 0,
                horizontalAccuracy: 8, verticalAccuracy: 5, timestamp: clock.date
            )]))
            manager.suppliedAuthorization = .denied
            queued()
            XCTAssertEqual(recorder.authorizationStatus, .denied)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertEqual(mutations, 0)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            if manager.isUpdating { request.cancel() }
            let result = await request.value
            XCTAssertFalse(result)

            manager.suppliedAuthorization = .authorizedAlways
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            if manager.isUpdating {
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            } else { retry.cancel() }
            let retried = await retry.value
            XCTAssertTrue(retried)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(mutations, 1)
        }
    }

    @MainActor
    func testRecorderQueuedCallbackReadsReducedAccuracyBeforeDelegateAndKeepsContinuousIntent() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            let queued = try XCTUnwrap(manager.queuedStandardDelivery([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278), altitude: 0,
                horizontalAccuracy: 8, verticalAccuracy: 5, timestamp: clock.date
            )]))
            manager.suppliedAccuracy = .reducedAccuracy
            queued()
            XCTAssertEqual(recorder.accuracyAuthorization, .reducedAccuracy)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            XCTAssertTrue(store.points.isEmpty)
            if manager.isUpdating { request.cancel() }
            let result = await request.value
            XCTAssertFalse(result)
            manager.suppliedAccuracy = .fullAccuracy
            let retry = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            if manager.isUpdating {
                deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            } else { retry.cancel() }
            let retried = await retry.value
            XCTAssertTrue(retried)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
        }
    }

    @MainActor
    func testRecorderCachedAlwaysDowngradeStopsPassiveOwnerButKeepsVisibleContinuousAndManual() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways, automaticGPXEnabled: { true }) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            recorder.startTimedRecording(for: 60)
            let originalEnd = recorder.timedRecordingEndsAt
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            let background = Task { @MainActor in
                await recorder.requestAutomaticGPXLocationAndWait(in: .background)
            }
            await Task.yield()
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.startTimedRecording(for: 60)
            XCTAssertEqual(recorder.authorizationStatus, .authorizedWhenInUse)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(recorder.timedRecordingEndsAt, originalEnd)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let result = await request.value
            let backgroundResult = await background.value
            XCTAssertTrue(result)
            XCTAssertFalse(backgroundResult,
                           "WhenInUse cannot complete a pending background-only capture after Always is revoked.")
            XCTAssertEqual(store.points.count, 1)
        }
    }

    @MainActor
    func testRecorderAccuracyChangeWhileAwaitingInitialPermissionKeepsManualRequestPending() async throws {
        for cancelBeforeAuthorization in [false, true] {
            try await withIsolatedRecorder(authorization: .notDetermined) { recorder, manager, store, clock in
                var completed: Bool?
                let request = Task { @MainActor in
                    let result = await recorder.requestManualGPXLocationAndWait()
                    completed = result
                    return result
                }
                await Task.yield()
                manager.suppliedAccuracy = .reducedAccuracy
                recorder.locationManagerDidChangeAuthorization(manager)
                await Task.yield()
                XCTAssertNil(completed, "An accuracy-only notification must not dismiss the initial permission waiter.")
                XCTAssertFalse(manager.isUpdating)
                XCTAssertTrue(store.points.isEmpty)
                manager.suppliedAccuracy = .fullAccuracy
                recorder.locationManagerDidChangeAuthorization(manager)
                if cancelBeforeAuthorization {
                    request.cancel()
                    let result = await request.value
                    XCTAssertFalse(result)
                    manager.suppliedAuthorization = .authorizedWhenInUse
                    recorder.locationManagerDidChangeAuthorization(manager)
                    XCTAssertFalse(manager.isUpdating, "Granting permission must not revive a canceled request.")
                    XCTAssertTrue(store.points.isEmpty)
                } else {
                    manager.suppliedAuthorization = .authorizedWhenInUse
                    recorder.locationManagerDidChangeAuthorization(manager)
                    if manager.isUpdating {
                        deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
                    } else {
                        request.cancel()
                    }
                    let result = await request.value
                    XCTAssertTrue(result)
                    XCTAssertEqual(store.points.count, 1)
                }
            }
        }
    }

    @MainActor
    func testRecorderAlwaysDowngradeRemovesUnsharedPassiveRefinementOwner() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600],
                           "The authorized passive event persists immediately while Always is active.")
            clock.date = clock.date.addingTimeInterval(1)
            let queued = try XCTUnwrap(manager.queuedStandardDelivery([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 5, timestamp: clock.date
            )]))
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(manager.isUpdating, "An obsolete passive owner cannot keep a foreground precise stream alive.")
            queued()
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600],
                           "The removed passive owner cannot commit the queued post-downgrade fix.")
        }
    }

    @MainActor
    func testRecorderErrorCallbackReadsRevokedSystemAuthorizationBeforeDelegateArrives() async throws {
        for code in [CLError.Code.locationUnknown, .denied] {
            try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, _ in
                recorder.setRecordingEnabled(true)
                recorder.startTimedRecording(for: 60)
                let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
                await Task.yield()
                manager.suppliedAuthorization = .denied
                recorder.locationManager(manager, didFailWithError: NSError(
                    domain: kCLErrorDomain, code: code.rawValue
                ))
                XCTAssertEqual(recorder.authorizationStatus, .denied)
                XCTAssertFalse(manager.isUpdating)
                XCTAssertFalse(recorder.isRecording)
                XCTAssertNil(recorder.timedRecordingEndsAt)
                request.cancel()
                let result = await request.value
                XCTAssertFalse(result)
                XCTAssertTrue(store.points.isEmpty)
            }
        }
    }

    @MainActor
    func testRecorderDeadlineKeepsBestDurableFixAndItsOriginalTimestamp() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            var completed: Bool?
            let request = Task { @MainActor in
                let result = await recorder.requestManualGPXLocationAndWait(timeout: 0.08)
                completed = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 1_200, to: recorder, manager: manager, clock: clock)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            let bestTimestamp = clock.date
            deliver(accuracy: 900, to: recorder, manager: manager, clock: clock)
            XCTAssertNil(completed)
            XCTAssertTrue(store.points.isEmpty, "Unadmitted fallback candidates stay outside the durable track.")
            let result = await request.value
            XCTAssertTrue(result, "An acceptable buffered fallback is committed at its deadline.")
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 600)
            XCTAssertEqual(store.points.last?.timestamp, bestTimestamp)
            XCTAssertEqual(recorder.lastManualCapturePoint?.horizontalAccuracy, 600)
            XCTAssertEqual(recorder.lastManualCapturePoint?.timestamp, bestTimestamp)
            XCTAssertTrue(store.points.contains {
                $0.cloudPayloadVersion == recorder.lastManualCapturePoint?.cloudPayloadVersion
            })
        }
    }

    @MainActor
    func testRecorderClearedHistoryCannotResurrectBufferedDeadlineCandidate() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.05)
            }
            await Task.yield()
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(store.removeAll())
            let result = await request.value
            XCTAssertFalse(result)
            XCTAssertNil(recorder.lastManualCapturePoint)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testRecorderAccuracyRevocationCannotBackDeadlineFallback() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            manager.suppliedAccuracy = .reducedAccuracy
            recorder.locationManagerDidChangeAuthorization(manager)
            let result = await request.value
            XCTAssertFalse(result)
        }
    }

    @MainActor
    func testRecorderPaidAccessLossCannotCompleteAutomaticFallback() async throws {
        var hasFullAccess = true
        try await withIsolatedRecorder(hasFullAccess: { hasFullAccess }, automaticGPXEnabled: { true }) { recorder, manager, _, clock in
            let request = Task { @MainActor in
                await recorder.requestAutomaticGPXLocationAndWait(in: .foreground, timeout: 0.2)
            }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            hasFullAccess = false
            recorder.reconcilePurchaseAccess(hasFullAccess: false)
            let result = await request.value
            XCTAssertFalse(result)
        }
    }

    @MainActor
    func testRecorderWaitingForAuthorizationRemainsCancellable() async throws {
        try await withIsolatedRecorder(authorization: .notDetermined) { recorder, manager, store, _ in
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.01)
            }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(30))
            request.cancel()
            let result = await request.value
            XCTAssertFalse(result)
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertEqual(manager.starts, 0)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testRecorderLateWaiterDoesNotReuseOldBestOrExtendSharedDeadline() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let first = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            clock.date = start.addingTimeInterval(8.5)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(11)
            let second = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait()
            }
            await Task.yield()
            clock.date = start.addingTimeInterval(13)
            recorder.locationManager(manager, didUpdateLocations: [CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 10,
                timestamp: clock.date
            )])
            let firstResult = await first.value
            let secondResult = await second.value
            XCTAssertTrue(firstResult)
            XCTAssertFalse(secondResult)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600])
        }
    }

    @MainActor
    func testRecorderExpiredContinuousSessionStopsBeforeSavingLateLocation() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 1)
            clock.date = start.addingTimeInterval(2)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testRecorderManualRequestKeepsFreshFixWhenBorrowedContinuousSessionExpires() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 1)
            clock.date = start.addingTimeInterval(0.9)
            let request = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            clock.date = start.addingTimeInterval(1.05)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let succeeded = await request.value
            XCTAssertTrue(succeeded, "Expiring the continuous owner must not discard the manual owner's fresh fix.")
            XCTAssertNil(recorder.timedRecordingEndsAt)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points.first?.source, .refinedGPS)
            XCTAssertFalse(manager.isUpdating)
        }
    }

    @MainActor
    func testRecorderNewManualRequestAfterExpiredCaptureGetsFreshWindow() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let expired = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            clock.date = start.addingTimeInterval(13)
            let fresh = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 0.2)
            }
            await Task.yield()
            XCTAssertTrue(manager.isUpdating, "A new user action after a suspended deadline needs its own capture window.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let expiredResult = await expired.value
            let freshResult = await fresh.value
            XCTAssertFalse(expiredResult)
            XCTAssertTrue(freshResult)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertGreaterThanOrEqual(store.points.first?.timestamp ?? .distantPast, start.addingTimeInterval(13))
        }
    }

    @MainActor
    func testRecorderStoppingPendingContinuousRecordingPreventsAuthorizationRestart() async throws {
        try await withIsolatedRecorder(authorization: .notDetermined) { recorder, manager, store, _ in
            recorder.startTimedRecording(for: 60)
            XCTAssertEqual(manager.authorizationRequests, 1)
            recorder.stopTimedRecording()
            manager.suppliedAuthorization = .authorizedWhenInUse
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertNil(recorder.timedRecordingEndsAt, "Stopping must cancel the recording intent even before permission resolves.")
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(manager.starts, 0)
            XCTAssertTrue(store.points.isEmpty)
        }
    }

    @MainActor
    func testAccuracyResetRearmsOnlyFutureObservationsWithoutStartingGPS() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            clock.date = start.addingTimeInterval(1)
            let oldPoint = point(at: clock.date, accuracy: 600)
            recorder.observeLocationAccuracy(oldPoint, isPersisted: false)
            let oldGeneration = recorder.approximateLocationNoticeGeneration
            let oldResetGeneration = recorder.approximateLocationNoticeResetGeneration
            XCTAssertEqual(recorder.approximateLocationNotice?.id, oldPoint.id)
            recorder.acknowledgeApproximateLocationNotice(for: oldPoint, generation: oldGeneration)
            let starts = manager.starts
            recorder.resetApproximateLocationNotice()
            XCTAssertNotEqual(recorder.approximateLocationNoticeGeneration, oldGeneration)
            XCTAssertNotEqual(recorder.approximateLocationNoticeResetGeneration, oldResetGeneration)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertEqual(manager.starts, starts)
            XCTAssertTrue(store.points.isEmpty)
            recorder.observeLocationAccuracy(oldPoint, isPersisted: false)
            XCTAssertNil(recorder.approximateLocationNotice, "Reset must not replay the old observation.")
            clock.date = start.addingTimeInterval(2)
            let newPoint = point(at: clock.date, accuracy: 700)
            recorder.observeLocationAccuracy(newPoint, isPersisted: false)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, newPoint.id)
            recorder.acknowledgeApproximateLocationNotice(for: oldPoint, generation: oldGeneration)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, newPoint.id,
                           "Dismissing a pre-reset snapshot cannot consume the rearmed notice.")
            recorder.acknowledgeApproximateLocationNotice(
                for: newPoint, generation: recorder.approximateLocationNoticeGeneration
            )
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testDeduplicatedAccuracyNoticeDoesNotClaimANewSavedPoint() async throws {
        try await withIsolatedRecorder { recorder, _, store, clock in
            clock.date = start.addingTimeInterval(1)
            let observation = point(at: clock.date, accuracy: 400)
            recorder.observeLocationAccuracy(observation, isPersisted: false)
            XCTAssertEqual(recorder.approximateLocationNotice?.id, observation.id)
            XCTAssertFalse(recorder.approximateLocationNoticeIsSaved)
            XCTAssertTrue(store.points.isEmpty)
            recorder.acknowledgeApproximateLocationNotice()
            clock.date = start.addingTimeInterval(2)
            recorder.observeLocationAccuracy(point(at: clock.date, accuracy: 450), isPersisted: false)
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testAccuracyReminderDebouncesBoundaryOscillationAndRearmsAfterStableRecovery() async throws {
        try await withIsolatedRecorder { recorder, _, _, clock in
            @MainActor func observe(_ second: TimeInterval, _ accuracy: Double) {
                clock.date = start.addingTimeInterval(second)
                recorder.observeLocationAccuracy(point(at: clock.date, accuracy: accuracy), isPersisted: false)
            }
            observe(1, 400)
            let resetGeneration = recorder.approximateLocationNoticeResetGeneration
            recorder.acknowledgeApproximateLocationNotice()
            observe(2, 149)
            observe(3, 151)
            XCTAssertNil(recorder.approximateLocationNotice,
                         "A single marginal precise sample cannot rearm an otherwise poor episode.")
            observe(4, 149)
            observe(7, 149)
            observe(8, 400)
            XCTAssertNotNil(recorder.approximateLocationNotice)
            recorder.acknowledgeApproximateLocationNotice()
            observe(9, 8)
            observe(10, 400)
            XCTAssertNotNil(recorder.approximateLocationNotice,
                            "A strong real precise fix can establish recovery without another marginal sample.")
            XCTAssertEqual(recorder.approximateLocationNoticeResetGeneration, resetGeneration,
                           "Recovery must not invalidate a manual result snapshot; only an explicit reset does.")
        }
    }

    @MainActor
    func testSyntheticStationaryPrecisionDoesNotRearmAccuracyReminder() async throws {
        try await withIsolatedRecorder { recorder, _, _, clock in
            clock.date = start.addingTimeInterval(1)
            recorder.observeLocationAccuracy(point(at: clock.date, accuracy: 400), isPersisted: false)
            recorder.acknowledgeApproximateLocationNotice()
            clock.date = start.addingTimeInterval(2)
            recorder.observeLocationAccuracy(LocationPoint(
                timestamp: clock.date, latitude: 51.5074, longitude: -0.1278,
                horizontalAccuracy: 8, source: .stationaryInterval
            ), isPersisted: true)
            clock.date = start.addingTimeInterval(3)
            recorder.observeLocationAccuracy(point(at: clock.date, accuracy: 500), isPersisted: false)
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testAccuracyAcknowledgementSurvivesRecorderRelaunchOnSameDevice() async throws {
        var preparedDefaults: UserDefaults?
        try await withIsolatedRecorder(configureDefaults: { preparedDefaults = $0 }) { recorder, _, store, clock in
            clock.date = start.addingTimeInterval(1)
            recorder.observeLocationAccuracy(point(at: clock.date, accuracy: 400), isPersisted: false)
            recorder.acknowledgeApproximateLocationNotice()
            let generation = recorder.approximateLocationNoticeGeneration
            let restored = LocationRecorder(
                testing: RecorderManager(), store: store, defaults: try XCTUnwrap(preparedDefaults),
                now: { clock.date }
            )
            XCTAssertEqual(restored.approximateLocationNoticeGeneration, generation)
            clock.date = start.addingTimeInterval(2)
            restored.observeLocationAccuracy(point(at: clock.date, accuracy: 600), isPersisted: false)
            XCTAssertNil(restored.approximateLocationNotice,
                         "Relaunch must not repeat the same uninterrupted approximate episode.")
            clock.date = start.addingTimeInterval(3)
            restored.observeLocationAccuracy(point(at: clock.date, accuracy: 8), isPersisted: false)
            clock.date = start.addingTimeInterval(4)
            restored.observeLocationAccuracy(point(at: clock.date, accuracy: 600), isPersisted: false)
            XCTAssertNotNil(restored.approximateLocationNotice)
        }
    }

    @MainActor
    func testManualCaptureStagesBufferBeforePersistingAndAdvanceWithoutNewCallback() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let observedAt = clock.date
            XCTAssertTrue(store.points.isEmpty)
            clock.date = start.addingTimeInterval(4.01)
            recorder.advanceStagedCaptureForTesting()
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [120])
            XCTAssertEqual(recorder.lastManualCapturePoint?.timestamp, observedAt)
            XCTAssertNil(recorder.approximateLocationNotice)
        }
    }

    @MainActor
    func testManualCaptureAcceptsFiveHundredMeterStageOnlyAfterEightSeconds() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
            await Task.yield()
            clock.date = start.addingTimeInterval(4.1)
            deliver(accuracy: 400, to: recorder, manager: manager, clock: clock)
            let observedAt = clock.date
            XCTAssertTrue(store.points.isEmpty)
            clock.date = start.addingTimeInterval(8.01)
            recorder.advanceStagedCaptureForTesting()
            let succeeded = await request.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [400])
            XCTAssertEqual(recorder.lastManualCapturePoint?.timestamp, observedAt)
        }
    }

    @MainActor
    func testManualDeadlineAdmitsOneKilometerButRejectsBeyondIt() async throws {
        for accuracy in [1_000.0, 1_001] {
            try await withIsolatedRecorder { recorder, manager, store, clock in
                let request = Task { @MainActor in await recorder.requestManualGPXLocationAndWait() }
                await Task.yield()
                clock.date = start.addingTimeInterval(9)
                deliver(accuracy: accuracy, to: recorder, manager: manager, clock: clock)
                XCTAssertTrue(store.points.isEmpty)
                clock.date = start.addingTimeInterval(12)
                recorder.advanceStagedCaptureForTesting(atDeadline: true)
                let succeeded = await request.value
                XCTAssertEqual(succeeded, accuracy <= 1_000)
                XCTAssertEqual(store.points.count, accuracy <= 1_000 ? 1 : 0)
                XCTAssertEqual(recorder.lastManualCapturePoint?.horizontalAccuracy, accuracy <= 1_000 ? accuracy : nil)
                if accuracy > 1_000 { XCTAssertNotNil(recorder.lastError) }
            }
        }
    }

    @MainActor
    func testManualDeadlinePrefersNewestObservationWhenAccuracyIsEqual() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            let request = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
            await Task.yield()
            clock.date = start.addingTimeInterval(9)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(10)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            let latestAt = clock.date
            clock.date = start.addingTimeInterval(12)
            recorder.advanceStagedCaptureForTesting(atDeadline: true)
            let result = await request.value
            XCTAssertTrue(result.succeeded)
            XCTAssertEqual(result.point?.horizontalAccuracy, 600)
            XCTAssertEqual(result.point?.timestamp, latestAt)
            XCTAssertTrue(store.points.contains { $0.cloudPayloadVersion == result.point?.cloudPayloadVersion })
        }
    }

    @MainActor
    func testShortWaiterDeadlineCannotRelaxAnotherWaitersStages() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            let short = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait(timeout: 0.05) }
            await Task.yield()
            var longResult: ManualGPXCaptureResult?
            let long = Task { @MainActor in
                let result = await recorder.requestManualGPXCaptureAndWait()
                longResult = result
                return result
            }
            await Task.yield()
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock)
            let shortResult = await short.value
            XCTAssertTrue(shortResult.succeeded)
            XCTAssertEqual(shortResult.point?.horizontalAccuracy, 600)
            XCTAssertNil(longResult, "One caller's short deadline cannot relax a different caller's accuracy stage.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            let completedLong = await long.value
            XCTAssertTrue(completedLong.succeeded)
            XCTAssertEqual(completedLong.point?.horizontalAccuracy, 8)
        }
    }

    @MainActor
    func testOverlappingManualCapturesReturnTheirOwnResultSnapshots() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            let first = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
            await Task.yield()
            clock.date = start.addingTimeInterval(1)
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let firstTimestamp = clock.date
            clock.date = start.addingTimeInterval(3.2)
            let second = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
            await Task.yield()
            clock.date = start.addingTimeInterval(4.1)
            recorder.advanceStagedCaptureForTesting()
            clock.date = start.addingTimeInterval(10)
            deliver(accuracy: 400, to: recorder, manager: manager, clock: clock)
            let secondTimestamp = clock.date
            clock.date = start.addingTimeInterval(11.3)
            recorder.advanceStagedCaptureForTesting()
            let firstResult = await first.value
            let secondResult = await second.value
            XCTAssertTrue(firstResult.succeeded)
            XCTAssertTrue(secondResult.succeeded)
            XCTAssertEqual(firstResult.point?.horizontalAccuracy, 120)
            XCTAssertEqual(firstResult.point?.timestamp, firstTimestamp)
            XCTAssertEqual(secondResult.point?.horizontalAccuracy, 400)
            XCTAssertEqual(secondResult.point?.timestamp, secondTimestamp)
            XCTAssertNil(firstResult.error)
            XCTAssertNil(secondResult.error)
        }
    }

    @MainActor
    func testCancelledManualOwnerLeavesContinuousCandidateEligibleAtItsStage() async throws {
        var publications: [(Bool, Bool)] = []
        try await withIsolatedRecorder(observeMutations: { _, _, export, sync in
            publications.append((export, sync))
        }) { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let request = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
            await Task.yield()
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            let observedAt = clock.date
            XCTAssertTrue(store.points.isEmpty)
            request.cancel()
            let result = await request.value
            XCTAssertFalse(result.succeeded)
            XCTAssertTrue(manager.isUpdating)
            clock.date = start.addingTimeInterval(4.1)
            recorder.advanceStagedCaptureForTesting()
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [120])
            XCTAssertEqual(store.points.first?.timestamp, observedAt)
            XCTAssertEqual(publications.count, 1)
            XCTAssertTrue(publications.allSatisfy { $0.0 && $0.1 })
        }
    }

    @MainActor
    func testContinuousOverLimitFailureWarnsWithoutSavingOrRestartingGPS() async throws {
        try await withIsolatedRecorder { recorder, manager, store, clock in
            recorder.startTimedRecording(for: 60)
            let starts = manager.starts
            deliver(accuracy: 1_200, to: recorder, manager: manager, clock: clock)
            clock.date = start.addingTimeInterval(9)
            deliver(accuracy: 1_200, to: recorder, manager: manager, clock: clock)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertNil(recorder.approximateLocationNotice)
            clock.date = start.addingTimeInterval(12.01)
            recorder.advanceStagedCaptureForTesting(atDeadline: true)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertNotNil(recorder.lastError)
            XCTAssertEqual(recorder.approximateLocationNotice?.horizontalAccuracy, 1_200)
            XCTAssertFalse(recorder.approximateLocationNoticeIsSaved)
            XCTAssertEqual(manager.starts, starts)
        }
    }

    @MainActor
    func testDelayedPassiveHistorySurvivesFreshPreciseCompletionWithoutBecomingCurrent() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways, configureDefaults: { defaults in
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(self.start.addingTimeInterval(-1_000), forKey: "locationRecordingEnabledAt")
        }) { recorder, manager, store, clock in
            clock.date = start.addingTimeInterval(10)
            let request = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
            await Task.yield()
            let historyAt = start.addingTimeInterval(-100)
            let currentAt = clock.date
            XCTAssertTrue(manager.emitStandard([
                CLLocation(coordinate: .init(latitude: 51.50, longitude: -0.12), altitude: 0,
                           horizontalAccuracy: 600, verticalAccuracy: 10, timestamp: historyAt),
                CLLocation(coordinate: .init(latitude: 51.51, longitude: -0.13), altitude: 0,
                           horizontalAccuracy: 1_200, verticalAccuracy: 10,
                           timestamp: start.addingTimeInterval(-90)),
                CLLocation(coordinate: .init(latitude: 51.52, longitude: -0.14), altitude: 0,
                           horizontalAccuracy: 8, verticalAccuracy: 10, timestamp: currentAt)
            ]))
            let result = await request.value
            XCTAssertTrue(result.succeeded)
            XCTAssertEqual(result.point?.timestamp, currentAt)
            XCTAssertEqual(result.point?.horizontalAccuracy, 8)
            XCTAssertTrue(store.points.contains { $0.timestamp == historyAt && $0.horizontalAccuracy == 600 })
            XCTAssertFalse(store.points.contains { $0.horizontalAccuracy > 1_000 })
            XCTAssertNil(recorder.approximateLocationNotice)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testOverOneKilometerPassiveAndVisitEventsOnlyTriggerRefinement() async throws {
        try await withIsolatedRecorder(authorization: .authorizedAlways) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            deliver(accuracy: 1_200, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertTrue(manager.isUpdating)
            let starts = manager.starts
            clock.date = start.addingTimeInterval(1)
            let visit = RecorderVisit()
            visit.suppliedArrivalDate = clock.date
            visit.suppliedHorizontalAccuracy = 3_000
            recorder.locationManager(manager, didVisit: visit)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertEqual(manager.starts, starts, "An active bounded refinement is not restarted by another coarse wake.")
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [8])
            recorder.setRecordingEnabled(false)
        }
    }

    func testSyntheticStationaryPointCannotCompleteRealObservationCapture() {
        let synthetic = LocationPoint(
            timestamp: start, latitude: 51.5074, longitude: -0.1278,
            horizontalAccuracy: 8, source: .stationaryInterval
        )
        XCTAssertFalse(LocationUpdateBatch.persistedOneShotSucceeded(
            persistedPoints: [synthetic], requestedAt: start, responseAt: start
        ))
        XCTAssertFalse(LocationUpdateBatch.persistedPreciseOneShotSucceeded(
            persistedPoints: [synthetic], requestedAt: start, responseAt: start
        ))
    }

    @MainActor
    func testPassiveSignificantChangePersistsImmediatelyAndReplacesInPlaceOnRefinement() async throws {
        var startedBackgroundTasks = 0
        var endedBackgroundTasks: [UIBackgroundTaskIdentifier] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            beginBackgroundTask: { _ in
                startedBackgroundTasks += 1
                return UIBackgroundTaskIdentifier(rawValue: startedBackgroundTasks)
            },
            endBackgroundTask: { endedBackgroundTasks.append($0) }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            let coarse = CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 10, horizontalAccuracy: 600, verticalAccuracy: 10,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([coarse]))
            XCTAssertEqual(store.points.count, 1)
            let coarsePoint = try XCTUnwrap(store.points.first)
            XCTAssertEqual(coarsePoint.horizontalAccuracy, 600)
            XCTAssertEqual(coarsePoint.source, .significantChange)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(startedBackgroundTasks, 1)
            XCTAssertTrue(endedBackgroundTasks.isEmpty)

            // Refined GPS fix arrives 200 m away (within the 600 m cell uncertainty)
            // and replaces the coarse record in-place while preserving its UUID.
            clock.date = start.addingTimeInterval(2)
            let refined = CLLocation(
                coordinate: .init(latitude: 51.5092, longitude: -0.1278),
                altitude: 15, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([refined]))
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points.first?.id, coarsePoint.id)
            XCTAssertEqual(store.points.first?.horizontalAccuracy, 8)
            XCTAssertEqual(store.points.first?.source, .refinedGPS)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(endedBackgroundTasks, [UIBackgroundTaskIdentifier(rawValue: 1)])
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testPassiveRefinementBackgroundTaskExpirationPreservesSavedCoarsePointAndSurfacesNotice() async throws {
        var expirationHandler: (@Sendable () -> Void)?
        var endedBackgroundTasks: [UIBackgroundTaskIdentifier] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            beginBackgroundTask: { handler in
                expirationHandler = handler
                return UIBackgroundTaskIdentifier(rawValue: 7)
            },
            endBackgroundTask: { endedBackgroundTasks.append($0) }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            deliver(accuracy: 600, to: recorder, manager: manager, clock: clock, usesPassiveMonitor: true)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600])
            XCTAssertTrue(manager.isUpdating)
            XCTAssertNil(recorder.approximateLocationNotice)

            clock.date = start.addingTimeInterval(10)
            expirationHandler?()
            await Task.yield()
            await Task.yield()

            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [600])
            XCTAssertEqual(recorder.approximateLocationNotice?.horizontalAccuracy, 600)
            XCTAssertTrue(recorder.approximateLocationNoticeIsSaved)
            XCTAssertEqual(endedBackgroundTasks, [UIBackgroundTaskIdentifier(rawValue: 7)])
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testInitialLowPowerOptInCapturesStartingAnchorImmediatelyAndSurfacesWhenInUseGuidance() async throws {
        try await withIsolatedRecorder(authorization: .authorizedWhenInUse) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            recorder.requestInitialLowPowerLocationIfNeeded()
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertNotNil(recorder.lowPowerAlwaysAuthorizationGuidance)

            manager.suppliedAuthorization = .authorizedAlways
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertTrue(recorder.isRecording)
            XCTAssertNil(recorder.lowPowerAlwaysAuthorizationGuidance)
            XCTAssertTrue(manager.isUpdating, "Upgrading to Always must trigger the pending initial anchor capture.")
            deliver(accuracy: 12, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.map(\.horizontalAccuracy), [12])
            XCTAssertFalse(manager.isUpdating, "After capturing the initial anchor, standard GPS stops and passive monitors remain.")
            XCTAssertTrue(manager.monitorsSignificantChanges)
            XCTAssertTrue(manager.monitorsVisits)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testStationaryIndoorStagedFixesAtZeroSecondsSucceedWithoutRepeatedCallbacks() async throws {
        let cases: [(offset: TimeInterval, accuracy: Double, advanceTo: TimeInterval, atDeadline: Bool)] = [
            (-1.5, 120, 4.01, false),
            (0.5, 400, 8.01, false),
            (0.5, 600, 12.0, true)
        ]
        for testCase in cases {
            try await withIsolatedRecorder { recorder, manager, store, clock in
                let request = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait() }
                await Task.yield()
                let observedAt = start.addingTimeInterval(testCase.offset)
                clock.date = max(start, observedAt)
                XCTAssertTrue(manager.emitStandard([CLLocation(
                    coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                    altitude: 10, horizontalAccuracy: testCase.accuracy, verticalAccuracy: 5,
                    timestamp: observedAt
                )]))
                XCTAssertTrue(store.points.isEmpty)

                clock.date = start.addingTimeInterval(testCase.advanceTo)
                recorder.advanceStagedCaptureForTesting(atDeadline: testCase.atDeadline)
                let result = await request.value
                XCTAssertTrue(result.succeeded,
                              "A stationary \(testCase.accuracy) m fix observed at \(testCase.offset) s must succeed when its stage opens at \(testCase.advanceTo) s.")
                XCTAssertEqual(result.point?.horizontalAccuracy, testCase.accuracy)
                XCTAssertEqual(result.point?.timestamp, observedAt)
                XCTAssertEqual(store.points.map(\.horizontalAccuracy), [testCase.accuracy])
                XCTAssertNil(result.error)
            }
        }
    }

    @MainActor
    func testLiveMinorForwardClockSkewIsAcceptedWhileLargeFutureTimestampIsRejected() async throws {
        try await withIsolatedRecorder { recorder, manager, store, _ in
            let request = Task { @MainActor in await recorder.requestManualGPXCaptureAndWait(timeout: 1) }
            await Task.yield()
            let skewedTimestamp = start.addingTimeInterval(0.25)
            XCTAssertTrue(manager.emitStandard([CLLocation(
                coordinate: .init(latitude: 51.5074, longitude: -0.1278),
                altitude: 10, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: skewedTimestamp
            )]))
            let result = await request.value
            XCTAssertTrue(result.succeeded)
            XCTAssertEqual(result.point?.timestamp, skewedTimestamp)
            XCTAssertEqual(store.points.count, 1)
        }
    }

    @MainActor
    func testContinuousAccuracyWindowRestoresDistanceFilterOnRecovery() async throws {
        try await withIsolatedRecorder { recorder, manager, _, clock in
            recorder.startTimedRecording(for: 120)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, 20)

            clock.date = start.addingTimeInterval(2)
            deliver(accuracy: 120, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)

            clock.date = start.addingTimeInterval(3)
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(manager.distanceFilter, 20,
                           "Recovering <=50 m precision must restore the 20 m continuous distance filter.")
        }
    }

    @MainActor
    func testLowPowerDynamicDepartureGeofenceTracksMovementAndReCentersOnExit() async throws {
        var startedBackgroundTasks = 0
        var endedBackgroundTasks: [UIBackgroundTaskIdentifier] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            beginBackgroundTask: { _ in
                startedBackgroundTasks += 1
                return UIBackgroundTaskIdentifier(rawValue: startedBackgroundTasks)
            },
            endBackgroundTask: { endedBackgroundTasks.append($0) }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)
            XCTAssertTrue(manager.allowsBackgroundLocationUpdates,
                          "All-Day Low Power must keep background delivery enabled up front.")
            XCTAssertFalse(manager.showsBackgroundLocationIndicator)
            XCTAssertFalse(manager.isUpdating)

            // Persist initial anchor at Place A -> departure geofence arms around Place A.
            let placeA = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([placeA]))
            XCTAssertEqual(store.points.count, 1)
            let regionA = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionA.center.latitude, 45.7500, accuracy: 0.0001)
            XCTAssertEqual(regionA.center.longitude, 126.6300, accuracy: 0.0001)
            XCTAssertEqual(regionA.radius, 200, accuracy: 1)
            XCTAssertTrue(regionA.notifyOnExit)
            XCTAssertFalse(regionA.notifyOnEntry)

            // User moves ~400 m away and exits the departure geofence in background.
            clock.date = start.addingTimeInterval(600)
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertTrue(manager.isUpdating)
            XCTAssertEqual(startedBackgroundTasks, 1)

            // An indoor 120 m fix at t = 0.5 s persists IMMEDIATELY (not buffered 4 s in RAM)
            // and re-centers the departure geofence onto Place B right away.
            clock.date = start.addingTimeInterval(600.5)
            let placeBCoarse = CLLocation(
                coordinate: .init(latitude: 45.7536, longitude: 126.6300),
                altitude: 122, horizontalAccuracy: 120, verticalAccuracy: 10,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([placeBCoarse]))
            XCTAssertEqual(store.points.count, 2)
            let savedCoarseID = try XCTUnwrap(store.points.last?.id)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 120)
            XCTAssertTrue(manager.isUpdating, "Refinement stays open hoping for <=50 m precision.")
            let regionBCoarse = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionBCoarse.center.latitude, 45.7536, accuracy: 0.0001)

            // Crisp 8 m GPS fix arrives 2 s later and replaces the 120 m fix in place.
            clock.date = start.addingTimeInterval(602.5)
            let placeBPrecise = CLLocation(
                coordinate: .init(latitude: 45.7537, longitude: 126.6301),
                altitude: 125, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([placeBPrecise]))
            XCTAssertEqual(store.points.count, 2)
            XCTAssertEqual(store.points.last?.id, savedCoarseID)
            XCTAssertEqual(store.points.last?.horizontalAccuracy, 8)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertNil(recorder.approximateLocationNotice)
            XCTAssertEqual(endedBackgroundTasks, [UIBackgroundTaskIdentifier(rawValue: 1)])

            // Disabling All-Day Low Power removes the departure geofence cleanly.
            recorder.setRecordingEnabled(false)
            XCTAssertNil(manager.departureRegion)
            XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        }
    }

    @MainActor
    func testLowPowerRetroactiveVisitPersistsAfterLaterSLCAndDeduplicatesRedelivery() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { recorder, manager, store, clock in
            // SLC recorded at 08:31 at Place B.
            clock.date = start.addingTimeInterval(600)
            let slcPoint = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 35, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([slcPoint]))
            XCTAssertEqual(store.points.count, 1)
            let regionAtB = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionAtB.center.latitude, 45.7600, accuracy: 0.0001)
            XCTAssertEqual(regionAtB.center.longitude, 126.6400, accuracy: 0.0001)

            // 15 minutes later Apple confirms a retroactive visit arrival from 08:25 at Place A.
            clock.date = start.addingTimeInterval(1_500)
            let visit = RecorderVisit()
            visit.suppliedArrivalDate = start.addingTimeInterval(240)
            visit.suppliedCoordinate = .init(latitude: 45.7500, longitude: 126.6300)
            visit.suppliedHorizontalAccuracy = 25
            recorder.locationManager(manager, didVisit: visit)
            XCTAssertEqual(store.points.count, 2,
                           "A retroactive CLVisit arrival after mode opt-in must not be dropped by a newer SLC point.")
            XCTAssertEqual(store.points.first?.source, .visitArrival)
            XCTAssertEqual(store.points.first?.timestamp, visit.suppliedArrivalDate)
            let regionAfterRetroactiveVisit = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionAfterRetroactiveVisit.center.latitude, 45.7600, accuracy: 0.0001,
                           "A retroactive visit from an older place must never pull the departure geofence backward.")
            XCTAssertEqual(regionAfterRetroactiveVisit.center.longitude, 126.6400, accuracy: 0.0001)

            // Redelivering the same visit is deduplicated without starting refinement or moving the geofence.
            let startsBeforeRedelivery = manager.starts
            recorder.locationManager(manager, didVisit: visit)
            XCTAssertEqual(store.points.count, 2)
            XCTAssertEqual(manager.starts, startsBeforeRedelivery)
            let regionAfterRedelivery = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionAfterRedelivery.center.latitude, 45.7600, accuracy: 0.0001)
            XCTAssertEqual(regionAfterRedelivery.center.longitude, 126.6400, accuracy: 0.0001)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testLowPowerInitialAnchorPendingSurvivesRestartAndDailyForegroundAnchorRunsOnce() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InitialAnchorRestart-\(identifier)", isDirectory: true)
        let suite = "InitialAnchorRestart.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let clock = RecorderClock(start)

        // First launch: user turns on All-Day Low Power while permission is still WhenInUse.
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedWhenInUse
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            recorder.setRecordingEnabled(true)
            recorder.requestInitialLowPowerLocationIfNeeded()
            XCTAssertTrue(defaults.bool(forKey: "locationRecordingInitialAnchorPending"))
            XCTAssertFalse(manager.isUpdating)
        }

        // Second launch after user switches to Always in System Settings (which restarts the app).
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            recorder.applicationDidBecomeActive()
            XCTAssertTrue(manager.isUpdating,
                          "Persisted initial-anchor intent must survive Settings permission restart.")
            XCTAssertTrue(defaults.bool(forKey: "locationRecordingInitialAnchorPending"),
                          "Initial-anchor pending flag must stay persisted until a real local fix commits.")

            // Simulate an indoor timeout with zero fixes: pending intent must survive and retry on next foreground.
            clock.date = start.addingTimeInterval(13)
            deliver(accuracy: 2_000, to: recorder, manager: manager, clock: clock)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertTrue(store.points.isEmpty)
            XCTAssertTrue(defaults.bool(forKey: "locationRecordingInitialAnchorPending"),
                          "A failed indoor initial attempt must keep initialAnchorPending set for retry.")

            // Walking outdoors 40 s later and activating foreground retries and clears pending only after save.
            clock.date = start.addingTimeInterval(40)
            recorder.applicationDidBecomeActive()
            XCTAssertTrue(manager.isUpdating)
            deliver(accuracy: 12, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertFalse(defaults.bool(forKey: "locationRecordingInitialAnchorPending"))
            XCTAssertFalse(manager.isUpdating)
            XCTAssertNotNil(manager.departureRegion)

            // Same-day foreground check does not re-trigger GPS when today already has an observed point.
            let startsToday = manager.starts
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsToday)

            // Next day foreground check captures a fresh anchor automatically
            // and closes the intervening 23 hourly stationary intervals.
            clock.date = start.addingTimeInterval(24 * 3_600 + 40)
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsToday + 1)
            deliver(accuracy: 10, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 2)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 23)
            XCTAssertEqual(store.points.count, 25)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testUnresolvedLaunchDoesNotTearDownPersistedMonitorsAndBuffersRegionExit() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            reconcilesPurchaseAccess: false,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { recorder, manager, store, clock in
            let existingRegion = CLCircularRegion(
                center: .init(latitude: 45.75, longitude: 126.63),
                radius: 200,
                identifier: LowPowerDepartureRegionPolicy.regionIdentifier
            )
            manager.startMonitoring(for: existingRegion)
            recorder.prepareForLocationRelaunch(now: clock.date)
            XCTAssertTrue(manager.monitorsSignificantChanges)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNotNil(manager.departureRegion)

            // Foreground activation before StoreKit finishes must not wipe out Core Location monitors.
            recorder.applicationDidBecomeActive()
            XCTAssertTrue(manager.monitorsSignificantChanges)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNotNil(manager.departureRegion)

            // A departure exit arriving while purchase access is unresolved buffers and drains after reconciliation.
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertFalse(manager.isUpdating)
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            XCTAssertTrue(manager.isUpdating, "Buffered region exit must drain once purchase access resolves.")
            deliver(accuracy: 12, to: recorder, manager: manager, clock: clock)
            XCTAssertEqual(store.points.count, 1)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testManualPointAIsNeverOverwrittenBySubsequentAllDayLowPowerInitialCaptureAtB() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualNotOverwritten-\(identifier)", isDirectory: true)
        let suite = "ManualNotOverwritten.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let clock = RecorderClock(start)
        let pointAID: UUID
        let pointATime = start
        let pointBTimes: Date
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            // 1. All-Day Low Power is OFF. User triggers a manual GPX update at Place A (40 m).
            let manualTask = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 12)
            }
            await Task.yield()
            let placeA = CLLocation(
                coordinate: .init(latitude: 45.75000, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 40, verticalAccuracy: 5,
                timestamp: pointATime
            )
            XCTAssertTrue(manager.emitStandard([placeA]))
            let manualSucceeded = await manualTask.value
            XCTAssertTrue(manualSucceeded)
            XCTAssertEqual(store.points.count, 1)
            let savedA = try XCTUnwrap(store.points.first)
            pointAID = savedA.id

            // 2. 30 s later, user walks ~80 m to Place B and turns on All-Day Low Power.
            //    Initial capture receives a single 10 m fix at B.
            clock.date = start.addingTimeInterval(30)
            pointBTimes = clock.date
            recorder.setRecordingEnabled(true)
            recorder.requestInitialLowPowerLocationIfNeeded()
            XCTAssertTrue(manager.isUpdating)
            let placeB = CLLocation(
                coordinate: .init(latitude: 45.75072, longitude: 126.63000),
                altitude: 122, horizontalAccuracy: 10, verticalAccuracy: 5,
                timestamp: pointBTimes
            )
            XCTAssertTrue(manager.emitStandard([placeB]))

            XCTAssertEqual(store.points.count, 2,
                           "All-Day Low Power initial capture must append B and never overwrite manual point A.")
            XCTAssertEqual(store.points[0].id, pointAID)
            XCTAssertEqual(store.points[0].latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(store.points[0].timestamp, pointATime)
            XCTAssertEqual(store.points[0].horizontalAccuracy, 40)
            XCTAssertNotEqual(store.points[1].id, pointAID)
            XCTAssertEqual(store.points[1].latitude, 45.75072, accuracy: 0.00001)
            XCTAssertEqual(store.points[1].timestamp, pointBTimes)
            XCTAssertEqual(store.points[1].horizontalAccuracy, 10)
            recorder.setRecordingEnabled(false)
        }

        // Reopen SQLite from disk to prove both independent rows persisted durably.
        let reopened = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(reopened.points.count, 2)
        XCTAssertEqual(reopened.points[0].id, pointAID)
        XCTAssertEqual(reopened.points[0].latitude, 45.75000, accuracy: 0.00001)
        XCTAssertEqual(reopened.points[0].timestamp, pointATime)
        XCTAssertEqual(reopened.points[1].latitude, 45.75072, accuracy: 0.00001)
        XCTAssertEqual(reopened.points[1].timestamp, pointBTimes)
    }

    @MainActor
    func testManualPointAIsNeverOverwrittenByDirectVisitCallbackAtC() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualDirectVisit-\(identifier)", isDirectory: true)
        let suite = "ManualDirectVisit.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let clock = RecorderClock(start)
        let pointAID: UUID
        let pointATime = start
        let visitTime = start.addingTimeInterval(30)
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            // 1. User saves manual point A (40 m accuracy).
            let manualTask = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 12)
            }
            await Task.yield()
            let placeA = CLLocation(
                coordinate: .init(latitude: 45.75000, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 40, verticalAccuracy: 5,
                timestamp: pointATime
            )
            XCTAssertTrue(manager.emitStandard([placeA]))
            let manualSucceeded = await manualTask.value
            XCTAssertTrue(manualSucceeded)
            let savedA = try XCTUnwrap(store.points.first)
            pointAID = savedA.id

            // 2a. Enable All-Day Low Power and receive an overlapping more-accurate CLVisit
            //     (18 m accuracy, ~55 m away <= 40 + 18 m overlap, 30 s later) with NO intervening SLC B:
            //     manual point A must NEVER be replaced in place.
            clock.date = visitTime
            recorder.setRecordingEnabled(true)
            let overlappingVisit = RecorderVisit()
            overlappingVisit.suppliedCoordinate = .init(latitude: 45.75050, longitude: 126.63000)
            overlappingVisit.suppliedHorizontalAccuracy = 18
            overlappingVisit.suppliedArrivalDate = visitTime
            overlappingVisit.suppliedDepartureDate = .distantFuture
            recorder.locationManager(manager, didVisit: overlappingVisit)

            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points[0].id, pointAID,
                           "An overlapping direct CLVisit must never replace manual point A in place.")
            XCTAssertEqual(store.points[0].latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(store.points[0].timestamp, pointATime)
            XCTAssertEqual(store.points[0].horizontalAccuracy, 40)

            // 2b. Receive a distinct direct CLVisit C (~80 m away > 58 m combined uncertainty, 60 s later):
            //     it must append C as a second row while leaving manual point A completely untouched.
            let distinctVisitTime = start.addingTimeInterval(60)
            clock.date = distinctVisitTime
            let directVisit = RecorderVisit()
            directVisit.suppliedCoordinate = .init(latitude: 45.75072, longitude: 126.63000)
            directVisit.suppliedHorizontalAccuracy = 18
            directVisit.suppliedArrivalDate = distinctVisitTime
            directVisit.suppliedDepartureDate = .distantFuture
            recorder.locationManager(manager, didVisit: directVisit)

            XCTAssertEqual(store.points.count, 2,
                           "A distinct direct CLVisit callback must append C and never overwrite manual point A.")
            XCTAssertEqual(store.points[0].id, pointAID)
            XCTAssertEqual(store.points[0].latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(store.points[0].timestamp, pointATime)
            XCTAssertEqual(store.points[0].horizontalAccuracy, 40)
            XCTAssertNotEqual(store.points[1].id, pointAID)
            XCTAssertEqual(store.points[1].latitude, 45.75072, accuracy: 0.00001)
            XCTAssertEqual(store.points[1].timestamp, distinctVisitTime)
            XCTAssertEqual(store.points[1].source, .visitArrival)
            recorder.setRecordingEnabled(false)
        }

        let reopened = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(reopened.points.count, 2)
        XCTAssertEqual(reopened.points[0].id, pointAID)
        XCTAssertEqual(reopened.points[0].latitude, 45.75000, accuracy: 0.00001)
        XCTAssertEqual(reopened.points[0].timestamp, pointATime)
        XCTAssertEqual(reopened.points[1].latitude, 45.75072, accuracy: 0.00001)
    }

    @MainActor
    func testPassiveRefinementBatchRedeliveringCoarseSampleDoesNotDuplicateRow() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)

            // Coarse 300 m SLC arrives at t = 0 -> persists immediately and opens passive refinement.
            let coarseTime = clock.date
            let coarseA = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 300, verticalAccuracy: 10,
                timestamp: coarseTime
            )
            XCTAssertTrue(manager.emitActiveService([coarseA]))
            XCTAssertEqual(store.points.count, 1)
            let originalID = try XCTUnwrap(store.points.first?.id)
            XCTAssertTrue(manager.isUpdating)

            // 3 s later Core Location delivers a batch containing the redelivered coarse sample + refined fix.
            clock.date = start.addingTimeInterval(3)
            let refinedB = CLLocation(
                coordinate: .init(latitude: 45.7504, longitude: 126.6302),
                altitude: 121, horizontalAccuracy: 10, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([coarseA, refinedB]))

            XCTAssertEqual(store.points.count, 1,
                           "Redelivering the coarse sample inside the refinement batch must not create a duplicate row.")
            XCTAssertEqual(store.points.first?.id, originalID)
            XCTAssertEqual(store.points.first?.horizontalAccuracy, 10)
            XCTAssertEqual(store.points.first?.source, .refinedGPS)
            XCTAssertFalse(manager.isUpdating)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testDepartureRegionExitIgnoresStaleInRegionCachedLocationAndRetriesAfterMonitoringFailure() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)

            let placeA = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([placeA]))
            let regionA = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionA.radius, 200, accuracy: 1)

            // 10 min later, user exits the 200 m fence, but manager.location still holds a 40 s old
            // 10 m cached point located ~80 m from center (still INSIDE the exited region).
            clock.date = start.addingTimeInterval(600)
            manager.suppliedLocation = CLLocation(
                coordinate: .init(latitude: 45.75072, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 10, verticalAccuracy: 5,
                timestamp: clock.date.addingTimeInterval(-40)
            )
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertEqual(store.points.count, 1,
                           "A cached manager.location still inside the exited region must not be saved as post-exit.")
            XCTAssertTrue(manager.isUpdating,
                          "Exit must start bounded GPS capture when manager.location is still inside the exited fence.")

            // Post-exit GPS fix arrives 500 m north and re-centers the departure fence.
            clock.date = start.addingTimeInterval(602)
            let placeB = CLLocation(
                coordinate: .init(latitude: 45.7545, longitude: 126.6300),
                altitude: 121, horizontalAccuracy: 12, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([placeB]))
            XCTAssertEqual(store.points.count, 2)
            let regionB = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(regionB.center.latitude, 45.7545, accuracy: 0.0001)

            // If Core Location reports a transient monitoringDidFailFor error, the next sync retries registration.
            let startsBeforeFailure = manager.regionMonitoringStarts
            XCTAssertTrue(manager.emitDepartureRegionMonitoringFailure())
            recorder.syncLowPowerDepartureGeofenceIfNeeded()
            XCTAssertEqual(manager.regionMonitoringStarts, startsBeforeFailure + 1,
                           "A region monitoring failure must bypass hysteresis and re-register on the next sync.")
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testImportedGPXDoesNotHijackLocalGeofenceOrSuppressDailyForegroundAnchor() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { true }
        ) { recorder, manager, store, clock in
            // Seed both a foreign .importedGPX point AND a .refinedGPS point
            // from another iPhone / ShutterMap-exported GPX dated today.
            let importedShanghai = LocationPoint(
                timestamp: clock.date.addingTimeInterval(-600),
                latitude: 31.2300, longitude: 121.4700,
                horizontalAccuracy: 10, source: .importedGPX
            )
            let remoteDeviceRefined = LocationPoint(
                timestamp: clock.date.addingTimeInterval(-300),
                latitude: 31.2350, longitude: 121.4750,
                horizontalAccuracy: 8, source: .refinedGPS, needsUpload: false
            )
            XCTAssertTrue(store.append(importedShanghai))
            XCTAssertTrue(store.append(remoteDeviceRefined))

            recorder.setRecordingEnabled(true)
            XCTAssertNil(manager.departureRegion,
                         "Imported GPX or another device's synced .refinedGPS must never hijack this iPhone's departure geofence.")

            let startsBefore = manager.starts
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsBefore + 1,
                           "Another device's point or imported GPX dated today must not suppress this iPhone's real daily anchor.")
            XCTAssertTrue(manager.isUpdating)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testSceneColdLaunchWithoutLocationOptionPreservesMonitorsOnAuthCallbackAndBuffersEvent() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            reconcilesPurchaseAccess: false,
            configureDefaults: {
                $0.set(true, forKey: "locationRecordingEnabled")
                $0.set(self.start, forKey: "locationRecordingEnabledAt")
            }
        ) { recorder, manager, store, clock in
            let existingRegion = CLCircularRegion(
                center: .init(latitude: 45.75, longitude: 126.63),
                radius: 200,
                identifier: LowPowerDepartureRegionPolicy.regionIdentifier
            )
            manager.startMonitoringSignificantLocationChanges()
            manager.startMonitoringVisits()
            manager.startMonitoring(for: existingRegion)

            // Even BEFORE prepareForPassiveLaunchBufferingIfUnresolved, an authorization callback while
            // purchaseAccess is .unresolved must NOT tear down persisted All-Day Low Power monitors.
            recorder.locationManagerDidChangeAuthorization(manager)
            XCTAssertTrue(manager.monitorsSignificantChanges)
            XCTAssertTrue(manager.monitorsVisits)
            XCTAssertNotNil(manager.departureRegion)

            // Scene launch with nil launchOptions prepares passive event buffering while unresolved.
            recorder.prepareForPassiveLaunchBufferingIfUnresolved(restartsServices: false, now: clock.date)
            clock.date = start.addingTimeInterval(60)
            let slc = CLLocation(
                coordinate: .init(latitude: 45.7550, longitude: 126.6350),
                altitude: 120, horizontalAccuracy: 25, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([slc]))
            XCTAssertTrue(store.points.isEmpty, "Unresolved entitlement must buffer without persisting.")

            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            XCTAssertEqual(store.points.count, 1, "Buffered event must drain and persist once entitlement resolves.")
            XCTAssertEqual(store.points.first?.latitude ?? 0, 45.7550, accuracy: 0.0001)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testColdLaunchObservationBeforeDeferredLocalLoadAndCloudBindBackfillsStationaryIntervals() async throws {
        let yesterdayAnchorTime = start
        let morningSLCTime = start.addingTimeInterval(9 * 3_600 + 12 * 60) // +9h12m -> 9 hourly stationary points

        // Part A: localOnly deferred SQLite load racing a cold-launch SLC callback.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("DeferredBackfill-\(identifier)", isDirectory: true)
            let suite = "DeferredBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            do {
                let seedStore = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertTrue(seedStore.append(LocationPoint(
                    timestamp: yesterdayAnchorTime,
                    latitude: 45.7500, longitude: 126.6300,
                    horizontalAccuracy: 15, source: .refinedGPS
                )))
            }

            let clock = RecorderClock(morningSLCTime)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let store = TrackStore(
                storageDirectory: directory, defaults: defaults, deferInitialLocalLoad: true
            )
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { clock.date }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            // Cold-launch SLC arrives BEFORE deferred local SQLite load completes.
            XCTAssertTrue(store.isLoadingHistory)
            let morningSLC = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 20, verticalAccuracy: 5,
                timestamp: morningSLCTime
            )
            XCTAssertTrue(manager.emitActiveService([morningSLC]))
            XCTAssertEqual(store.points.count, 1)

            // Deferred load finishes, merges both real points, and backfills all 9 missed hourly intervals.
            await store.awaitInitialLocalLoadIfNeeded()
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 2)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 9,
                           "Finishing deferred local load must backfill missed stationary intervals before the cold-launch fix.")
            XCTAssertEqual(store.points.count, 11)
            recorder.setRecordingEnabled(false)
        }

        // Part B: localAndICloud unbound staging racing a cold-launch SLC before account bind.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CloudBindBackfill-\(identifier)", isDirectory: true)
            let suite = "CloudBindBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.App",
                userRecordName: "backfill-account",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            do {
                let seedStore = TrackStore(storageDirectory: directory, defaults: defaults)
                _ = try seedStore.bind(toCloudAccountScope: accountScope)
                XCTAssertTrue(seedStore.append(LocationPoint(
                    timestamp: yesterdayAnchorTime,
                    latitude: 45.7500, longitude: 126.6300,
                    horizontalAccuracy: 15, source: .refinedGPS
                )))
            }

            let clock = RecorderClock(morningSLCTime)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            XCTAssertNil(store.activeCloudAccountScope)
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { clock.date }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            let morningSLC = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 20, verticalAccuracy: 5,
                timestamp: morningSLCTime
            )
            XCTAssertTrue(manager.emitActiveService([morningSLC]))
            XCTAssertEqual(store.points.count, 1)

            // Binding the verified account merges staged morning SLC with yesterday's anchor and backfills 9 intervals.
            _ = try store.bind(toCloudAccountScope: accountScope)
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 2)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 9,
                           "Binding the iCloud account replica must backfill missed stationary intervals before the staged fix.")
            XCTAssertEqual(store.points.count, 11)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testLowPowerBackgroundRefreshGuidanceDistinguishesLowPowerModeFromDisabledRefresh() async throws {
        var backgroundStatus = UIBackgroundRefreshStatus.denied
        var lowPowerMode = false
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            backgroundRefreshStatus: { backgroundStatus },
            isLowPowerModeEnabled: { lowPowerMode }
        ) { recorder, _, _, _ in
            let expectedDisabledMessage = L10n.text("后台 App 刷新已关闭或受限：App 被系统回收后可能无法在后台自动唤醒记录，建议在系统设置中开启后台 App 刷新。")
            let expectedLowPowerMessage = L10n.text("已开启低电量模式：系统可能会延迟或暂停后台刷新与静止定时补记，待退出低电量模式或打开 App 后会尝试补记符合条件的静止时点。")

            recorder.setRecordingEnabled(true)
            let disabledMessage = try XCTUnwrap(recorder.lowPowerBackgroundRefreshGuidance)
            XCTAssertEqual(disabledMessage, expectedDisabledMessage)

            lowPowerMode = true
            recorder.applicationDidBecomeActive()
            let lowPowerMessage = try XCTUnwrap(recorder.lowPowerBackgroundRefreshGuidance)
            XCTAssertEqual(lowPowerMessage, expectedLowPowerMessage)
            XCTAssertNotEqual(disabledMessage, lowPowerMessage)

            lowPowerMode = false
            backgroundStatus = .available
            recorder.applicationDidBecomeActive()
            XCTAssertNil(recorder.lowPowerBackgroundRefreshGuidance)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testManualPointAIsNeverOverwrittenBySubsequentOrdinarySLCOrVisit() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualNotOverwrittenBySLCVisit-\(identifier)", isDirectory: true)
        let suite = "ManualNotOverwrittenBySLCVisit.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let clock = RecorderClock(start)
        let manualAID: UUID
        let slcBID: UUID
        let visitCID: UUID
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            recorder.setRecordingEnabled(true)

            // 1. User saves a manual 12 m point at Place A.
            let manualTask = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 12)
            }
            await Task.yield()
            let placeA = CLLocation(
                coordinate: .init(latitude: 45.75000, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 12, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([placeA]))
            let manualSucceeded = await manualTask.value
            XCTAssertTrue(manualSucceeded)
            XCTAssertEqual(store.points.count, 1)
            manualAID = try XCTUnwrap(store.points.first?.id)

            // 2. 15 s later, an ordinary SLC arrives at the exact same spot (5 m away, 5 m accuracy).
            //    It must NEVER overwrite manual point A.
            clock.date = start.addingTimeInterval(15)
            let sameSpotSLC = CLLocation(
                coordinate: .init(latitude: 45.75004, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 5, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([sameSpotSLC]))
            XCTAssertEqual(store.points.count, 1)
            XCTAssertEqual(store.points[0].id, manualAID)
            XCTAssertEqual(store.points[0].source, .refinedGPS)
            XCTAssertEqual(store.points[0].latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(store.points[0].timestamp, start)

            // 3. 30 s after manual A, an ordinary SLC arrives 45 m away (5 m accuracy).
            //    Both A and B must remain distinct rows.
            clock.date = start.addingTimeInterval(30)
            let placeBSLC = CLLocation(
                coordinate: .init(latitude: 45.75041, longitude: 126.63000),
                altitude: 121, horizontalAccuracy: 5, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([placeBSLC]))
            XCTAssertEqual(store.points.count, 2,
                           "An ordinary SLC 45 m away must append B and never overwrite manual point A.")
            XCTAssertEqual(store.points[0].id, manualAID)
            XCTAssertEqual(store.points[0].source, .refinedGPS)
            XCTAssertEqual(store.points[0].latitude, 45.75000, accuracy: 0.00001)
            slcBID = store.points[1].id
            XCTAssertNotEqual(slcBID, manualAID)
            XCTAssertEqual(store.points[1].source, .significantChange)
            XCTAssertEqual(store.points[1].latitude, 45.75041, accuracy: 0.00001)

            // 4. 60 s after manual A, a CLVisit arrival lands 45 m south of A (5 m accuracy).
            //    Manual A and SLC B must both remain untouched and Visit C appends independently.
            clock.date = start.addingTimeInterval(60)
            let visitC = RecorderVisit()
            visitC.suppliedArrivalDate = clock.date
            visitC.suppliedCoordinate = .init(latitude: 45.74959, longitude: 126.63000)
            visitC.suppliedHorizontalAccuracy = 5
            recorder.locationManager(manager, didVisit: visitC)
            XCTAssertEqual(store.points.count, 3)
            visitCID = store.points[2].id
            XCTAssertEqual(store.points[0].id, manualAID)
            XCTAssertEqual(store.points[1].id, slcBID)
            XCTAssertEqual(store.points[2].source, .visitArrival)
            recorder.setRecordingEnabled(false)
        }

        let reopened = TrackStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(reopened.points.map(\.id), [manualAID, slcBID, visitCID])
        XCTAssertEqual(reopened.points[0].source, .refinedGPS)
        XCTAssertEqual(reopened.points[0].latitude, 45.75000, accuracy: 0.00001)
        XCTAssertEqual(reopened.points[0].timestamp, start)
        XCTAssertEqual(reopened.points[1].source, .significantChange)
        XCTAssertEqual(reopened.points[2].source, .visitArrival)
    }

    @MainActor
    func testDepartureRegionExitDoesNotSkipCaptureWhenCachedFixOnlyCommitsStationaryIntervals() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)

            // Record point B (500 m north of A) at t = 0.
            let placeB = CLLocation(
                coordinate: .init(latitude: 45.7545, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 12, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([placeB]))
            XCTAssertEqual(store.points.count, 1)

            // Simulate a late exit callback for an older 200 m region around A (500 m south of B).
            let oldRegionA = CLCircularRegion(
                center: .init(latitude: 45.7500, longitude: 126.6300),
                radius: 200,
                identifier: LowPowerDepartureRegionPolicy.regionIdentifier
            )
            manager.startMonitoring(for: oldRegionA)

            // 2 hours later, a stationary interval is due; manager.location is a fresh 10 m fix
            // at the exact same spot B (outside regionA, so it passes geometry, gets discarded by
            // nearby dedup, while committing overdue stationary intervals that bump changeRevision).
            clock.date = start.addingTimeInterval(2 * 3_600)
            manager.suppliedLocation = CLLocation(
                coordinate: .init(latitude: 45.75451, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 10, verticalAccuracy: 5,
                timestamp: clock.date.addingTimeInterval(-2)
            )
            let revisionBefore = store.changeRevision
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertGreaterThan(store.changeRevision, revisionBefore,
                                 "Overdue stationary intervals bumped changeRevision even though the observation itself was discarded.")
            XCTAssertTrue(manager.isUpdating,
                          "Exit must still start bounded GPS capture when only stationary intervals committed and no new post-exit observation persisted.")
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testStalePreciseCaptureBackgroundTaskExpirationCannotCancelNewerWindow() async throws {
        var nextTaskID = 0
        var expirationHandlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]
        var endedTaskIDs: [UIBackgroundTaskIdentifier] = []
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            beginBackgroundTask: { handler in
                nextTaskID += 1
                let id = UIBackgroundTaskIdentifier(rawValue: nextTaskID)
                expirationHandlers[id] = handler
                return id
            },
            endBackgroundTask: { endedTaskIDs.append($0) }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)

            // Window A starts on coarse SLC, acquires background task 1, then finishes cleanly.
            let coarseA = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 300, verticalAccuracy: 10,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([coarseA]))
            XCTAssertTrue(manager.isUpdating)
            let task1 = UIBackgroundTaskIdentifier(rawValue: 1)
            let handler1 = try XCTUnwrap(expirationHandlers[task1])

            clock.date = start.addingTimeInterval(2)
            let preciseA = CLLocation(
                coordinate: .init(latitude: 45.7501, longitude: 126.6301),
                altitude: 120, horizontalAccuracy: 10, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([preciseA]))
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(endedTaskIDs, [task1])

            // Window B starts later on region exit, acquires background task 2.
            clock.date = start.addingTimeInterval(600)
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertTrue(manager.isUpdating)
            let task2 = UIBackgroundTaskIdentifier(rawValue: 2)
            XCTAssertNotNil(expirationHandlers[task2])

            // Late expiration callback from already-ended Window A arrives on MainActor.
            handler1()
            await Task.yield()
            await Task.yield()

            XCTAssertTrue(manager.isUpdating,
                          "A late expiration callback from an already-ended background task must never cancel a newer refinement window.")
            XCTAssertEqual(endedTaskIDs, [task1],
                           "The newer refinement window's background task ID must remain active.")
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testStationaryBackfillSurvivesProcessKillBeforeDeferredLoadAndICloudOnlyFullSnapshot() async throws {
        let yesterdayAnchorTime = start
        let morningSLCTime = start.addingTimeInterval(9 * 3_600 + 12 * 60)

        // Part A: Process killed in .localOnly after morning SLC writes to SQLite, before deferred load finishes.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("KillBeforeLoadBackfill-\(identifier)", isDirectory: true)
            let suite = "KillBeforeLoadBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            do {
                let seedStore = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertTrue(seedStore.append(LocationPoint(
                    timestamp: yesterdayAnchorTime,
                    latitude: 45.7500, longitude: 126.6300,
                    horizontalAccuracy: 15, source: .refinedGPS
                )))
            }

            // Launch 1: morning SLC writes to disk while deferred load is still pending, then process terminates.
            do {
                let store = TrackStore(
                    storageDirectory: directory, defaults: defaults, deferInitialLocalLoad: true
                )
                let manager = RecorderManager()
                manager.suppliedAuthorization = .authorizedAlways
                let recorder = LocationRecorder(
                    testing: manager, store: store, defaults: defaults,
                    now: { morningSLCTime }, isForeground: { false }
                )
                recorder.reconcilePurchaseAccess(hasFullAccess: true)
                let morningSLC = CLLocation(
                    coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                    altitude: 120, horizontalAccuracy: 20, verticalAccuracy: 5,
                    timestamp: morningSLCTime
                )
                XCTAssertTrue(manager.emitActiveService([morningSLC]))
                XCTAssertNotNil(store.pendingStationaryBackfillWindow(),
                                "Pre-ready observation must atomically persist a SQLite backfill window for cross-process recovery.")
            }

            // Launch 2: both A and B load from disk; reconciling access backfills all 9 missed hourly intervals.
            do {
                let store = TrackStore(storageDirectory: directory, defaults: defaults)
                XCTAssertEqual(store.points.count, 2)
                XCTAssertNotNil(store.pendingStationaryBackfillWindow())
                let manager = RecorderManager()
                manager.suppliedAuthorization = .authorizedAlways
                let recorder = LocationRecorder(
                    testing: manager, store: store, defaults: defaults,
                    now: { morningSLCTime.addingTimeInterval(60) }, isForeground: { true }
                )
                recorder.reconcilePurchaseAccess(hasFullAccess: true)
                XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 2)
                XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 9,
                               "Persisted SQLite backfill window must recover all 9 missed overnight stationary intervals after a kill.")
                XCTAssertNil(store.pendingStationaryBackfillWindow())
                recorder.setRecordingEnabled(false)
            }
        }

        // Part B: .iCloudOnly stages morning SLC while anchor A is still only in CloudKit;
        // backfill waits until full cloud snapshot arrives and then fills all 9 intervals.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ICloudOnlyBackfill-\(identifier)", isDirectory: true)
            let suite = "ICloudOnlyBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.App",
                userRecordName: "icloud-only-backfill-account",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { morningSLCTime }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            let morningSLC = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 20, verticalAccuracy: 5,
                timestamp: morningSLCTime
            )
            XCTAssertTrue(manager.emitActiveService([morningSLC]))
            XCTAssertEqual(store.points.count, 1)

            // Binding an empty local replica in .iCloudOnly must NOT mark history complete or drop backfill.
            _ = try store.bind(toCloudAccountScope: accountScope)
            XCTAssertFalse(store.hasCompleteHistoryForGPX,
                           "iCloud-only empty bound replica must remain incomplete until the remote snapshot arrives.")
            XCTAssertNotNil(store.pendingStationaryBackfillWindow(),
                            "SQLite backfill window must migrate into the bound replica and wait for the iCloud-only full snapshot.")

            // Full cloud snapshot delivers yesterday's anchor A -> backfill runs immediately.
            let cloudAnchorA = LocationPoint(
                timestamp: yesterdayAnchorTime,
                latitude: 45.7500, longitude: 126.6300,
                horizontalAccuracy: 15, source: .refinedGPS, needsUpload: false
            )
            _ = try await store.mergeRemoteInBackground(
                [cloudAnchorA],
                deletedRecordIDs: [],
                isFullSnapshot: true,
                accountScope: accountScope
            )
            XCTAssertTrue(store.hasCompleteHistoryForGPX)
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 2)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 9,
                           "Full snapshot restoring yesterday's anchor in iCloud-only mode must backfill all 9 missed intervals.")
            XCTAssertNil(store.pendingStationaryBackfillWindow())
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testStationaryBackfillPreservesEarliestGapBeyondSixteenPointsAndHandlesExactHourAndBlockedRead() async throws {
        let yesterdayAnchorTime = start
        let morningBTime = start.addingTimeInterval(9 * 3_600 + 12 * 60)

        // 1. 17th observation test: B plus 16 subsequent distinct observations within 1 hour
        //    arrive before the iCloud-only full snapshot delivers yesterday's anchor A.
        //    B must NEVER be evicted from the pending backfill window.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SeventeenthBackfill-\(identifier)", isDirectory: true)
            let suite = "SeventeenthBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.App",
                userRecordName: "seventeenth-point-account",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            let clock = RecorderClock(morningBTime)
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { clock.date }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            // Deliver B and 16 subsequent distinct observations (total 17) within 34 minutes.
            for index in 0..<17 {
                clock.date = morningBTime.addingTimeInterval(Double(index) * 120)
                let fix = CLLocation(
                    coordinate: .init(
                        latitude: 45.7600 + Double(index) * 0.003,
                        longitude: 126.6400
                    ),
                    altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                    timestamp: clock.date
                )
                XCTAssertTrue(manager.emitActiveService([fix]))
            }
            XCTAssertEqual(store.points.count, 17)

            _ = try store.bind(toCloudAccountScope: accountScope)
            let cloudAnchorA = LocationPoint(
                timestamp: yesterdayAnchorTime,
                latitude: 45.7500, longitude: 126.6300,
                horizontalAccuracy: 15, source: .refinedGPS, needsUpload: false
            )
            _ = try await store.mergeRemoteInBackground(
                [cloudAnchorA],
                deletedRecordIDs: [],
                isFullSnapshot: true,
                accountScope: accountScope
            )
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 18)
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 9,
                           "Recording 16 more points after B must never evict B or lose the 9 overnight intervals between A and B.")
            XCTAssertNil(store.pendingStationaryBackfillWindow())
            recorder.setRecordingEnabled(false)
        }

        // 2. Exact-hour (08:00 -> 09:00) backfill clears pending window cleanly with zero retry spin.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ExactHourBackfill-\(identifier)", isDirectory: true)
            let suite = "ExactHourBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.App",
                userRecordName: "exact-hour-account",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            let exactHourLater = yesterdayAnchorTime.addingTimeInterval(3_600)
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { exactHourLater }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            let exactHourSLC = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                timestamp: exactHourLater
            )
            XCTAssertTrue(manager.emitActiveService([exactHourSLC]))
            _ = try store.bind(toCloudAccountScope: accountScope)
            let anchorA = LocationPoint(
                timestamp: yesterdayAnchorTime,
                latitude: 45.7500, longitude: 126.6300,
                horizontalAccuracy: 15, source: .refinedGPS, needsUpload: false
            )
            _ = try await store.mergeRemoteInBackground(
                [anchorA], deletedRecordIDs: [], isFullSnapshot: true, accountScope: accountScope
            )
            XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 0)
            XCTAssertNil(store.pendingStationaryBackfillWindow(),
                         "An exact-hour observation supersedes its coincident estimate and must clear the pending backfill window instead of spinning.")
            recorder.setRecordingEnabled(false)
        }

        // 3. A blocked/failed local history read keeps hasCompleteHistoryForGPX false
        //    and refuses to clear pending backfill state.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("BlockedLoadBackfill-\(identifier)", isDirectory: true)
            let suite = "BlockedLoadBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            defaults.set(yesterdayAnchorTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Corrupt local-only SQLite file with no rolling backup so deferred load fails and blocks persistence.
            let corruptSQLite = directory.appendingPathComponent("locations-local.sqlite")
            try Data("not-a-valid-sqlite-header".utf8).write(to: corruptSQLite)

            let store = TrackStore(
                storageDirectory: directory, defaults: defaults, deferInitialLocalLoad: true
            )
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { morningBTime }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            await store.awaitInitialLocalLoadIfNeeded()

            XCTAssertTrue(store.isPersistenceBlocked)
            XCTAssertFalse(store.hasCompleteHistoryForGPX,
                           "A failed history read must never report complete history.")
            recorder.backfillPendingStationaryIntervalsIfHistoryReady()
            XCTAssertNil(store.commitStationaryBackfill([], clearingPendingWindow: true),
                         "Blocked persistence must reject clearing the pending backfill window.")
            recorder.setRecordingEnabled(false)
        }

        // 4. Mid-gap cloud full snapshot: in .iCloudOnly, local device records retroactive
        //    Visit P (21:00) and morning SLC B (08:12) before cloud snapshot delivers A (23:00).
        //    Full snapshot must retract stale P-based estimates after 23:00 and backfill all 9
        //    hourly intervals (00:00..08:00) using A's coordinates.
        do {
            let identifier = UUID().uuidString
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MidGapCloudBackfill-\(identifier)", isDirectory: true)
            let suite = "MidGapCloudBackfill.\(identifier)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
            defaults.set(true, forKey: "locationRecordingEnabled")
            let visitPTime = yesterdayAnchorTime.addingTimeInterval(-2 * 3_600) // 21:00
            let cloudATime = yesterdayAnchorTime // 23:00
            defaults.set(visitPTime.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
            let accountScope = TrackStore.accountScopeIdentifier(
                containerIdentifier: "iCloud.com.example.App",
                userRecordName: "mid-gap-cloud-backfill-account",
                cloudEnvironment: CloudSyncService.cloudEnvironment
            )
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            let clock = RecorderClock(morningBTime)
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            _ = try store.bind(toCloudAccountScope: accountScope)
            XCTAssertFalse(store.hasCompleteHistoryForGPX)

            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults,
                now: { clock.date }, isForeground: { false }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)

            // Local device receives retroactive Visit P (21:00) and morning SLC B (08:12) before cloud sync.
            let visitP = RecorderVisit()
            visitP.suppliedCoordinate = .init(latitude: 45.7400, longitude: 126.6200)
            visitP.suppliedHorizontalAccuracy = 20
            visitP.suppliedArrivalDate = visitPTime
            visitP.suppliedDepartureDate = .distantFuture
            recorder.locationManager(manager, didVisit: visitP)
            let morningB = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                timestamp: morningBTime
            )
            XCTAssertTrue(manager.emitActiveService([morningB]))
            let pendingWindow = try XCTUnwrap(store.pendingStationaryBackfillWindow())
            XCTAssertEqual(pendingWindow.earliest, visitPTime)
            XCTAssertEqual(pendingWindow.latest, morningBTime)

            // Cloud full snapshot delivers mid-gap anchor A (23:00) at distinct coordinates.
            let cloudA = LocationPoint(
                timestamp: cloudATime,
                latitude: 45.7500, longitude: 126.6300,
                horizontalAccuracy: 12, source: .refinedGPS, needsUpload: false
            )
            _ = try await store.mergeRemoteInBackground(
                [cloudA],
                deletedRecordIDs: [],
                isFullSnapshot: true,
                accountScope: accountScope
            )
            XCTAssertTrue(store.hasCompleteHistoryForGPX)
            XCTAssertEqual(store.points.filter { $0.source != .stationaryInterval }.count, 3)

            let postACloudIntervals = store.points.filter {
                $0.source == .stationaryInterval && $0.timestamp > cloudATime && $0.timestamp < morningBTime
            }
            XCTAssertEqual(postACloudIntervals.count, 9,
                           "Mid-gap cloud anchor A (23:00) must trigger backfill of all 9 hourly stationary intervals (00:00..08:00) before B (08:12).")
            XCTAssertTrue(postACloudIntervals.allSatisfy {
                abs($0.latitude - 45.7500) < 0.00001 && abs($0.longitude - 126.6300) < 0.00001
            }, "Every post-A stationary interval must carry cloud anchor A's coordinates, not stale P's coordinates.")
            XCTAssertNil(store.pendingStationaryBackfillWindow())
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testMultiSampleManualGPXCallbackNormalizesAdmittedFixToRefinedGPSAndBlocksPassiveOverwrite() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiSampleManualP0-\(identifier)", isDirectory: true)
        let suite = "MultiSampleManualP0.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let clock = RecorderClock(start)
        let pointAID: UUID
        let pointATime = start.addingTimeInterval(0.5)
        do {
            let store = TrackStore(storageDirectory: directory, defaults: defaults)
            let manager = RecorderManager()
            manager.suppliedAuthorization = .authorizedAlways
            let recorder = LocationRecorder(
                testing: manager, store: store, defaults: defaults, now: { clock.date }
            )
            recorder.reconcilePurchaseAccess(hasFullAccess: true)
            recorder.setRecordingEnabled(true)

            // User taps Manual GPX while All-Day Low Power is active.
            let manualTask = Task { @MainActor in
                await recorder.requestManualGPXLocationAndWait(timeout: 12)
            }
            await Task.yield()

            // 1 s into the request, Core Location delivers a two-sample batch:
            // first sample A is 40 m (<= 50 m stage 1), trailing sample B is 800 m (buffered).
            clock.date = start.addingTimeInterval(1.0)
            let sampleA = CLLocation(
                coordinate: .init(latitude: 45.75000, longitude: 126.63000),
                altitude: 120, horizontalAccuracy: 40, verticalAccuracy: 5,
                timestamp: pointATime
            )
            let coarseTrailingB = CLLocation(
                coordinate: .init(latitude: 45.75050, longitude: 126.63050),
                altitude: 120, horizontalAccuracy: 800, verticalAccuracy: 10,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([sampleA, coarseTrailingB]))
            let manualSucceeded = await manualTask.value
            XCTAssertTrue(manualSucceeded)
            XCTAssertEqual(store.points.count, 1)
            let savedA = try XCTUnwrap(store.points.first)
            pointAID = savedA.id
            XCTAssertEqual(savedA.source, .refinedGPS,
                           "An admitted manual/precise observation from a multi-sample callback must persist as .refinedGPS.")

            // 20 s later, an ordinary SLC (15 m away, 12 m accuracy) AND a direct CLVisit arrive.
            // Neither may overwrite A under A's UUID.
            clock.date = start.addingTimeInterval(21.0)
            let passiveSLC = CLLocation(
                coordinate: .init(latitude: 45.75013, longitude: 126.63000),
                altitude: 121, horizontalAccuracy: 12, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([passiveSLC]))

            clock.date = start.addingTimeInterval(25.0)
            let passiveVisit = RecorderVisit()
            passiveVisit.suppliedCoordinate = .init(latitude: 45.75014, longitude: 126.63000)
            passiveVisit.suppliedHorizontalAccuracy = 12
            passiveVisit.suppliedArrivalDate = clock.date
            passiveVisit.suppliedDepartureDate = .distantFuture
            recorder.locationManager(manager, didVisit: passiveVisit)

            let persistedA = try XCTUnwrap(store.point(withID: pointAID))
            XCTAssertEqual(persistedA.latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(persistedA.longitude, 126.63000, accuracy: 0.00001)
            XCTAssertEqual(persistedA.timestamp, pointATime)
            XCTAssertEqual(persistedA.horizontalAccuracy, 40)
            XCTAssertEqual(persistedA.source, .refinedGPS)
            recorder.setRecordingEnabled(false)
        }

        let reopened = TrackStore(storageDirectory: directory, defaults: defaults)
        let onDiskA = try XCTUnwrap(reopened.point(withID: pointAID))
        XCTAssertEqual(onDiskA.latitude, 45.75000, accuracy: 0.00001)
        XCTAssertEqual(onDiskA.timestamp, pointATime)
        XCTAssertEqual(onDiskA.horizontalAccuracy, 40)
        XCTAssertEqual(onDiskA.source, .refinedGPS)
    }

    @MainActor
    func testNativeGPXImportWhileHistoryIncompleteNeverOpensStationaryBackfillWindow() async throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportNoBackfill-\(identifier)", isDirectory: true)
        let suite = "ImportNoBackfill.\(identifier)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(LocationStorageMode.iCloudOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        defaults.set(true, forKey: "locationRecordingEnabled")
        defaults.set(start.addingTimeInterval(-3_600), forKey: "locationRecordingEnabledAt")
        let accountScope = TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.com.example.App",
            userRecordName: "gpx-import-no-backfill-user",
            cloudEnvironment: CloudSyncService.cloudEnvironment
        )
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let store = TrackStore(storageDirectory: directory, defaults: defaults)
        _ = try store.bind(toCloudAccountScope: accountScope)
        XCTAssertFalse(store.hasCompleteHistoryForGPX)

        let manager = RecorderManager()
        manager.suppliedAuthorization = .authorizedAlways
        let recorder = LocationRecorder(
            testing: manager, store: store, defaults: defaults,
            now: { self.start.addingTimeInterval(9 * 3_600) }, isForeground: { true }
        )
        recorder.reconcilePurchaseAccess(hasFullAccess: true)

        // Import native ShutterMap GPX observations preserving `.refinedGPS` while iCloud-only history is incomplete.
        let importedMorning = LocationPoint(
            timestamp: start,
            latitude: 31.2300, longitude: 121.4700,
            horizontalAccuracy: 12, source: .refinedGPS
        )
        let importedEvening = LocationPoint(
            timestamp: start.addingTimeInterval(8 * 3_600),
            latitude: 31.2400, longitude: 121.4800,
            horizontalAccuracy: 12, source: .refinedGPS
        )
        _ = try store.importPoints([importedMorning, importedEvening])
        XCTAssertNil(store.pendingStationaryBackfillWindow(),
                     "Importing GPX points must never open a local stationary backfill window.")

        // Once the full cloud snapshot completes, zero synthetic stationary intervals may be generated.
        _ = try await store.mergeRemoteInBackground(
            [], deletedRecordIDs: [], isFullSnapshot: true, accountScope: accountScope
        )
        XCTAssertTrue(store.hasCompleteHistoryForGPX)
        XCTAssertEqual(store.points.filter { $0.source == .stationaryInterval }.count, 0,
                       "Imported native GPX history must not trigger synthetic hourly stationary backfill.")
        XCTAssertEqual(store.points.count, 2)
        recorder.setRecordingEnabled(false)
    }

    @MainActor
    func testDepartureRegionExitFailurePersistsPendingAnchorAndRetriesOnForegroundOrBGTask() async throws {
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false }
        ) { recorder, manager, store, clock in
            recorder.setRecordingEnabled(true)

            // Establish today's home anchor and 200 m departure fence.
            let homeFix = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 12, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([homeFix]))
            XCTAssertEqual(store.points.count, 1)
            XCTAssertNotNil(manager.departureRegion)
            XCTAssertFalse(recorder.hasPendingInitialLowPowerCapture)

            // 10 min later, user leaves the 200 m fence, but cached manager.location is still inside
            // and the 12 s bounded GPS capture fails indoors (only >1000 m fix).
            clock.date = start.addingTimeInterval(600)
            manager.suppliedLocation = CLLocation(
                coordinate: .init(latitude: 45.7504, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 10, verticalAccuracy: 5,
                timestamp: clock.date.addingTimeInterval(-30)
            )
            XCTAssertTrue(manager.emitDepartureRegionExit())
            XCTAssertTrue(manager.isUpdating)
            XCTAssertTrue(recorder.hasPendingInitialLowPowerCapture,
                          "Departure exit without an immediate post-exit fix must persist a pending anchor intent.")

            // Simulate indoor timeout after 13 s with no usable fix.
            clock.date = start.addingTimeInterval(613)
            deliver(accuracy: 2_000, to: recorder, manager: manager, clock: clock)
            XCTAssertFalse(manager.isUpdating)
            XCTAssertEqual(store.points.count, 1)
            XCTAssertTrue(recorder.hasPendingInitialLowPowerCapture,
                          "A timed-out post-departure capture must keep pending anchor set for retry.")

            // 40 s later (same day, home anchor still exists!), BGAppRefresh or foreground retry succeeds
            // and re-centers the departure geofence at the user's new location.
            clock.date = start.addingTimeInterval(645)
            recorder.attemptPendingInitialLowPowerCaptureInBackgroundIfNeeded()
            XCTAssertTrue(manager.isUpdating,
                          "Pending post-departure capture must retry even on the same day while the old home anchor exists.")

            let newPlace = CLLocation(
                coordinate: .init(latitude: 45.7560, longitude: 126.6300),
                altitude: 125, horizontalAccuracy: 10, verticalAccuracy: 4,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitStandard([newPlace]))
            XCTAssertEqual(store.points.count, 2)
            XCTAssertFalse(recorder.hasPendingInitialLowPowerCapture)
            let recentered = try XCTUnwrap(manager.departureRegion)
            XCTAssertEqual(recentered.center.latitude, 45.7560, accuracy: 0.0001)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testForeignPhoneCloudPointsNeverSuppressLocalSLCOrSharePassiveUUID() async throws {
        let accountScope = TrackStore.accountScopeIdentifier(
            containerIdentifier: "iCloud.com.example.App",
            userRecordName: "multi-iphone-isolation-user",
            cloudEnvironment: CloudSyncService.cloudEnvironment
        )

        // Part A: Another iPhone uploads a 10:01 point before this iPhone's 10:00 SLC delivers at 10:02.
        // This iPhone's passive baseline uses its own local device anchor (09:00), so 10:00 is accepted.
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            configureDefaults: {
                $0.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            }
        ) { recorder, manager, store, clock in
            _ = try store.bind(toCloudAccountScope: accountScope)
            recorder.setRecordingEnabled(true)

            let local0900 = CLLocation(
                coordinate: .init(latitude: 45.7500, longitude: 126.6300),
                altitude: 120, horizontalAccuracy: 15, verticalAccuracy: 5,
                timestamp: clock.date
            )
            XCTAssertTrue(manager.emitActiveService([local0900]))
            XCTAssertEqual(store.points.count, 1)

            // Sync in a newer 10:01 observation captured by another iPhone.
            let foreign1001 = LocationPoint(
                timestamp: start.addingTimeInterval(61 * 60),
                latitude: 31.2300, longitude: 121.4700,
                horizontalAccuracy: 12, source: .refinedGPS, needsUpload: false
            )
            try store.mergeRemote([foreign1001], isFullSnapshot: false, accountScope: accountScope)
            XCTAssertEqual(store.points.count, 2)

            // At 10:02, this iPhone delivers a local movement SLC sampled at 10:00.
            clock.date = start.addingTimeInterval(62 * 60)
            let local1000 = CLLocation(
                coordinate: .init(latitude: 45.7600, longitude: 126.6400),
                altitude: 120, horizontalAccuracy: 20, verticalAccuracy: 5,
                timestamp: start.addingTimeInterval(60 * 60)
            )
            XCTAssertTrue(manager.emitActiveService([local1000]))
            XCTAssertTrue(store.points.contains(where: {
                $0.timestamp == start.addingTimeInterval(60 * 60)
                    && abs($0.latitude - 45.7600) < 0.00001
            }), "A newer remote point from another iPhone must never suppress this iPhone's local SLC delivery.")
            recorder.setRecordingEnabled(false)
        }

        // Part B: Phone 1's coarse 120 m SLC synced to Phone 2 must never have its UUID overwritten
        // when Phone 2 receives a 20 m Visit 110 m away 60 seconds later.
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { false },
            configureDefaults: {
                $0.set(LocationStorageMode.localAndICloud.rawValue, forKey: LocationStorageMode.defaultsKey)
            }
        ) { recorder, manager, store, clock in
            _ = try store.bind(toCloudAccountScope: accountScope)
            recorder.setRecordingEnabled(true)

            let phone1SLCID = UUID()
            let phone1Time = start.addingTimeInterval(10)
            let phone1SLC = LocationPoint(
                id: phone1SLCID,
                timestamp: phone1Time,
                latitude: 45.75000, longitude: 126.63000,
                horizontalAccuracy: 120, source: .significantChange, needsUpload: false
            )
            try store.mergeRemote([phone1SLC], isFullSnapshot: false, accountScope: accountScope)
            XCTAssertEqual(store.points.count, 1)

            // 60 s later, Phone 2 receives a 20 m CLVisit ~110 m away (within 120+20 m uncertainty).
            clock.date = phone1Time.addingTimeInterval(60)
            let phone2Visit = RecorderVisit()
            phone2Visit.suppliedCoordinate = .init(latitude: 45.75099, longitude: 126.63000)
            phone2Visit.suppliedHorizontalAccuracy = 20
            phone2Visit.suppliedArrivalDate = clock.date
            phone2Visit.suppliedDepartureDate = .distantFuture
            recorder.locationManager(manager, didVisit: phone2Visit)

            XCTAssertEqual(store.points.count, 2,
                           "Phone 2 must append its own passive Visit with a new UUID instead of reusing Phone 1's synced passive UUID.")
            let unchangedPhone1 = try XCTUnwrap(store.point(withID: phone1SLCID))
            XCTAssertEqual(unchangedPhone1.latitude, 45.75000, accuracy: 0.00001)
            XCTAssertEqual(unchangedPhone1.timestamp, phone1Time)
            XCTAssertEqual(unchangedPhone1.horizontalAccuracy, 120)
            recorder.setRecordingEnabled(false)
        }
    }

    @MainActor
    func testClockRollbackDoesNotBlockAutomaticLowPowerAnchorCooldowns() async throws {
        let initialTime = Date(timeIntervalSince1970: 1_800_100_000)
        try await withIsolatedRecorder(
            authorization: .authorizedAlways,
            isForeground: { true }
        ) { recorder, manager, _, clock in
            clock.date = initialTime
            recorder.setRecordingEnabled(true)
            recorder.requestInitialLowPowerLocationIfNeeded()
            XCTAssertTrue(recorder.hasPendingInitialLowPowerCapture)
            let startsAfterInitial = manager.starts
            XCTAssertGreaterThanOrEqual(startsAfterInitial, 1)

            // Simulate indoor timeout (no fix persisted), leaving pending initial capture active.
            clock.date = initialTime.addingTimeInterval(13)
            deliver(accuracy: 2_000, to: recorder, manager: manager, clock: clock)
            XCTAssertFalse(manager.isUpdating)

            // Forward within 30 s cooldown must still throttle background retry.
            clock.date = initialTime.addingTimeInterval(20)
            recorder.attemptPendingInitialLowPowerCaptureInBackgroundIfNeeded()
            XCTAssertEqual(manager.starts, startsAfterInitial,
                           "Normal forward 30 s cooldown must continue to throttle immediate retries.")

            // Clock rolled backward by 1 day: negative elapsed time must NOT freeze 30 s retry.
            let rolledBack = initialTime.addingTimeInterval(-86_400)
            clock.date = rolledBack
            recorder.attemptPendingInitialLowPowerCaptureInBackgroundIfNeeded()
            XCTAssertEqual(manager.starts, startsAfterInitial + 1,
                           "Clock rollback must allow pending initial low-power retry immediately.")

            // Deliver a valid fix to clear pendingInitialLowPowerCapture and record a local anchor.
            deliver(accuracy: 8, to: recorder, manager: manager, clock: clock)
            XCTAssertFalse(recorder.hasPendingInitialLowPowerCapture)
            XCTAssertFalse(manager.isUpdating)

            // Advance to next day so foreground daily-anchor check runs the 600 s cooldown path.
            let nextDay = rolledBack.addingTimeInterval(86_400)
            clock.date = nextDay
            let startsBeforeForeground = manager.starts
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsBeforeForeground + 1)

            // Expire that foreground attempt without persisting a fix.
            clock.date = nextDay.addingTimeInterval(13)
            deliver(accuracy: 2_000, to: recorder, manager: manager, clock: clock)
            XCTAssertFalse(manager.isUpdating)

            // Forward within 600 s cooldown must still throttle.
            clock.date = nextDay.addingTimeInterval(300)
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsBeforeForeground + 1,
                           "Normal forward 600 s cooldown must continue to throttle foreground retries.")

            // Roll clock back before `nextDay` (still a different calendar day from `rolledBack`):
            // negative elapsed time must NOT freeze the 600 s foreground retry.
            clock.date = nextDay.addingTimeInterval(-60)
            recorder.ensureLowPowerAnchorInForegroundIfNeeded()
            XCTAssertEqual(manager.starts, startsBeforeForeground + 2,
                           "Clock rollback must not block foreground 600 s low-power anchor retry.")
            recorder.setRecordingEnabled(false)
        }
    }
    #endif

    func testGPXArchiveMergePreservesDistinctManualRefinedFixWithinTwoSecondsAndTwentyMeters() {
        let timeA = Date(timeIntervalSince1970: 1_800_000_000)
        let pointA = LocationPoint(
            timestamp: timeA,
            latitude: 45.75000, longitude: 126.63000,
            horizontalAccuracy: 12, source: .refinedGPS
        )
        let pointB = LocationPoint(
            timestamp: timeA.addingTimeInterval(1),
            latitude: 45.75009, longitude: 126.63000, // ~10 m away
            horizontalAccuracy: 10, source: .refinedGPS
        )

        // Existing generated GPX already contains A (with its stable UUID).
        // Current store contains BOTH A and the distinct manual fix B (1 s later, 10 m away).
        let mergedModern = DailyGPXPlan.mergedFilePoints(
            existing: [pointA],
            current: [pointA, pointB],
            through: timeA.addingTimeInterval(10)
        )
        XCTAssertEqual(Set(mergedModern.map(\.id)), Set([pointA.id, pointB.id]),
                       "GPX merge must preserve a distinct manual .refinedGPS UUID even within 2 s and 20 m of an existing .refinedGPS row.")

        // Legacy UUID-less GPX archive (different random UUID absent from `current`) still deduplicates cleanly.
        let legacyCopyOfA = LocationPoint(
            timestamp: timeA,
            latitude: 45.75000, longitude: 126.63000,
            horizontalAccuracy: 12, source: .importedGPX
        )
        let mergedLegacy = DailyGPXPlan.mergedFilePoints(
            existing: [legacyCopyOfA],
            current: [pointA],
            through: timeA.addingTimeInterval(10)
        )
        XCTAssertEqual(mergedLegacy.count, 1,
                       "Legacy UUID-less archive points must continue to deduplicate by proximity.")
    }
}
