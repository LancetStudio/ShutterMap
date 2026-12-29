#if os(iOS)
import CoreLocation
import XCTest

/// Uses Apple's system location proxy, not a direct delegate call or seeded
/// TrackStore. This verifies the application path, not satellite reception.
final class GPSCoordinateUITests: XCTestCase {
    private var app: XCUIApplication!
    private var permissionMonitor: NSObjectProtocol?
    private var locationForPermissionRetry: (() -> CLLocation)?

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Local GPS capture is available on iPhone.")
        continueAfterFailure = false
        XCUIDevice.shared.location = nil
        app = XCUIApplication()
        app.launchArguments = [
            "-uiTestCoordinateCapture",
            "-locationStorageMode", "localOnly",
            "-automaticGPXExportEnabled", "NO",
            "-locationRecordingEnabled", "NO",
            "-mapDisplayCorrectionEnabled", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        permissionMonitor = addUIInterruptionMonitor(withDescription: "System location permission") { [weak self] alert in
            let allowed = Self.allowLocationIfPresent(in: alert)
            if allowed { self?.resendRequestedLocationAfterPermission() }
            return allowed
        }
        app.launch()
        XCTAssertTrue(waitForPhase(["ready"], timeout: 8), receiptDescription)
    }

    override func tearDownWithError() throws {
        guard app != nil else { return }
        XCUIDevice.shared.location = nil
        app?.terminate()
        if let permissionMonitor { removeUIInterruptionMonitor(permissionMonitor) }
        permissionMonitor = nil
        app = nil
    }

    func testGlobalSystemGPSCoordinatesReachPersistedExportPhotoAndMap() throws {
        let cases: [(String, Double, Double)] = [
            ("Harbin", 45.68819, 126.587676),
            ("Tokyo", 35.68, 139.69),
            ("London", 51.5074, -0.1278),
            ("Sydney", -33.87, 151.21),
            ("San Francisco", 37.7749, -122.4194),
            ("Sao Paulo", -23.5505, -46.6333)
        ]
        for (name, latitude, longitude) in cases {
            let receipt = try capture(latitude: latitude, longitude: longitude)
            try assertConsistent(receipt, latitude: latitude, longitude: longitude, name: name)
            attach(receipt, name: "System GPS \(name)")
        }
    }

    func testRegionalMapUsesPreparedDisplayPlanWithoutChangingStoredCoordinates() throws {
        app.terminate()
        let modeIndex = try XCTUnwrap(app.launchArguments.firstIndex(of: "-mapDisplayCorrectionEnabled"))
        app.launchArguments[modeIndex + 1] = "YES"
        app.launch()
        XCTAssertTrue(waitForPhase(["ready"], timeout: 8), receiptDescription)

        let mainland = try capture(latitude: 39.907359, longitude: 116.391263)
        try assertConsistent(
            mainland, latitude: 39.907359, longitude: 116.391263, name: "Regional Beijing",
            mapCorrectionEnabled: true, expectsDisplayCorrection: true
        )
        attach(mainland, name: "Actual regional map shifts Beijing while stored photo and GPX stay WGS84")
        let captured = try XCTUnwrap(mainland.sample)

        // Re-open the same persisted record in standard mode. Its identity and
        // original payload must survive a change to the map-only setting.
        app.terminate()
        app.launchArguments[modeIndex + 1] = "NO"
        app.launch()
        XCTAssertTrue(waitForPhase(["ready"], timeout: 8), receiptDescription)
        app.buttons["gps-test.inspect"].tap()
        XCTAssertTrue(waitForPhase(["inspected"], timeout: 8), receiptDescription)
        let standard = try XCTUnwrap(currentReceipt)
        try assertConsistent(standard, latitude: captured.latitude, longitude: captured.longitude,
                             name: "Same Beijing record in standard mode")
        XCTAssertEqual(standard.sample?.id, captured.id)
        XCTAssertEqual(standard.sample?.timestamp, captured.timestamp)
        XCTAssertFalse(standard.captureSucceeded)
        attach(standard, name: "Actual standard map restores WGS84 without changing the stored record")

        app.terminate()
        app.launchArguments[modeIndex + 1] = "YES"
        app.launch()
        XCTAssertTrue(waitForPhase(["ready"], timeout: 8), receiptDescription)
        let foreign = try capture(latitude: 35.68, longitude: 139.69)
        try assertConsistent(foreign, latitude: 35.68, longitude: 139.69, name: "Regional Tokyo",
                             mapCorrectionEnabled: true)
        attach(foreign, name: "Actual regional map leaves Tokyo WGS84 unchanged")

        let matsu = try capture(latitude: 26.1598, longitude: 119.9499)
        try assertConsistent(
            matsu, latitude: 26.1598, longitude: 119.9499, name: "Regional Matsu Nangan",
            mapCorrectionEnabled: true, expectsDisplayCorrection: true
        )
        attach(matsu, name: "Actual regional map shifts Matsu Nangan while stored photo and GPX stay WGS84")

        let hongKongAirport = try capture(latitude: 22.308, longitude: 113.9185)
        try assertConsistent(
            hongKongAirport, latitude: 22.308, longitude: 113.9185, name: "Regional Hong Kong airport",
            mapCorrectionEnabled: true, expectsDisplayCorrection: true
        )
        attach(hongKongAirport, name: "Actual regional map shifts Hong Kong airport while stored photo and GPX stay WGS84")
    }

    func testCapturedLocationSurvivesApplicationRelaunch() throws {
        let before = try capture(latitude: -33.8688, longitude: 151.2093)
        try assertConsistent(before, latitude: -33.8688, longitude: 151.2093, name: "Before restart")
        let captured = try XCTUnwrap(before.sample)
        XCUIDevice.shared.location = nil
        app.terminate()
        app.launch()
        XCTAssertTrue(waitForPhase(["ready"], timeout: 8), receiptDescription)
        app.buttons["gps-test.inspect"].tap()
        XCTAssertTrue(waitForPhase(["inspected"], timeout: 8), receiptDescription)
        let after = try XCTUnwrap(currentReceipt)
        let restored = try XCTUnwrap(after.sample)
        XCTAssertEqual(restored.id, captured.id, "The same SQLite point must survive process restart.")
        XCTAssertEqual(restored.timestamp, captured.timestamp, accuracy: 0.000_001)
        XCTAssertEqual(after.pointCount, before.pointCount)
        XCTAssertFalse(after.captureSucceeded, "Inspect must not trigger another GPS request.")
        try assertConsistent(after, latitude: captured.latitude, longitude: captured.longitude, name: "SQLite restart")
        attach(after, name: "System GPS SQLite restart")
    }

    func testFreshCaptureDoesNotReusePreviousOrShiftWGS84() throws {
        let previous = try capture(latitude: 51.5074, longitude: -0.1278)
        let previousSample = try XCTUnwrap(previous.sample)
        let current = try capture(latitude: 31.2304, longitude: 121.4737)
        let currentSample = try XCTUnwrap(current.sample)
        XCTAssertNotEqual(currentSample.id, previousSample.id)
        XCTAssertGreaterThan(currentSample.timestamp, previousSample.timestamp)
        try assertConsistent(current, latitude: 31.2304, longitude: 121.4737, name: "Fresh WGS84 Shanghai")
        attach(current, name: "System GPS fresh WGS84 bypass")
    }

    func testPreciseCaptureWaitsForImprovedSystemFix() throws {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278),
            altitude: 31, horizontalAccuracy: 100, verticalAccuracy: 5,
            timestamp: Date()
        ))
        app.buttons["gps-test.capture"].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists { _ = Self.allowLocationIfPresent(in: alert) }
        XCTAssertTrue(waitForPhase(["requesting"], timeout: 2), receiptDescription)
        XCTAssertEqual(currentReceipt?.phase, "requesting",
                       "An initial 100 m fix must remain staged during the strict accuracy phase.")
        XCTAssertNil(currentReceipt?.pendingSample,
                     "A buffered 100 m candidate must not appear as an already-persisted capture.")

        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 51.5084, longitude: -0.1278),
            altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
            timestamp: Date()
        ))
        XCTAssertTrue(waitForPhase(["captured", "failed"], timeout: 13), receiptDescription)
        let receipt = try XCTUnwrap(currentReceipt)
        XCTAssertTrue(receipt.captureSucceeded, receipt.error ?? "No precise capture")
        XCTAssertEqual(receipt.sample?.horizontalAccuracy, 8)
        try assertConsistent(receipt, latitude: 51.5084, longitude: -0.1278, name: "Improved GPS fix")
        attach(receipt, name: "Initial 100 m fix refined to 8 m through the real recorder")
    }

    func testPreciseCaptureFallsBackToPersistedApproximateFixAtDeadline() throws {
        var suppliedLatitudes: [Double] = []
        let freshApproximateLocation = {
            let latitude = 51.5074 + Double(suppliedLatitudes.count) * 0.0005
            suppliedLatitudes.append(latitude)
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -0.1278),
                altitude: 31, horizontalAccuracy: 600, verticalAccuracy: 5,
                timestamp: Date()
            )
        }
        locationForPermissionRetry = freshApproximateLocation
        defer { locationForPermissionRetry = nil }
        XCUIDevice.shared.location = XCUILocation(location: freshApproximateLocation())
        let tappedAt = ProcessInfo.processInfo.systemUptime
        app.buttons["gps-test.capture"].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists { _ = Self.allowLocationIfPresent(in: alert) }
        // The real recorder has a 12-second request window; the fixture then
        // waits up to five seconds for the rendered map before publishing its
        // terminal receipt. Allow UI transport time without extending capture.
        let deadline = ProcessInfo.processInfo.systemUptime + 24
        var terminalReceipt: GPSUITestReceipt?
        while ProcessInfo.processInfo.systemUptime < deadline {
            // Supply new system observations rather than changing the stored
            // timestamp of an old buffered fix as the accuracy phases advance.
            resendRequestedLocationAfterPermission()
            _ = waitForPhase(["captured", "failed"], timeout: 1)
            if let observed = currentReceipt, ["captured", "failed"].contains(observed.phase) {
                terminalReceipt = observed
                break
            }
        }
        // A final AX read may observe publication just after the last predicate
        // poll. Validate the same terminal receipt we use for all assertions.
        if terminalReceipt == nil, let observed = currentReceipt,
           ["captured", "failed"].contains(observed.phase) {
            terminalReceipt = observed
        }
        let receipt = try XCTUnwrap(terminalReceipt, receiptDescription)
        XCTAssertTrue(receipt.captureSucceeded, receipt.error ?? "A usable durable fallback was lost")
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - tappedAt, 10,
                                    "A 600 m fix must get the bounded refinement opportunity.")
        XCTAssertEqual(receipt.sample?.horizontalAccuracy, 600,
                       "Fallback must retain its measured uncertainty.")
        let capturedSample = try XCTUnwrap(receipt.sample)
        let requestedAt = try XCTUnwrap(receipt.requestStartedAt)
        XCTAssertLessThanOrEqual(capturedSample.timestamp - requestedAt, 14,
                                 "UI delivery time must not extend the system-observation capture window.")
        XCTAssertTrue(suppliedLatitudes.contains(where: {
            abs($0 - capturedSample.latitude) < 0.000_000_01
        }), "The captured coordinate must come from a genuinely supplied moving system observation.")
        try assertConsistent(receipt, latitude: capturedSample.latitude, longitude: -0.1278,
                             name: "Durable approximate fallback", maximumHorizontalAccuracy: 600)
        attach(receipt, name: "Bounded capture preserves the measured 600 m uncertainty at its deadline")
    }

    func testDashboardApproximateLocationAlertShowsMeasuredAccuracyAndPreciseRetry() throws {
        app.terminate()
        app.launchArguments.removeAll { $0 == "-uiTestCoordinateCapture" }
        app.launchArguments += ["-uiTestCalendarGesture", "-uiTestDashboard"]
        app.launch()

        // This is the actual DashboardView and shared LocationRecorder. The
        // existing dashboard fixture supplies its unrelated history/settings;
        // the system proxy supplies both observations through Core Location.
        let update = app.buttons["Update GPX Now"].firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 10))
        for _ in 0..<4 where !update.isHittable { app.swipeUp() }
        XCTAssertTrue(update.isHittable)
        XCTAssertTrue(update.isEnabled)

        var coarseObservationIndex = 0
        let coarseLocation = {
            let latitude = 51.5074 + Double(coarseObservationIndex) * 0.0005
            coarseObservationIndex += 1
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -0.1278),
                altitude: 31, horizontalAccuracy: 600, verticalAccuracy: 5,
                timestamp: Date()
            )
        }
        locationForPermissionRetry = coarseLocation
        defer { locationForPermissionRetry = nil }
        XCUIDevice.shared.location = XCUILocation(location: coarseLocation())
        update.tap()
        let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if permission.waitForExistence(timeout: 2) {
            XCTAssertTrue(Self.allowLocationIfPresent(in: permission),
                          "The system location permission must be granted through the existing helper.")
        }
        // The permission dialog may outlive the first proxy sample. Refresh
        // it after permission, as the existing interruption monitor also does.
        resendRequestedLocationAfterPermission()

        let notice = app.alerts["Approximate Location Saved"].firstMatch
        let noticeDeadline = Date().addingTimeInterval(30)
        while Date() < noticeDeadline, !notice.exists {
            // Move about 55 m per fresh observation, like a train. Repeating
            // identical proxy coordinates can be coalesced by Core Location.
            resendRequestedLocationAfterPermission()
            if notice.waitForExistence(timeout: 1) { break }
            if app.alerts.firstMatch.exists { break }
        }
        if !notice.exists {
            let failureState = XCTAttachment(string: app.debugDescription)
            failureState.name = "Dashboard state when the approximate result was missing"
            failureState.lifetime = .keepAlways
            add(failureState)
            let failureScreenshot = XCTAttachment(screenshot: app.screenshot())
            failureScreenshot.name = "Dashboard actual alert when the approximate result was missing"
            failureScreenshot.lifetime = .keepAlways
            add(failureScreenshot)
        }
        XCTAssertTrue(notice.exists,
                      "The dashboard must explain its saved approximate fallback after the bounded capture. "
                        + "Manual status: \(String(describing: update.value)). Alerts: \(app.alerts.debugDescription)")
        let measuredAccuracy = notice.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "600 m")
        ).firstMatch
        XCTAssertTrue(measuredAccuracy.exists,
                      "The native alert must retain the system's measured 600 m uncertainty.")
        XCTAssertTrue(notice.buttons["Got It"].exists)
        XCTAssertTrue(notice.buttons["Locate Again"].exists)
        XCTAssertTrue(notice.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "GPX")
        ).firstMatch.exists, "The manual result must also report its actual GPX outcome.")
        let coarseScreenshot = XCTAttachment(screenshot: app.screenshot())
        coarseScreenshot.name = "Actual dashboard native alert for a 600 m system location"
        coarseScreenshot.lifetime = .keepAlways
        add(coarseScreenshot)

        let preciseLocation = {
            CLLocation(
                coordinate: CLLocationCoordinate2D(
                    latitude: 51.5074 + Double(coarseObservationIndex) * 0.0005,
                    longitude: -0.1278
                ),
                altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: Date()
            )
        }
        locationForPermissionRetry = preciseLocation
        XCUIDevice.shared.location = XCUILocation(location: preciseLocation())
        notice.buttons["Locate Again"].tap()
        resendRequestedLocationAfterPermission()
        let preciseUpdateCompleted = NSPredicate { _, _ in
            update.exists && update.isEnabled
                && (update.value as? String ?? "").contains(" · ")
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: preciseUpdateCompleted, object: nil
        )], timeout: 20), .completed,
                       "Retry must obtain the fresh precise observation and finish the actual GPX update.")
        XCTAssertFalse(app.alerts["Approximate Location Saved"].waitForExistence(timeout: 2),
                       "An 8 m retry must not present another approximate-location warning.")
        XCTAssertFalse(app.alerts.firstMatch.exists,
                       "A precise successful retry must not leave a stale result or failure alert.")
    }

    func testRetainedDashboardDefersManualLocationNoticeUntilReturningToToday() throws {
        app.terminate()
        var observationIndex = 0
        let pendingLocation = {
            defer { observationIndex += 1 }
            return CLLocation(
                coordinate: .init(latitude: 51.5074 + Double(observationIndex) * 0.0005,
                                  longitude: -0.1278),
                altitude: 31, horizontalAccuracy: 200, verticalAccuracy: 5,
                timestamp: Date()
            )
        }
        locationForPermissionRetry = pendingLocation
        defer { locationForPermissionRetry = nil }
        let primedLocation = pendingLocation()
        XCUIDevice.shared.location = XCUILocation(location: primedLocation)
        app.launchArguments.removeAll { $0 == "-uiTestCoordinateCapture" }
        app.launchArguments += ["-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
                                "-ShutterMapUITestSection", "today", "-skipProductIntroduction"]
        app.launch()

        // Exercise the iPhone tabs while the real manual capture is in flight.
        let update = app.buttons["Update GPX Now"].firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 10))
        for _ in 0..<6 {
            if update.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(update.isHittable)
        XCTAssertTrue(update.isEnabled)
        // Resetting the proxy does not prevent Core Location from returning a
        // precise system fix. A real 200 m sample holds the existing capture
        // below its acceptance threshold until the eight-second stage.
        let beforeTapLocation = pendingLocation()
        XCUIDevice.shared.location = XCUILocation(location: beforeTapLocation)
        let sdkInputs = [primedLocation, beforeTapLocation].map { sample in
            "timestamp=\(sample.timestamp.timeIntervalSince1970); latitude=\(sample.coordinate.latitude); longitude=\(sample.coordinate.longitude); horizontalAccuracy=\(sample.horizontalAccuracy); altitude=\(sample.altitude); verticalAccuracy=\(sample.verticalAccuracy)"
        }.joined(separator: "\n")
        let inputEvidence = XCTAttachment(string:
            "SDK proxy inputs: before workspace launch, then immediately before manual tap.\n\(sdkInputs)\nTap target frame=\(update.frame); hittable=\(update.isHittable); enabled=\(update.isEnabled); value=\(String(describing: update.value))")
        inputEvidence.name = "Retained dashboard pending capture SDK inputs"
        inputEvidence.lifetime = .keepAlways
        add(inputEvidence)
        update.tap()
        let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if permission.exists {
            XCTAssertTrue(Self.allowLocationIfPresent(in: permission))
            resendRequestedLocationAfterPermission()
        }
        let inFlight = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in update.exists && !update.isEnabled }, object: nil
        )], timeout: 2)
        if inFlight != .completed {
            let buttonExists = update.exists
            let buttonState = buttonExists
                ? "label=\(update.label); value=\(String(describing: update.value)); enabled=\(update.isEnabled); frame=\(update.frame)"
                : "button missing"
            let failureState = XCTAttachment(string:
                "Busy wait result=\(inFlight); buttonExists=\(buttonExists); \(buttonState)\n\(app.debugDescription)")
            failureState.name = "Retained dashboard state when manual capture did not stay in flight"
            failureState.lifetime = .keepAlways
            add(failureState)
        }
        XCTAssertEqual(inFlight, .completed,
                       "Keep the manual request in flight before hiding its retained page.")

        let photos = app.tabBars.buttons["Match"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        photos.tap()
        let photoSource = app.descendants(matching: .any)
            .matching(identifier: "photos.source-header").firstMatch
        XCTAssertTrue(photoSource.waitForExistence(timeout: 5),
                      "The result must arrive while the Photos workspace is active.")

        // The supplied 200 m samples pass the foreground capture's 8-second
        // stage and require an uncertainty explanation (>150 m). Advance the
        // location each second so Core Location does not coalesce duplicates.
        let hiddenDeadline = Date().addingTimeInterval(12)
        while Date() < hiddenDeadline {
            resendRequestedLocationAfterPermission()
            XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1),
                           "A retained, disabled Today page must not present its result over Photos. "
                            + app.alerts.debugDescription)
        }

        let today = app.tabBars.buttons["Location"].firstMatch
        XCTAssertTrue(today.isHittable)
        today.tap()
        let notice = app.alerts["Approximate Location Saved"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3),
                      "Returning to Today must consume its pending manual result without a new capture.")
        XCTAssertTrue(notice.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "200 m")
        ).firstMatch.exists)
        XCTAssertTrue(notice.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "GPX")
        ).firstMatch.exists, "Deferral must retain the manual operation's GPX outcome.")
        notice.buttons["Got It"].tap()
        photos.tap()
        today.tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1),
                       "Acknowledging the deferred result must not replay it on another tab visit.")
    }

    func testMapSelectionFollowsNewSystemLocation() throws {
        let first = try capture(latitude: 51.5074, longitude: -0.1278)
        let firstSample = try XCTUnwrap(first.sample)
        let marker = app.descendants(matching: .any)
            .matching(identifier: "tracks.map-selected-record").firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 8),
                      "The actual map selection must expose its rendered point details.")
        XCTAssertTrue(waitForMarker(marker, id: firstSample.id), "First saved point was not selected on the actual map.")
        let next = try capture(latitude: 51.5174, longitude: -0.1278)
        let latest = try XCTUnwrap(next.sample)
        XCTAssertNotEqual(latest.id, firstSample.id)
        XCTAssertTrue(waitForMarker(marker, id: latest.id),
                      "The actual map kept the previous point selected after a new system observation was saved.")
        attach(next, name: "Actual map follows the latest persisted system observation")
    }

    private func waitForMarker(_ marker: XCUIElement, id: String) -> Bool {
        let predicate = NSPredicate { _, _ in
            marker.exists && (marker.value as? String)?.contains(id) == true
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 8
        ) == .completed
    }

    private func capture(latitude: Double, longitude: Double) throws -> GPSUITestReceipt {
        // Configure the system proxy before requesting so an immediate
        // callback already represents the requested coordinate. The simulator
        // may refresh the supplied CLLocation timestamp; inspect the actual
        // persisted sample using the app's documented two-second tolerance.
        let makeLocation = {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: Date()
            )
        }
        locationForPermissionRetry = makeLocation
        defer { locationForPermissionRetry = nil }
        XCUIDevice.shared.location = XCUILocation(location: makeLocation())
        app.buttons["gps-test.capture"].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.exists, Self.allowLocationIfPresent(in: alert) {
            resendRequestedLocationAfterPermission()
        }
        XCTAssertTrue(waitForPhase(["captured", "failed"], timeout: 13), receiptDescription)
        let value = try XCTUnwrap(currentReceipt)
        XCTAssertEqual(value.phase, "captured", value.error ?? "Capture failed")
        XCTAssertTrue(value.captureSucceeded)
        let sample = try XCTUnwrap(value.sample)
        let startedAt = try XCTUnwrap(value.requestStartedAt)
        XCTAssertGreaterThanOrEqual(sample.timestamp, startedAt - 2)
        XCTAssertLessThanOrEqual(sample.timestamp, Date().timeIntervalSince1970 + 1)
        return value
    }

    private func resendRequestedLocationAfterPermission() {
        guard let makeLocation = locationForPermissionRetry else { return }
        // Permission presentation can outlive the initial proxy sample. Send a
        // fresh system observation after allowing, through LocationRecorder.
        XCUIDevice.shared.location = XCUILocation(location: makeLocation())
    }

    private func assertConsistent(
        _ receipt: GPSUITestReceipt, latitude: Double, longitude: Double, name: String,
        mapCorrectionEnabled: Bool = false, expectsDisplayCorrection: Bool = false,
        maximumHorizontalAccuracy: Double = 150
    ) throws {
        let sample = try XCTUnwrap(receipt.sample, name)
        XCTAssertEqual(receipt.storageMode, "localOnly")
        XCTAssertGreaterThan(receipt.pointCount, 0)
        XCTAssertNotEqual(sample.source, "importedGPX")
        XCTAssertEqual(sample.latitude, latitude, accuracy: 0.000_000_01, name)
        XCTAssertEqual(sample.longitude, longitude, accuracy: 0.000_000_01, name)
        XCTAssertGreaterThanOrEqual(sample.horizontalAccuracy, 0)
        XCTAssertLessThanOrEqual(sample.horizontalAccuracy, maximumHorizontalAccuracy)
        XCTAssertEqual(sample.gpxReadbackCount, 1)
        XCTAssertEqual(sample.gpxLatitude, sample.latitude, accuracy: 0.000_000_01, name)
        XCTAssertEqual(sample.gpxLongitude, sample.longitude, accuracy: 0.000_000_01, name)
        XCTAssertEqual(sample.gpxTimestamp, sample.timestamp, accuracy: 0.001, name)
        XCTAssertEqual(sample.gpxHorizontalAccuracy, sample.horizontalAccuracy, accuracy: 0.000_000_01, name)
        XCTAssertEqual(sample.photoLatitude, sample.latitude, name)
        XCTAssertEqual(sample.photoLongitude, sample.longitude, name)
        XCTAssertEqual(sample.photoTimestamp, sample.timestamp, name)
        XCTAssertEqual(sample.photoHorizontalAccuracy, sample.horizontalAccuracy, name)
        XCTAssertEqual(sample.mapCorrectionEnabled, mapCorrectionEnabled, name)
        XCTAssertEqual(sample.mapIsDisplayCorrected, expectsDisplayCorrection, name)
        XCTAssertNotNil(UUID(uuidString: sample.mapTrackRenderID), name)
        if expectsDisplayCorrection {
            let displayOffset = hypot(sample.mapLatitude - sample.latitude,
                                      sample.mapLongitude - sample.longitude)
            XCTAssertGreaterThan(displayOffset, 0.001, name)
            XCTAssertLessThan(displayOffset, 0.03, name)
        } else {
            XCTAssertEqual(sample.mapLatitude, sample.latitude, name)
            XCTAssertEqual(sample.mapLongitude, sample.longitude, name)
        }
        XCTAssertTrue(sample.mapContainsPoint, name)
        XCTAssertTrue(sample.mapPreservesOriginalPoint, name)
    }

    private var currentReceipt: GPSUITestReceipt? {
        let element = app.staticTexts["gps-test.receipt"]
        guard element.exists, let json = element.value as? String,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(GPSUITestReceipt.self, from: data)
    }

    private var receiptDescription: String {
        currentReceipt?.error ?? String(describing: app.staticTexts["gps-test.receipt"].value)
    }

    private func waitForPhase(_ phases: Set<String>, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate { [weak self] _, _ in
            guard let phase = self?.currentReceipt?.phase else { return false }
            return phases.contains(phase)
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout
        ) == .completed
    }

    private static func allowLocationIfPresent(in alert: XCUIElement) -> Bool {
        guard alert.label.localizedCaseInsensitiveContains("location")
                || alert.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "location")).count > 0
                || alert.label.contains("位置") else { return false }
        let accepted = Set(["AllowWhileUsingApp", "AllowWhileUsingtheApp", "使用App时允许", "使用应用时允许"])
        for button in alert.buttons.allElementsBoundByIndex {
            let compact = button.label.filter { !$0.isWhitespace }
            if accepted.contains(compact) { button.tap(); return true }
        }
        return false
    }

    private func attach(_ receipt: GPSUITestReceipt, name: String) {
        guard let data = try? JSONEncoder().encode(receipt),
              let text = String(data: data, encoding: .utf8) else { return }
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Runs the ordinary RootView and application lifecycle with the real trial
/// and timed-location services. SQLite/GPX readback is checked separately;
/// this smoke test does not verify hourly cadence or background execution.
final class NormalRecordingUITests: XCTestCase {
    private var app: XCUIApplication!
    private var permissionMonitor: NSObjectProtocol?
    private var handledLocationPermissionCount = 0

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Local GPS capture is available on iPhone.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = [
            "-locationStorageMode", "localOnly",
            "-automaticGPXExportEnabled", "NO",
            "-locationRecordingEnabled", "NO",
            "-ShutterMapUITestSection", "today",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        handledLocationPermissionCount = 0
        permissionMonitor = addUIInterruptionMonitor(withDescription: "Foreground location permission") { [weak self] alert in
            let handled = Self.keepForegroundLocationPermission(in: alert)
            if handled { self?.handledLocationPermissionCount += 1 }
            return handled
        }
        app.launch()
    }

    override func tearDownWithError() throws {
        guard app != nil else { return }
        // Also stop scheduled work when an assertion aborts the test early.
        if app?.state == .runningForeground {
            let continuous = app.switches["dashboard.continuousRecording-toggle"].firstMatch
            if continuous.exists, continuous.value as? String == "1" {
                makeReachable(continuous)
                if continuous.isHittable { continuous.tap() }
            }
            let toggle = timedLocationToggle
            if toggle.exists, toggle.value as? String == "1" {
                makeReachable(toggle)
                if toggle.isHittable { toggle.tap() }
            }
            let lowPower = app.switches["dashboard.lowPower-toggle"].firstMatch
            if lowPower.exists, lowPower.value as? String == "1" {
                makeReachable(lowPower)
                if lowPower.isHittable { lowPower.tap() }
            }
        }
        XCUIDevice.shared.location = nil
        if let permissionMonitor { removeUIInterruptionMonitor(permissionMonitor) }
        permissionMonitor = nil
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testNormalHomeTrialAndTimedLocation() throws {
        finishIntroductionIfPresented()
        assertNoAutomaticTrialSheetAfterIntroduction()

        let toggle = timedLocationToggle
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        makeReachable(toggle)
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertEqual(app.switches["dashboard.continuousRecording-toggle"].firstMatch.value as? String, "0")

        // This is Apple's system proxy. The app still receives an ordinary
        // CLLocationManager callback and writes through its real services.
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
            timestamp: Date()
        ))
        enableGatedToggle(toggle, captureOfferScreenshot: true)
        let permissionAlert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch

        // A first installation may present the Always upgrade after granting
        // When In Use. Resolve that handoff before exercising the complete
        // automatic capture budget; dismissing it while tapping Off would
        // cancel the owner before a real observation can arrive.
        for _ in 0..<2 {
            guard permissionAlert.waitForExistence(timeout: 5) else { break }
            XCTAssertTrue(Self.keepForegroundLocationPermission(in: permissionAlert))
        }
        let automaticCaptureStartedAt = Date().timeIntervalSince1970
        for _ in 0..<20 {
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
                altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: Date()
            ))
            XCTAssertEqual(toggle.value as? String, "1")
            Thread.sleep(forTimeInterval: 1)
        }
        let captureEvidence = XCTAttachment(string:
            "Normal RootView; first authorization completed; automatic capture stayed enabled without a manual capture or toggle restart; latitude=37.7749; longitude=-122.4194; accuracy=8; altitude=31; startedAt=\(automaticCaptureStartedAt); endedAt=\(Date().timeIntervalSince1970). Verify real SQLite and GPX independently.")
        captureEvidence.name = "Initial automatic capture full authorization budget"
        captureEvidence.lifetime = .keepAlways
        add(captureEvidence)

        // Automatic recording must not populate the manual update's result.
        // Fresh SQLite IDs/timestamps and the actual DailyGPX file remain the
        // independent success criteria for this dedicated simulator run.
        let gpxStatus = app.buttons["手动更新 GPX"].firstMatch
        XCTAssertTrue(gpxStatus.waitForExistence(timeout: 5))
        makeReachable(gpxStatus)
        XCTAssertEqual(gpxStatus.value as? String ?? "", "",
                       "The manual GPX result must remain blank until its button is used.")
        saveScreenshot("Normal home after real timed location")

        makeReachable(toggle)
        XCTAssertTrue(toggle.isHittable)
        toggle.tap()
        XCTAssertTrue(wait(timeout: 5) { toggle.value as? String == "0" })
        saveScreenshot("Normal home timed location stopped")
    }

    func testNormalHomeManualGPXCompletesWithLowPowerEnabled() throws {
        finishIntroductionIfPresented()
        assertNoAutomaticTrialSheetAfterIntroduction()

        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            altitude: 31, horizontalAccuracy: 600, verticalAccuracy: 5,
            timestamp: Date()
        ))
        let lowPower = app.switches["dashboard.lowPower-toggle"].firstMatch
        XCTAssertTrue(lowPower.waitForExistence(timeout: 8))
        enableGatedToggle(lowPower)

        let update = app.buttons["手动更新 GPX"].firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 5))
        makeReachable(update)
        XCTAssertTrue(update.isEnabled)
        update.tap()
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7751, longitude: -122.4196),
            altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
            timestamp: Date()
        ))
        XCTAssertTrue(wait(timeout: 20) {
            (update.value as? String ?? "").contains(" · 本机")
        }, "The actual manual GPX button must finish after receiving a fresh system location.")
        XCTAssertEqual(lowPower.value as? String, "1")
        XCTAssertEqual(timedLocationToggle.value as? String, "0")
        XCTAssertEqual(app.switches["dashboard.continuousRecording-toggle"].firstMatch.value as? String, "0")
        saveScreenshot("Normal home manual GPX with low power enabled")
    }

    func testNormalHomeMovingContinuousStreamSurvivesBackgroundAndManualCapture() throws {
        finishIntroductionIfPresented()
        assertNoAutomaticTrialSheetAfterIntroduction()
        let continuous = app.switches["dashboard.continuousRecording-toggle"].firstMatch
        XCTAssertTrue(continuous.waitForExistence(timeout: 8))
        let startedAt = Date()
        func supply(_ index: Int) {
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(
                coordinate: .init(latitude: 31.2304, longitude: 121.4737 + Double(index) * 0.000875),
                altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5,
                timestamp: Date()
            ))
        }
        supply(0)
        enableGatedToggle(continuous)
        // About 83 m between observations. Core Location owns delivery; no
        // test delegate, seeded store, or alternate application UI is used.
        for index in 1...12 {
            if index == 4 { XCUIDevice.shared.press(.home) }
            supply(index)
            Thread.sleep(forTimeInterval: 1)
            if index == 9 { app.activate() }
        }
        XCTAssertEqual(continuous.value as? String, "1")
        let update = app.buttons["手动更新 GPX"].firstMatch
        makeReachable(update)
        XCTAssertTrue(update.isEnabled)
        update.tap()
        supply(13)
        XCTAssertTrue(wait(timeout: 20) {
            (update.value as? String ?? "").contains(" · 本机")
        }, "A foreground manual capture must be able to borrow the continuous stream after background delivery.")
        XCTAssertEqual(continuous.value as? String, "1")
        supply(14)
        Thread.sleep(forTimeInterval: 2)
        saveScreenshot("Continuous movement after background and manual GPX")
        let evidence = XCTAttachment(string: "Normal RootView; system CLLocationManager route; latitude=31.2304; longitude=121.4737+index*0.000875; indexes=0...14; background indexes=4...9; startedAt=\(startedAt.timeIntervalSince1970); endedAt=\(Date().timeIntervalSince1970). Verify SQLite and DailyGPX independently from the simulator data container.")
        evidence.name = "Moving continuous system route readback coordinates"
        evidence.lifetime = .keepAlways
        add(evidence)
        makeReachable(continuous)
        continuous.tap()
        XCTAssertTrue(wait(timeout: 5) { continuous.value as? String == "0" })
    }

    func testNormalHomeModeChangesKeepManualGPXAndContinuousStreamUsable() throws {
        prepareDeepLifecycleHome()
        let latitude = 52.520008
        let longitude = 13.404954
        let lowPower = app.switches["dashboard.lowPower-toggle"].firstMatch
        let continuous = app.switches["dashboard.continuousRecording-toggle"].firstMatch
        let update = app.buttons["手动更新 GPX"].firstMatch
        for toggle in [lowPower, timedLocationToggle, continuous] {
            makeReachable(toggle)
            if toggle.value as? String == "1" { toggle.tap() }
            XCTAssertTrue(wait(timeout: 8) { toggle.value as? String == "0" })
        }
        let startedAt = Date().timeIntervalSince1970

        func capture(_ index: Int) {
            makeReachable(update)
            XCTAssertTrue(update.isEnabled)
            // Establish the physical position before the action: a valid
            // cached fix may complete capture before a post-tap injection.
            supplyDeepLocation(latitude: latitude, longitude: longitude + Double(index) * 0.001)
            let permissionsBeforeTap = handledLocationPermissionCount
            update.tap()
            if handledLocationPermissionCount != permissionsBeforeTap {
                // Dismissing a system prompt can consume the original tap.
                // Retry the actual action after the permission interaction.
                supplyDeepLocation(latitude: latitude, longitude: longitude + Double(index) * 0.001)
                XCTAssertTrue(wait(timeout: 20) { update.isEnabled })
                update.tap()
            }
            if index == 0 {
                // Property polling may leave interruption monitors idle.
                // Resolve the first-install system prompt before waiting for
                // the real callback, then provide a fresh simulated sample.
                let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
                if permission.waitForExistence(timeout: 3) {
                    XCTAssertTrue(Self.keepForegroundLocationPermission(in: permission),
                                  "The first capture must resolve the system location permission prompt.")
                }
            }
            supplyDeepLocation(latitude: latitude, longitude: longitude + Double(index) * 0.001)
            XCTAssertTrue(wait(timeout: 20) {
                update.isEnabled && (update.value as? String ?? "").contains(" · 本机")
            }, "The actual manual GPX action must finish after mode transition \(index).")
            Thread.sleep(forTimeInterval: 1)
        }

        capture(0)
        if lowPower.value as? String != "1" {
            enableGatedToggle(lowPower)
        }
        capture(1)
        makeReachable(timedLocationToggle)
        if timedLocationToggle.value as? String != "1" { timedLocationToggle.tap() }
        XCTAssertTrue(wait(timeout: 8) { self.timedLocationToggle.value as? String == "1" })
        capture(2)
        makeReachable(continuous)
        if continuous.value as? String != "1" { continuous.tap() }
        XCTAssertTrue(wait(timeout: 8) { continuous.value as? String == "1" })
        capture(3)
        XCTAssertEqual(continuous.value as? String, "1")

        makeReachable(lowPower)
        lowPower.tap()
        makeReachable(timedLocationToggle)
        timedLocationToggle.tap()
        capture(4)
        makeReachable(continuous)
        XCTAssertEqual(continuous.value as? String, "1",
                       "Changing passive or scheduled modes cannot stop the continuous owner.")
        continuous.tap()
        capture(5)
        makeReachable(continuous)
        XCTAssertEqual(continuous.value as? String, "0")
        makeReachable(lowPower)
        XCTAssertEqual(lowPower.value as? String, "0")
        makeReachable(timedLocationToggle)
        XCTAssertEqual(timedLocationToggle.value as? String, "0")

        let receipt = XCTAttachment(string:
            "Normal RootView; system CLLocationManager mode-transition route; latitude=\(latitude); longitude=\(longitude)+index*0.001; indexes=0...5; startedAt=\(startedAt); endedAt=\(Date().timeIntervalSince1970). Verify every new point in SQLite and GPX independently.")
        receipt.name = "System GPS across all recording mode transitions"
        receipt.lifetime = .keepAlways
        add(receipt)
    }

    private var timedLocationToggle: XCUIElement {
        app.switches["dashboard.timedLocation-toggle"].firstMatch
    }

    func testNormalHomeContinuousRecordingRecoversAfterHostSIGKILL() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_LIFECYCLE_HOST"] == "1",
                          "Requires the simulator host monitor for real SIGKILL and disk readback.")
        prepareDeepLifecycleHome()
        let startedAt = Date().timeIntervalSince1970
        let latitude = 35.681236
        let longitude = 139.767125
        let continuous = app.switches["dashboard.continuousRecording-toggle"].firstMatch
        supplyDeepLocation(latitude: latitude, longitude: longitude)
        enableGatedToggle(continuous)
        let context: [String: Any] = ["startedAt": startedAt, "latitude": latitude, "longitude": longitude]
        let killed = try hostCheckpoint("killContinuousProcess", context: context)
        XCTAssertTrue(wait(timeout: 8) { self.app.state == .notRunning })
        supplyDeepLocation(latitude: latitude, longitude: longitude + 0.001)
        _ = try hostCheckpoint("verifyDeadProcess", context: context)
        app.launch()
        XCTAssertTrue(continuous.waitForExistence(timeout: 10))
        makeReachable(continuous)
        XCTAssertTrue(wait(timeout: 10) { continuous.value as? String == "1" },
                      "An unexpired continuous session must restore after a real process kill and explicit relaunch.")
        supplyDeepLocation(latitude: latitude, longitude: longitude + 0.002)
        var recoveredContext = context
        recoveredContext["killedAt"] = killed["completedAt"]
        _ = try hostCheckpoint("verifyRelaunchedContinuous", context: recoveredContext)
        saveScreenshot("Continuous session restored after host SIGKILL")
        makeReachable(continuous)
        continuous.tap()
        XCTAssertTrue(wait(timeout: 5) { continuous.value as? String == "0" })
    }

    func testNormalHomeManualCaptureRecoversAfterSystemPermissionRevokedAndRestored() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_LIFECYCLE_HOST"] == "1",
                          "Requires the simulator host monitor for real OS permission changes and disk readback.")
        prepareDeepLifecycleHome()
        let startedAt = Date().timeIntervalSince1970
        let latitude = 48.858321
        let longitude = 2.294502
        let update = app.buttons["手动更新 GPX"].firstMatch
        makeReachable(update)
        supplyDeepLocation(latitude: latitude, longitude: longitude)
        XCTAssertTrue(wait(timeout: 8) { update.isEnabled })
        update.tap()
        let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if permission.exists { _ = Self.keepForegroundLocationPermission(in: permission) }
        XCTAssertTrue(wait(timeout: 20) { (update.value as? String ?? "").contains(" · 本机") })
        let context: [String: Any] = ["startedAt": startedAt, "latitude": latitude, "longitude": longitude]
        _ = try hostCheckpoint("revokeLocationPermission", context: context)
        if app.state == .notRunning { app.launch() }
        else { XCUIDevice.shared.press(.home); app.activate() }
        XCTAssertTrue(update.waitForExistence(timeout: 10))
        makeReachable(update)
        supplyDeepLocation(latitude: latitude, longitude: longitude + 0.001)
        XCTAssertTrue(wait(timeout: 8) { update.isEnabled })
        update.tap()
        XCTAssertTrue(wait(timeout: 8) { (update.value as? String ?? "").contains("允许") },
                      "Denied system permission must replace the previous successful status with a truthful failure.")
        saveScreenshot("Actual system permission denied during manual capture")
        let failureNotice = app.alerts["定位未完成"].firstMatch
        XCTAssertTrue(failureNotice.waitForExistence(timeout: 5))
        failureNotice.buttons["知道了"].tap()
        _ = try hostCheckpoint("verifyDeniedAndRestorePermission", context: context)
        if app.state == .notRunning { app.launch() }
        else { XCUIDevice.shared.press(.home); app.activate() }
        XCTAssertTrue(update.waitForExistence(timeout: 10))
        makeReachable(update)
        supplyDeepLocation(latitude: latitude, longitude: longitude + 0.002)
        XCTAssertTrue(wait(timeout: 8) { update.isEnabled })
        update.tap()
        XCTAssertTrue(wait(timeout: 20) { (update.value as? String ?? "").contains(" · 本机") },
                      "Restoring real system permission must allow a new manual capture without reinstalling the app.")
        _ = try hostCheckpoint("verifyPermissionRecovery", context: context)
        saveScreenshot("Manual capture recovered after actual system permission restoration")
    }

    private func prepareDeepLifecycleHome() {
        finishIntroductionIfPresented()
        assertNoAutomaticTrialSheetAfterIntroduction()
        XCTAssertTrue(app.buttons["手动更新 GPX"].firstMatch.waitForExistence(timeout: 8))
    }

    private func assertNoAutomaticTrialSheetAfterIntroduction() {
        XCTAssertFalse(
            app.buttons["purchase.trial"].firstMatch.waitForExistence(timeout: 2),
            "Finishing onboarding must enter the home screen directly without stacking an automatic purchase sheet."
        )
    }

    /// Enables a gated recording toggle under the current onboarding flow:
    /// on a fresh locked install, the first tap opens `PurchaseOfferView` so the
    /// user can start the 14-day free trial, then tapping the toggle enables it.
    private func enableGatedToggle(
        _ toggle: XCUIElement,
        captureOfferScreenshot: Bool = false
    ) {
        makeReachable(toggle)
        XCTAssertTrue(wait(timeout: 5) { toggle.isHittable })
        toggle.tap()

        let trial = app.buttons["purchase.trial"].firstMatch
        let permissionAlert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch

        _ = wait(timeout: 8) {
            trial.exists || permissionAlert.exists || (toggle.value as? String == "1")
        }

        if trial.exists {
            if !wait(timeout: 3) { trial.isHittable } {
                makeReachable(trial)
            }
            XCTAssertTrue(wait(timeout: 5) { trial.isHittable })
            XCTAssertTrue(wait(timeout: 8) { trial.isEnabled })
            if captureOfferScreenshot {
                saveScreenshot("Normal app actual trial offer")
            }
            trial.tap()
            XCTAssertTrue(wait(timeout: 8) { !trial.exists })

            makeReachable(toggle)
            XCTAssertTrue(wait(timeout: 5) { toggle.isHittable })
            XCTAssertEqual(
                toggle.value as? String, "0",
                "Starting the trial from the sheet must leave the toggle off until the user enables it."
            )
            toggle.tap()
        }

        XCTAssertTrue(wait(timeout: 8) {
            if permissionAlert.exists {
                _ = Self.keepForegroundLocationPermission(in: permissionAlert)
            }
            return toggle.value as? String == "1"
        })
    }

    private func supplyDeepLocation(latitude: Double, longitude: Double) {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: .init(latitude: latitude, longitude: longitude),
            altitude: 31, horizontalAccuracy: 8, verticalAccuracy: 5, timestamp: Date()
        ))
    }

    /// The host changes actual simulator OS permission/process state and reads
    /// the application's real SQLite/GPX. This channel is in the UI runner's
    /// temporary directory; the product has no alternate code path or test API.
    private func hostCheckpoint(_ phase: String, context: [String: Any]) throws -> [String: Any] {
        let directory = FileManager.default.temporaryDirectory
        let requestURL = directory.appendingPathComponent("shuttermap-deep2-request.json")
        let responseURL = directory.appendingPathComponent("shuttermap-deep2-response.json")
        let requestID = UUID().uuidString
        var request = context
        request["id"] = requestID
        request["phase"] = phase
        request["issuedAt"] = Date().timeIntervalSince1970
        try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]).write(to: requestURL, options: .atomic)
        var response: [String: Any]?
        XCTAssertTrue(wait(timeout: 30) {
            guard let data = try? Data(contentsOf: responseURL),
                  let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  value["id"] as? String == requestID else { return false }
            response = value
            return true
        }, "Host checkpoint did not answer: \(phase)")
        let result = try XCTUnwrap(response)
        XCTAssertEqual(result["success"] as? Bool, true, String(describing: result))
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "Real OS and disk checkpoint \(phase)"
        attachment.lifetime = .keepAlways
        add(attachment)
        return result
    }

    private func finishIntroductionIfPresented() {
        for _ in 0..<8 {
            let finish = app.buttons["开始使用"].firstMatch
            if finish.exists, finish.isHittable {
                finish.tap()
                return
            }
            let next = app.buttons["继续"].firstMatch
            guard next.waitForExistence(timeout: 2), next.isHittable else { return }
            next.tap()
        }
        XCTFail("Product introduction did not finish within eight normal UI actions.")
    }

    private func makeReachable(_ element: XCUIElement) {
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<8 {
            if element.exists, element.isHittable { return }
            guard scroll.exists else { return }
            let movesDown = !element.exists || element.frame.midY > scroll.frame.midY
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: movesDown ? 0.78 : 0.3))
                .press(forDuration: 0.1, thenDragTo: scroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.96, dy: movesDown ? 0.3 : 0.78)
                ))
        }
    }

    private func wait(timeout: TimeInterval, until condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout
        ) == .completed
    }

    private static func keepForegroundLocationPermission(in alert: XCUIElement) -> Bool {
        let description = alert.label + " " + alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        guard description.localizedCaseInsensitiveContains("location") || description.contains("位置") else { return false }
        for button in alert.buttons.allElementsBoundByIndex {
            let compact = button.label.filter { !$0.isWhitespace }
            let usesForeground = compact.localizedCaseInsensitiveContains("WhileUsing")
                || (compact.contains("使用") && !compact.contains("始终")
                    && !compact.contains("一次") && !compact.contains("不"))
            if usesForeground { button.tap(); return true }
        }
        return false
    }

    private func saveScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

final class IPhoneRotationUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    func testLocationControlsSurviveRotation() {
        launch("today")
        let lowPower = element("dashboard.lowPower-toggle")
        checkRotations(on: "Location") {
            self.reach(lowPower)
            XCTAssertEqual(lowPower.value as? String, "0")
            XCTAssertTrue(lowPower.isEnabled)
        }
    }

    func testTrackDetailRetainsDayAcrossRotation() {
        launch("tracks")
        let day = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "track-calendar-day-", "September 1, 2026"
        )).firstMatch
        reach(day)
        day.tap()
        let summary = element("tracks.map-summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        let labels = summary.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertFalse(labels.isEmpty)
        checkRotations(on: "Tracks") {
            XCTAssertTrue(self.app.maps.firstMatch.waitForExistence(timeout: 5))
            XCTAssertTrue(self.app.navigationBars.buttons.firstMatch.isHittable)
            XCTAssertEqual(summary.staticTexts.allElementsBoundByIndex.map(\.label), labels)
        }
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        XCTAssertTrue(day.isSelected)
    }

    func testMatchExpandedResultsSurviveRotation() {
        launch("photos", extraArguments: ["-uiTestWorkspacePhotos", "-uiTestPhotoLayoutCompleted"])
        let details = app.buttons["photo-results-detail-toggle"].firstMatch
        let scroll = app.scrollViews["photos.standalone-scroll"].firstMatch
        reach(details, in: scroll)
        details.tap()
        checkRotations(on: "Match") {
            self.reach(details, in: scroll)
            XCTAssertEqual(details.value as? String, "Expanded")
            XCTAssertTrue(details.isEnabled)
        }
        details.tap()
        XCTAssertEqual(details.value as? String, "Collapsed")
    }

    func testSettingsKeepsEditedRangeAcrossRotation() {
        launch("settings")
        let range = app.buttons["settings.matchRange"].firstMatch
        reach(range)
        let newRange = range.value as? String == "±3 Hours" ? "±4 Hours" : "±3 Hours"
        range.tap()
        let choice = app.buttons[newRange].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        choice.tap()
        checkRotations(on: "Settings") {
            self.reach(range)
            XCTAssertEqual(range.value as? String, newRange)
            XCTAssertTrue(range.isEnabled)
        }
        range.tap()
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
    }

    func testProductTourAtLargestTextCanBeReadAndCompletedInLandscape() throws {
        try checkProductTourAtLargestText(chinese: false)
    }

    func testChineseProductTourAtLargestTextCanBeReadAndCompletedInLandscape() throws {
        try checkProductTourAtLargestText(chinese: true)
    }

    private func checkProductTourAtLargestText(chinese: Bool) throws {
        launch("settings", language: chinese ? "zh-Hans" : "en", extraArguments: [
            "-uiTestCalendarAccessibilitySize",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ])
        let tour = app.buttons["productIntroductionButton"].firstMatch
        for _ in 0..<5 where !tour.exists || !tour.isHittable { app.swipeUp() }
        reach(tour)
        tour.tap()
        let next = app.buttons[chinese ? "继续" : "Continue"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        rotate(to: .landscapeLeft)
        let title = chinese ? "按你的方式记录地点" : "Record Locations Your Way"
        let heading = app.staticTexts[title].firstMatch
        let first = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        first.name = "Largest text product tour first page"
        first.lifetime = .keepAlways
        add(first)
        let viewport = try XCTUnwrap(app.scrollViews.containing(.staticText, identifier: title)
            .allElementsBoundByIndex.min(by: { $0.frame.height < $1.frame.height }))
        let lineHeight = UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        ).lineHeight
        let visibleHeight = viewport.frame.intersection(app.windows.firstMatch.frame).height
        let close = app.buttons[chinese ? "关闭" : "Close"].firstMatch
        print("Product tour \(chinese ? "zh-Hans" : "en") body viewport=\(visibleHeight), body line=\(lineHeight)")
        attachFrameDiagnostics(in: app, scrollView: viewport, target: heading,
                               name: "Largest text product tour before scrolling")
        XCTAssertGreaterThan(app.staticTexts["ShutterMap"].firstMatch.frame.height, 35,
                             "The tour must actually render at an accessibility text size")
        XCTAssertGreaterThanOrEqual(visibleHeight, lineHeight,
                                    "The tour's body needs room for at least one complete text line")
        XCTAssertTrue(close.exists)
        let feature = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", chinese ? "手动更新" : "Manual Update"
        )).firstMatch
        for _ in 0..<12 {
            if feature.exists && feature.isHittable { break }
            viewport.swipeUp()
        }
        XCTAssertTrue(feature.isHittable, "The last feature must be readable by scrolling")
        for page in 1...3 {
            let indicator = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@", chinese ? "第 \(page) 页，共 4 页" : "Page \(page) of 4"
            )).firstMatch
            XCTAssertTrue(indicator.waitForExistence(timeout: 5))
            reach(next, in: viewport)
            next.tap()
        }
        let finish = app.buttons[chinese ? "开始使用" : "Get Started"].firstMatch
        XCTAssertTrue(finish.waitForExistence(timeout: 5))
        if !finish.isHittable { app.swipeUp() }
        XCTAssertTrue(finish.isHittable)
        let last = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        last.name = "Largest text product tour last page"
        last.lifetime = .keepAlways
        add(last)
        finish.tap()
        let settings = app.tabBars.buttons[chinese ? "设置" : "Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        XCTAssertTrue(settings.isSelected)
        XCTAssertFalse(finish.exists)
    }

    private func launch(_ section: String, language: String = "en", extraArguments: [String] = []) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
            "-ShutterMapUITestSection", section, "-skipProductIntroduction",
            "-AppleLanguages", "(\(language))", "-AppleLocale", language == "zh-Hans" ? "zh_CN" : "en_US",
            "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO"
        ] + extraArguments
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = UUID().uuidString
        app.launch()
    }

    private func checkRotations(on tab: String, check: () -> Void) {
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight] {
            rotate(to: orientation)
            let selected = app.tabBars.buttons[tab].firstMatch
            XCTAssertTrue(selected.waitForExistence(timeout: 5))
            XCTAssertTrue(selected.isSelected)
            check()
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            let direction = orientation == .portrait ? "portrait"
                : (orientation == .landscapeLeft ? "landscape left" : "landscape right")
            shot.name = "\(tab) \(direction)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    private func rotate(to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let applied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            return orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [applied], timeout: 8), .completed)
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func reach(_ target: XCUIElement, in container: XCUIElement? = nil,
                       file: StaticString = #filePath, line: UInt = #line) {
        let scroll = container ?? (app.scrollViews.firstMatch.exists
            ? app.scrollViews.firstMatch : app.windows.firstMatch)
        for _ in 0..<16 {
            if target.exists && target.isHittable { return }
            // A full-speed swipe can skip an entire result row on the shorter
            // landscape viewport. Use finger-length drags without momentum.
            let above = target.exists && target.frame.midY < scroll.frame.midY
            let high = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.30))
            let low = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.68))
            (above ? high : low).press(forDuration: 0.05, thenDragTo: above ? low : high,
                                       withVelocity: .slow, thenHoldForDuration: 0.18)
        }
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Unreachable control"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTAssertTrue(target.isHittable, "\(target.identifier) \(target.frame) must be reachable in \(scroll.frame)",
                      file: file, line: line)
    }
}

private struct GPSUITestReceipt: Codable {
    let phase: String
    let pointCount: Int
    let storageMode: String
    let requestStartedAt: TimeInterval?
    let captureSucceeded: Bool
    let sample: GPSUITestSample?
    let pendingSample: GPSUITestSample?
    let error: String?
}

private struct GPSUITestSample: Codable {
    let id: String
    let latitude: Double
    let longitude: Double
    let timestamp: TimeInterval
    let horizontalAccuracy: Double
    let source: String
    let gpxLatitude: Double
    let gpxLongitude: Double
    let gpxTimestamp: TimeInterval
    let gpxHorizontalAccuracy: Double
    let photoLatitude: Double
    let photoLongitude: Double
    let photoTimestamp: TimeInterval
    let photoHorizontalAccuracy: Double
    let mapLatitude: Double
    let mapLongitude: Double
    let mapCorrectionEnabled: Bool
    let mapIsDisplayCorrected: Bool
    let mapTrackRenderID: String
    let mapContainsPoint: Bool
    let mapPreservesOriginalPoint: Bool
    let gpxReadbackCount: Int
}
#endif
