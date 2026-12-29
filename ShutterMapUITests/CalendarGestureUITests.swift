import XCTest
import Vision
import UIKit
import notify

func applicationWindowFrame(in app: XCUIApplication) -> CGRect {
    // After a Duo display change, XCTest may retain portrait app bounds while
    // the rendered window and its child elements already use landscape bounds.
    app.windows.firstMatch.frame
}

func attachFrameDiagnostics(
    in app: XCUIApplication,
    scrollView: XCUIElement,
    target: XCUIElement,
    name: String
) {
    let geometry = """
    app=\(app.frame)
    windows=\(app.windows.allElementsBoundByIndex.map { $0.frame })
    scroll=\(scrollView.exists ? String(describing: scrollView.frame) : "missing")
    target[\(target.identifier)]=\(target.frame)
    targetIsHittable=\(target.isHittable)
    deviceOrientation=\(UIDevice.current.orientation.rawValue)
    testDeviceOrientation=\(XCUIDevice.shared.orientation.rawValue)
    """
    print("FRAME_DIAGNOSTICS \(name)\n\(geometry)")
    XCTContext.runActivity(named: name) { activity in
        let frames = XCTAttachment(string: geometry)
        frames.name = "\(name) frames"
        frames.lifetime = .keepAlways
        activity.add(frames)
        let display = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        display.name = "\(name) display"
        display.lifetime = .keepAlways
        activity.add(display)
    }
}

/// The mobile calendar keeps its vertical month gesture after removing the
/// paging arrows. Drag the fixed title to preserve each test's exact month
/// starting position; tests of continuous date scrolling still use the grid.
private func swipeCalendarMonthTitle(_ title: XCUIElement, towardOlderDates: Bool) {
    let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(
        dx: 0, dy: towardOlderDates ? 80 : -80
    )), withVelocity: .slow, thenHoldForDuration: 0)
}

private func assertMobileCalendarHasNoPagingButtons(
    in app: XCUIApplication,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    for identifier in ["track-calendar-previous-month", "track-calendar-next-month"] {
        XCTAssertFalse(app.buttons[identifier].exists,
                       "Mobile calendars browse months by gesture without paging arrows",
                       file: file, line: line)
    }
}

private func attachGPXExportAccessibility(in app: XCUIApplication) {
    XCTContext.runActivity(named: "Native GPX Save accessibility") { activity in
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "Native GPX Save accessibility"
        tree.lifetime = .keepAlways
        activity.add(tree)
    }
}

private func dismissGPXExportSheet(
    in app: XCUIApplication,
    filename: XCUIElement,
    exporter: XCUIElement,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let cancel = app.buttons["Cancel"].firstMatch
    if cancel.exists && cancel.isHittable {
        cancel.tap()
    } else {
        // iOS 27's native Save sheet has no Cancel button. Dismiss from its
        // top chrome so the gesture does not scroll the folder's file list.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.10))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.80)
            ))
    }
    let dismissed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in !filename.exists && exporter.isHittable },
        object: app
    )
    XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed,
                   "Cancelling GPX export must return to the matching card", file: file, line: line)
}

/// Uses the actual rendered date/count button bounds published by the DEBUG
/// fixture. The accessibility date tree alone is a synthetic month page.
private struct CalendarRenderedRowMetrics {
    let values: [Double]

    init?(_ value: Any?) {
        guard let text = value as? String else { return nil }
        let numbers = text.split(separator: ",").compactMap { Double($0) }
        guard numbers.count >= 5, numbers.allSatisfy({ $0.isFinite }),
              numbers[1] > 0, numbers[2] > 0 else { return nil }
        values = numbers
    }

    var offset: Double { values[0] }

    var showsWholeDateAndCountRows: Bool {
        let top = values[0] / values[2]
        let bottom = (values[0] + values[1]) / values[2]
        return abs(top - top.rounded()) < 0.02
            && abs(bottom - bottom.rounded()) < 0.02
            && abs(values[1] / values[2] - 6) < 0.02
            && values[3] >= -1
            && values[4] <= values[1] + 1
            && values[4] > values[3]
    }
}

/// Exercises the real purchase UI against an isolated, deterministic client.
/// No test opens an account sheet, purchases a product, or synchronizes StoreKit.
final class PurchaseRecoveryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testInitialOfferHasTrialPurchaseAndRestoreOnly() {
        launch(chinese: true)
        for identifier in ["purchase.trial", "purchase.buy", "purchase.restore"] {
            let button = app.buttons[identifier].firstMatch
            assertReachable(button)
            XCTAssertTrue(button.isEnabled)
        }
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        saveScreenshot("Initial installation offers trial purchase and restore")
    }

    func testTrialChoiceUnlocksWithoutAuthentication() {
        launch(chinese: true)
        let trial = app.buttons["purchase.trial"].firstMatch
        assertReachable(trial)
        trial.tap()
        XCTAssertTrue(text(containing: "试用剩余").waitForExistence(timeout: 5))
        XCTAssertFalse(trial.exists)
        XCTAssertEqual(app.alerts.count, 0)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
    }

    func testChineseRestoreUnlocksWithOneActionAndNoInstallationGate() {
        launch(chinese: true)
        assertReachable(restoreButton)
        restoreButton.tap()
        XCTAssertTrue(text(containing: "已永久解锁").waitForExistence(timeout: 5))
        XCTAssertTrue(text(containing: "购买已恢复。").exists)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        XCTAssertFalse(text(containing: "安装来源验证失败").exists)
        saveScreenshot("Chinese one-step restoration unlocked")
    }

    func testEnglishRestoreUnlocksWithOneActionAndNoInstallationGate() {
        launch(chinese: false)
        assertReachable(restoreButton)
        restoreButton.tap()
        XCTAssertTrue(text(containing: "Lifetime Access Unlocked").waitForExistence(timeout: 5))
        XCTAssertTrue(text(containing: "Purchases restored.").exists)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        saveScreenshot("English one-step restoration unlocked")
    }

    func testOfflineRestoreKeepsRestoreButtonAvailableWithoutUnlocking() {
        launch(chinese: false, unavailable: true)
        assertReachable(restoreButton)
        restoreButton.tap()
        XCTAssertTrue(text(containing: "Restore failed. Try again later.").waitForExistence(timeout: 5))
        XCTAssertFalse(text(containing: "Lifetime Access Unlocked").exists)
        XCTAssertTrue(restoreButton.isEnabled)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        saveScreenshot("Offline restore can retry without another verification button")
    }

    private func launch(chinese: Bool, unavailable: Bool = false) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestPurchaseRecovery",
            "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
            "-AppleLocale", chinese ? "zh_CN" : "en_US"
        ]
        if unavailable { app.launchArguments.append("-uiTestPurchaseRecoveryUnavailable") }
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["purchase.recovery-fixture"].waitForExistence(timeout: 8))
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
    }

    private var restoreButton: XCUIElement {
        app.buttons["purchase.restore"].firstMatch
    }

    private func text(containing value: String) -> XCUIElement {
        // PurchaseOfferView combines its brand, state, and explanatory text.
        // Match the semantic copy without requiring separate static-text nodes.
        app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", value
        )).firstMatch
    }

    private func assertReachable(
        _ element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<8 {
            if element.exists && element.isHittable { break }
            let scrollUp = !element.exists || element.frame.midY > scroll.frame.midY
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: scrollUp ? 0.78 : 0.3))
                .press(forDuration: 0.1, thenDragTo: scroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.96, dy: scrollUp ? 0.3 : 0.78)
                ))
        }
        XCTAssertTrue(element.exists, file: file, line: line)
        XCTAssertTrue(element.isHittable, file: file, line: line)
    }

    private func saveScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Native scene regression. Both scene roots use the production RootView;
/// diagnostics inspect UIKit presentations and never drive a real purchase.
final class IPadMultiScenePurchaseUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testNativeIPadMultipleScenesPurchasePresentation() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Native multiple application scenes require the iPad runner")
        }
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestMultiScenePurchase",
            "-skipProductIntroduction", "-ShutterMapUITestSection", "settings",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = UUID().uuidString
        app.launch()
        // Native two-scene setup starts once from the attached first RootView.
        // A restored background scene must not swallow a setup-button tap.
        try waitForReceiptPhase("ready", timeout: 15)

        // Tap the real SettingsView action in the current native scene.
        let offerQuery = app.buttons.matching(identifier: "purchase.settings-offer")
        var offer = offerQuery.allElementsBoundByIndex.first(where: { $0.isHittable })
        for _ in 0..<6 where offer == nil {
            let scroll = app.scrollViews.allElementsBoundByIndex.first(where: { $0.isHittable })
            scroll?.swipeUp()
            offer = offerQuery.allElementsBoundByIndex.first(where: { $0.isHittable })
        }
        try XCTUnwrap(offer, "The real Settings purchase action was not reachable").tap()
        let closeQuery = app.buttons.matching(NSPredicate(format: "label == %@", "关闭"))
        XCTAssertTrue(closeQuery.firstMatch.waitForExistence(timeout: 8))
        try waitForReceiptPhase("captured", timeout: 15)
        let presented = XCTAttachment(screenshot: app.screenshot())
        presented.name = "Native iPad purchase presentation before dismissal"
        presented.lifetime = .keepAlways
        add(presented)
        let close = try XCTUnwrap(closeQuery.allElementsBoundByIndex.first(where: { $0.isHittable }),
                                 "None of the real native purchase close buttons was hittable")
        close.tap()
        let receipt = try waitForReceiptPhase("finished", timeout: 15)
        let evidence = XCTAttachment(string: try XCTUnwrap(
            app.staticTexts["multi-scene-purchase.receipt"].firstMatch.value as? String
        ))
        evidence.name = "Native iPad scene and purchase presenter identities"
        evidence.lifetime = .keepAlways
        add(evidence)

        XCTAssertEqual((receipt["sceneIDs"] as? [String])?.count, 2)
        XCTAssertEqual((receipt["managerIDs"] as? [String])?.count, 1,
                       "The actual application scenes must share the isolated manager")
        XCTAssertEqual(receipt["usesActualRootView"] as? Bool, true)
        let captured = try XCTUnwrap(receipt["capturedPresentations"] as? [[String: Any]])
        XCTAssertEqual(Set(captured.compactMap { $0["windowID"] as? String }).count, 2)
        let presentedScenes = captured.filter { $0["hasPresentedController"] as? Bool == true }
        XCTAssertEqual(presentedScenes.count, 1,
                       "Only the requesting real iPad scene may present the purchase offer")
        let requester = try XCTUnwrap(receipt["requesterSceneID"] as? String)
        XCTAssertFalse(requester.isEmpty)
        XCTAssertEqual(presentedScenes.first?["sceneID"] as? String, requester,
                       "The Settings action must present in its own native scene")
        XCTAssertTrue(captured.allSatisfy {
            !($0["rootControllerType"] as? String ?? "").isEmpty
        })
        XCTAssertTrue(presentedScenes.allSatisfy {
            !($0["presentedControllerTypes"] as? [String] ?? []).isEmpty
        })
        XCTAssertTrue(captured.filter { $0["sceneID"] as? String != requester }.allSatisfy {
            $0["hasPresentedController"] as? Bool == false
                && ($0["presentedControllerTypes"] as? [String] ?? []).isEmpty
        }, "Activating the other native scene must not create a purchase sheet there")
        let dismissed = try XCTUnwrap(receipt["currentPresentations"] as? [[String: Any]])
        XCTAssertTrue(dismissed.allSatisfy { $0["hasPresentedController"] as? Bool == false },
                      "Closing the requested native offer must finish its presentation")
    }

    @discardableResult
    private func waitForReceiptPhase(_ wanted: String, timeout: TimeInterval) throws -> [String: Any] {
        let probe = app.staticTexts["multi-scene-purchase.receipt"].firstMatch
        var last: [String: Any] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if probe.exists, let text = probe.value as? String,
               let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                last = value
                if value["phase"] as? String == wanted { return value }
                if value["phase"] as? String == "failed" {
                    XCTFail(value["error"] as? String ?? "Native scene fixture failed")
                    throw NSError(domain: "IPadMultiScenePurchaseUITests", code: 1)
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("Native scene fixture did not reach \(wanted): \(last)")
        throw NSError(domain: "IPadMultiScenePurchaseUITests", code: 2)
    }
}

final class DeviceLocationNavigationUITests: XCTestCase {
    func testDeviceRecordingAndSavedGPXUseTheirOwnEntryPoints() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime", "-uiTestGPXCleanup",
            "-skipProductIntroduction", "-ShutterMapUITestSection", "today",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        defer { app.terminate() }

        if UIDevice.current.userInterfaceIdiom == .pad {
            let tracks = app.buttons["Tracks"].firstMatch
            XCTAssertTrue(tracks.waitForExistence(timeout: 12))
            XCTAssertTrue(tracks.isSelected, "The legacy Today selection should open Tracks.")
            XCTAssertFalse(app.buttons["Location"].exists)
            XCTAssertFalse(app.switches["dashboard.lowPower-toggle"].exists)
            XCTAssertTrue(app.staticTexts["tracks.workspace-title"].firstMatch.exists)
            app.buttons["Match"].firstMatch.tap()
            XCTAssertTrue(app.buttons["photos.import-gpx"].firstMatch.waitForExistence(timeout: 8))
            app.buttons["Settings"].firstMatch.tap()
            let update = app.buttons["settings.updateGPX"]
            scrollTo(update, in: app)
            XCTAssertTrue(update.isHittable)
            update.tap()
            let result = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS %@", "On This Device"), object: update
            )
            XCTAssertEqual(XCTWaiter.wait(for: [result], timeout: 15), .completed, update.debugDescription)
            XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists)
            let resetPhoto = app.buttons["settings.restore-popup-prompts"].firstMatch
            scrollTo(resetPhoto, in: app)
            XCTAssertTrue(resetPhoto.isHittable)
            XCTAssertFalse(app.buttons["settings.reset-location-accuracy-notice"].exists)
        } else {
            func navButton(_ title: String) -> XCUIElement {
                let tabBarButton = app.tabBars.buttons[title].firstMatch
                return tabBarButton.exists ? tabBarButton : app.buttons[title].firstMatch
            }
            let location = navButton("Location")
            XCTAssertTrue(location.waitForExistence(timeout: 12))
            XCTAssertTrue(navButton("Location").isSelected)
            for name in ["lowPower", "timedLocation", "continuousRecording"] {
                let toggle = app.switches["dashboard." + name + "-toggle"].firstMatch
                scrollTo(toggle, in: app)
                XCTAssertTrue(toggle.isHittable, name)
            }
            navButton("Settings").tap()
            let reset = app.buttons["settings.reset-location-accuracy-notice"].firstMatch
            scrollTo(reset, in: app)
            XCTAssertTrue(reset.isHittable)
            XCTAssertFalse(app.buttons["settings.updateGPX"].exists)
            navButton("Location").tap()
            XCTAssertTrue(navButton("Location").isSelected)
        }
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
    }
}

/// Exercises the shared sync control inside the actual persistent iPad pages.
final class IPadWorkspaceSyncUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    private func launch(_ syncFlag: String, accessibility: Bool = false, landscape: Bool = false,
                        reducedMotion: Bool = false, extraArguments: [String] = []) throws {
        XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestIPadWorkspace", syncFlag,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO"
        ]
        if accessibility { app.launchArguments.append("-uiTestCalendarAccessibilitySize") }
        if reducedMotion { app.launchArguments.append("-uiTestWorkspaceReduceMotion") }
        app.launchArguments += extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["Tracks"].waitForExistence(timeout: 10))
        if landscape {
            XCUIDevice.shared.orientation = .portrait
            XCUIDevice.shared.orientation = .landscapeLeft
            let rotation = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height },
                object: app
            )
            try XCTSkipUnless(XCTWaiter.wait(for: [rotation], timeout: 10) == .completed,
                              "The simulator kept the app in a portrait window after rotation")
        }
    }

    private var syncButtons: XCUIElementQuery {
        app.buttons.matching(identifier: "workspace.sync")
    }

    private var sync: XCUIElement { syncButtons.firstMatch }

    private func tabButton(_ title: String) -> XCUIElement {
        let tabBarButton = app.tabBars.buttons[title].firstMatch
        return tabBarButton.exists ? tabBarButton : app.buttons[title].firstMatch
    }

    private func navigate(to section: String) {
        let button = tabButton(section)
        XCTAssertTrue(button.waitForExistence(timeout: 8), section)
        XCTAssertTrue(button.isHittable, section)
        button.tap()
    }

    private func awaitValue(_ value: String, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value), object: sync
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed)
    }

    private func attachPlacementState(_ name: String) {
        XCTContext.runActivity(named: name) { activity in
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "\(name) accessibility"
            tree.lifetime = .keepAlways
            activity.add(tree)
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            activity.add(screenshot)
        }
    }

    private func assertTracksHeaderActions(file: StaticString = #filePath, line: UInt = #line) {
        let sidebar = app.descendants(matching: .any)["tracks.workspace-sidebar-header"].firstMatch
        let map = app.descendants(matching: .any)["tracks.workspace-map-header"].firstMatch
        let sidebarOwnsActions = sidebar.buttons["workspace.sync"].exists
        XCTAssertNotEqual(sidebarOwnsActions, map.buttons["workspace.sync"].exists,
                          "Exactly one responsive header owns Sync", file: file, line: line)
        let actionHeader = sidebarOwnsActions ? sidebar : map
        let otherHeader = sidebarOwnsActions ? map : sidebar
        for (title, button) in [("workspace.sync", sync)] {
            XCTAssertTrue(button.waitForExistence(timeout: 5), title, file: file, line: line)
            XCTAssertEqual(syncButtons.count, 1, "Sync must appear only once", file: file, line: line)
            XCTAssertTrue(button.isHittable, title, file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.width + 0.01, 44, title, file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.height + 0.01, 44, title, file: file, line: line)
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(button.frame), title, file: file, line: line)
            XCTAssertTrue(actionHeader.buttons[title].exists, title, file: file, line: line)
            XCTAssertFalse(otherHeader.buttons[title].exists, title, file: file, line: line)
            XCTAssertTrue(actionHeader.frame.insetBy(dx: -1, dy: -1).contains(button.frame),
                          "The full touch target must stay inside its header", file: file, line: line)
        }
        for title in ["Import GPX", "Share GPX", "Export GPX"] {
            XCTAssertFalse(sidebar.buttons[title].exists, file: file, line: line)
            XCTAssertFalse(map.buttons[title].exists,
                           "GPX file actions must not appear in either Tracks header", file: file, line: line)
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", title))
                .allElementsBoundByIndex.contains { $0.isHittable },
                "Retained Match file actions must not be operable on Tracks", file: file, line: line)
        }
        // SwiftUI's AX header bounds union its children and exclude trailing
        // padding; verify Sync against the visible card and page edge.
        assertMobileCalendarHasNoPagingButtons(in: app, file: file, line: line)
        if sidebarOwnsActions {
            let calendarCard = app.descendants(matching: .any)["tracks.calendar-card"].firstMatch
            XCTAssertTrue(calendarCard.exists, file: file, line: line)
            XCTAssertEqual(sync.frame.maxX, calendarCard.frame.maxX, accuracy: 1,
                           "Stacked page actions must use the page edge in narrow windows too", file: file, line: line)
        } else {
            let mapContent = app.maps.firstMatch
            XCTAssertTrue(mapContent.waitForExistence(timeout: 5), file: file, line: line)
            XCTAssertEqual(sync.frame.maxX, mapContent.frame.maxX, accuracy: 1,
                           "Map-header actions must align with the rendered map's trailing edge",
                           file: file, line: line)
            XCTAssertEqual(app.frame.maxX - sync.frame.maxX, 16, accuracy: 1,
                           "Map-header actions retain the shared outer page margin",
                           file: file, line: line)
        }
    }

    private func verifyPlacement(accessibility: Bool = false, landscape: Bool = false) throws {
        try launch("-uiTestWorkspaceSyncNormal", accessibility: accessibility, landscape: landscape,
                   extraArguments: ["-uiTestCalendarRowSnap"])
        var selectedDay: XCUIElement?
        if !accessibility && !landscape {
            navigate(to: "Tracks")
            let day = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                "track-calendar-day-", "September 1, 2026"
            )).firstMatch
            XCTAssertTrue(day.waitForExistence(timeout: 5))
            let calendar = app.descendants(matching: .any)["tracks.calendar-card"].firstMatch
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                CalendarRenderedRowMetrics(calendar.value)?.showsWholeDateAndCountRows == true
            }, object: calendar)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
            let metrics = try XCTUnwrap(CalendarRenderedRowMetrics(calendar.value))
            // The recorded fixture starts with a rendered "Sep" marker row;
            // September 1 occupies the next row, unlike its synthetic AX frame.
            let firstDateRowY = calendar.frame.height - 12 - CGFloat(metrics.values[1])
                + CGFloat(metrics.values[2]) + CGFloat(metrics.values[2] - 4) / 2
            calendar.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: day.frame.midX - calendar.frame.minX, dy: firstDateRowY
            )).tap()
            attachPlacementState("iPad selected September 1 using rendered calendar")
            let selectedMapDay = app.staticTexts["tracks.workspace-selected-day"].firstMatch
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                day.isSelected && selectedMapDay.label.contains("September 1, 2026")
            }, object: day)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed,
                           "A real date-row tap must select September 1 and update the map")
            selectedDay = day
        }
        for section in ["Tracks", "Match", "Settings", "Tracks"] {
            navigate(to: section)
            attachPlacementState("iPad sync \(section) \(landscape ? "landscape" : "portrait") \(accessibility ? "large text" : "normal text")")
            if section == "Tracks" {
                XCTAssertTrue(sync.waitForExistence(timeout: 5), section)
                awaitValue("Synced")
                XCTAssertEqual(syncButtons.count, 1, section)
                XCTAssertTrue(sync.isHittable, section)
                XCTAssertGreaterThanOrEqual(sync.frame.width, 44, section)
                XCTAssertGreaterThanOrEqual(sync.frame.height, 44, section)
                XCTAssertLessThanOrEqual(app.frame.maxX - sync.frame.maxX, 40, section)
                XCTAssertLessThan(sync.frame.maxY, app.frame.minY + 190, section)
                assertTracksHeaderActions()
                if let selectedDay {
                    XCTAssertTrue(selectedDay.isSelected,
                                  "Switching pages and cancelling export must retain the chosen day")
                }
            } else {
                XCTAssertEqual(syncButtons.count, 0, section)
                if section == "Match" {
                    let actions = app.descendants(matching: .any)["photos.track-source-actions"].firstMatch
                    let importer = actions.buttons["photos.import-gpx"].firstMatch
                    let exporter = actions.buttons["photos.export-gpx"].firstMatch
                    for button in [importer, exporter] {
                        XCTAssertTrue(button.waitForExistence(timeout: 5))
                        XCTAssertTrue(button.isHittable)
                        XCTAssertTrue(button.isEnabled)
                        XCTAssertGreaterThanOrEqual(button.frame.height + 0.01, 44)
                    }
                    XCTAssertEqual(app.buttons.matching(identifier: "photos.import-gpx").count, 1)
                    XCTAssertEqual(app.buttons.matching(identifier: "photos.export-gpx").count, 1)
                    if !accessibility && !landscape {
                        XCTAssertEqual(importer.frame.midY, exporter.frame.midY, accuracy: 1)
                        XCTAssertLessThan(importer.frame.maxX, exporter.frame.minX)
                        XCTAssertTrue((exporter.value as? String ?? "").contains("September 1, 2026"))
                        exporter.tap()
                        let filename = app.textFields.matching(NSPredicate(
                            format: "value CONTAINS %@", "ShutterMap-Sep 1, 2026"
                        )).firstMatch
                        let filenameAppeared = filename.waitForExistence(timeout: 10)
                        attachGPXExportAccessibility(in: app)
                        XCTAssertTrue(filenameAppeared,
                                      "Export must use the selected day after switching to Match")
                        dismissGPXExportSheet(in: app, filename: filename, exporter: exporter)
                    }
                }
            }
            XCTAssertFalse(app.descendants(matching: .any)["tracks.sync-status"].exists)
            for item in ["Tracks", "Match", "Settings"] {
                let button = tabButton(item)
                XCTAssertTrue(button.exists, item)
                XCTAssertTrue(button.isHittable, item)
                XCTAssertGreaterThanOrEqual(button.frame.width, 28, item)
                XCTAssertGreaterThanOrEqual(button.frame.height, 28, item)
            }
        }
        XCTAssertEqual(app.frame.width > app.frame.height, landscape)
    }

    func testSyncButtonOnlyInTracksInPortrait() throws {
        try verifyPlacement()
    }

    func testSyncButtonOnlyInTracksInLandscape() throws {
        try verifyPlacement(landscape: true)
    }

    func testLiveRotationKeepsEachIPadPageUsable() throws {
        try launch("-uiTestWorkspaceSyncNormal", extraArguments: [
            "-uiTestRootTabs", "-uiTestSettingsLifetime", "-skipProductIntroduction",
            "-ShutterMapUITestSection", "tracks"
        ])
        let window = try XCTUnwrap(app).windows.firstMatch
        func rotate(_ orientation: UIDeviceOrientation) {
            XCUIDevice.shared.orientation = orientation
            let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let frame = window.frame
                return orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
            }, object: window)
            XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 12), .completed)
        }
        for (page, control) in [("Tracks", sync), ("Match", app.buttons["photos.import-gpx"].firstMatch),
                                ("Settings", app.buttons["settings.matchRange"].firstMatch)] {
            let selected = tabButton(page)
            selected.tap()
            XCTAssertTrue(control.waitForExistence(timeout: 8))
            for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
                rotate(orientation)
                XCTAssertTrue(tabButton(page).isSelected)
                XCTAssertTrue(control.isHittable)
                let bounds = window.frame.insetBy(dx: -1, dy: -1)
                for tab in ["Tracks", "Match", "Settings"] {
                    let button = tabButton(tab)
                    let frame = button.frame
                    XCTAssertTrue(button.isHittable)
                    XCTAssertTrue(bounds.contains(frame))
                }
                let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                screenshot.name = "iPad \(page) \(orientation.isLandscape ? "landscape" : "portrait")"
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }
        }
        let cameraTime = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Camera Time")).firstMatch
        cameraTime.tap()
        let detail = app.navigationBars["Camera Time"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        rotate(.landscapeRight)
        XCTAssertTrue(detail.exists)
        rotate(.portrait)
        XCTAssertTrue(detail.exists)
        detail.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["settings.matchRange"].firstMatch.isHittable)
    }

    func testSyncButtonOnlyInTracksWithAccessibilityText() throws {
        try verifyPlacement(accessibility: true)
    }

    func testFloatingNavigationInNarrowLayoutKeepsEditingAndSelectedMonth() throws {
        try launch("-uiTestWorkspaceSyncNormal", extraArguments: [
            "-uiTestIPadWorkspaceNarrow", "-uiTestWorkspacePhotos",
            "-uiTestPhotoLayoutSelected", "-uiTestSettingsLifetime"
        ])
        for item in ["Tracks", "Match", "Settings"] {
            let button = tabButton(item)
            XCTAssertTrue(button.waitForExistence(timeout: 5), item)
            XCTAssertTrue(button.isHittable, item)
        }
        navigate(to: "Tracks")
        assertTracksHeaderActions()
        let month = app.staticTexts["track-calendar-month"].firstMatch
        swipeCalendarMonthTitle(month, towardOlderDates: true)
        let august = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "August 2026"), object: month
        )
        XCTAssertEqual(XCTWaiter.wait(for: [august], timeout: 5), .completed)
        navigate(to: "Match")
        let author = app.textFields["metadata.author"].firstMatch
        for _ in 0..<8 {
            if author.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(author.isHittable)
        author.tap()
        author.typeText("Glass Navigation QA")
        let done = app.buttons["metadata.done-editing"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.isHittable)
        let editingBar = app.otherElements["metadata.editing-bar"].firstMatch
        XCTAssertTrue(editingBar.exists)
        XCTAssertLessThanOrEqual(author.frame.maxY, editingBar.frame.minY + 2)
        if !tabButton("Tracks").isHittable {
            done.tap()
        }
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 0"), object: app.keyboards
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        let tracks = tabButton("Tracks")
        XCTAssertTrue(tracks.isHittable)
        tracks.tap()
        XCTAssertEqual(month.label, "August 2026")
        navigate(to: "Match")
        XCTAssertEqual(author.value as? String, "Glass Navigation QA")
    }

    func testFloatingNavigationRemainsReachableInNarrowAccessibilityLayout() throws {
        try launch("-uiTestWorkspaceSyncNormal", accessibility: true,
                   extraArguments: ["-uiTestIPadWorkspaceNarrow"])
        for item in ["Tracks", "Match", "Settings"] {
            let button = tabButton(item)
            XCTAssertTrue(button.waitForExistence(timeout: 5), item)
            XCTAssertTrue(button.isHittable, item)
            button.tap()
            XCTAssertTrue(tabButton(item).isSelected, item)
            if item == "Tracks" { assertTracksHeaderActions() }
        }
        let capture = XCUIScreen.main.screenshot()
        let screenshot = XCTAttachment(screenshot: capture)
        screenshot.name = "320-point native tab navigation with accessibility text"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testSyncFailureCanRetryToNormal() throws {
        func captureFailureState(_ stage: String) {
            let buttons = syncButtons.allElementsBoundByIndex
            let descriptions = buttons.enumerated().map { index, button in
                "[\(index)] label=\(button.label) value=\(String(describing: button.value)) frame=\(button.frame) hittable=\(button.isHittable)"
            }.joined(separator: "\n")
            let tracks = tabButton("Tracks")
            print("SYNC_FAILURE_STATE \(stage) count=\(buttons.count) tracksExists=\(tracks.exists) tracksSelected=\(tracks.exists ? tracks.isSelected : false)\n\(descriptions)")
            attachPlacementState("Sync failure \(stage)")
        }
        try launch("-uiTestWorkspaceSyncFailure")
        navigate(to: "Tracks")
        let retry = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Retry Sync"), object: sync
        )
        let outcome = XCTWaiter.wait(for: [retry], timeout: 10)
        if outcome != .completed {
            captureFailureState("retry expectation timed out")
        }
        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(sync.isEnabled)
        sync.tap()
        awaitValue("Synced")
        XCTAssertEqual(sync.label, "Sync Now")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testSyncProgressCanPauseThenRetry() throws {
        try verifySyncProgressCanPauseThenRetry(reducedMotion: false)
    }

    func testReducedMotionSyncCanPauseThenRetry() throws {
        try verifySyncProgressCanPauseThenRetry(reducedMotion: true)
    }

    private func verifySyncProgressCanPauseThenRetry(reducedMotion: Bool) throws {
        try launch("-uiTestWorkspaceSyncSlow", reducedMotion: reducedMotion)
        navigate(to: "Tracks")
        awaitValue("Synced")
        sync.tap()
        awaitValue("Syncing…")
        XCTAssertEqual(sync.label, "Pause This Sync")
        XCTAssertTrue(sync.isHittable)
        for section in ["Match", "Settings"] {
            navigate(to: section)
            XCTAssertEqual(syncButtons.count, 0, section)
        }
        navigate(to: "Tracks")
        awaitValue("Syncing…")
        XCTAssertEqual(syncButtons.count, 1)
        XCTAssertEqual(sync.label, "Pause This Sync")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "iPad sync progress after switching pages \(reducedMotion ? "reduced motion" : "normal motion")"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        sync.tap()
        let paused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "NOT (value BEGINSWITH %@)", "Syncing…"), object: sync
        )
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        if app.alerts.firstMatch.waitForExistence(timeout: 1) {
            app.alerts.buttons["OK"].tap()
        }
        XCTAssertFalse((sync.value as? String ?? "").contains("Syncing…"))
        XCTAssertFalse(app.alerts.firstMatch.exists, "Pausing must not present a second page's alert")
        sync.tap()
        awaitValue("Synced")
        XCTAssertEqual(sync.label, "Sync Now")
    }

    func testSyncCanPauseAtEveryCornerWithoutExportingTracks() throws {
        for x in [0.1, 0.9] {
            for y in [0.1, 0.9] {
                try launch("-uiTestWorkspaceSyncSlow")
                navigate(to: "Tracks")
                awaitValue("Synced")
                sync.tap()
                awaitValue("Syncing…")
                navigate(to: "Tracks")
                sync.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
                let paused = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "NOT (value BEGINSWITH %@)", "Syncing…"),
                    object: sync
                )
                XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
                XCTAssertFalse(app.buttons["Save"].exists, "Pausing must not trigger GPX export")
                if app.alerts.firstMatch.waitForExistence(timeout: 1) {
                    app.alerts.buttons["OK"].tap()
                }
                app.terminate()
            }
        }
    }

    func testTracksHeaderCanPauseSettingsRefreshWithoutASecondAlert() throws {
        try launch("-uiTestWorkspaceSyncSlow")
        navigate(to: "Tracks")
        awaitValue("Synced")
        navigate(to: "Settings")
        XCTAssertEqual(syncButtons.count, 0)
        let settingsSync = app.buttons["settings.cloudRefresh"]
        XCTAssertTrue(settingsSync.waitForExistence(timeout: 5))
        for _ in 0..<4 {
            if settingsSync.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(settingsSync.isHittable)
        settingsSync.tap()
        navigate(to: "Tracks")
        awaitValue("Syncing…")
        sync.tap()
        let paused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "NOT (value BEGINSWITH %@)", "Syncing…"), object: sync
        )
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        if app.alerts.firstMatch.waitForExistence(timeout: 1) {
            app.alerts.buttons["OK"].tap()
        }
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1))
        navigate(to: "Match")
        XCTAssertEqual(syncButtons.count, 0)
        navigate(to: "Settings")
        XCTAssertEqual(syncButtons.count, 0)
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1),
                       "The stopped settings task must not present its own alert on return")
        navigate(to: "Tracks")
        sync.tap()
        awaitValue("Synced")
    }
}

/// Checks the rendered bottom container safe area, not just content geometry.
final class IPadWorkspaceBottomBackgroundUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testPageTitlesAndCardInsetsAlignInPortrait() {
        verifyPageAlignment(landscape: false)
    }

    func testPageTitlesAndCardInsetsAlignInLandscape() {
        verifyPageAlignment(landscape: true)
    }

    private func verifyPageAlignment(landscape: Bool) {
        XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        launch(arguments: ["-uiTestIPadWorkspace"], dark: false)
        XCTAssertTrue(app.buttons["Match"].waitForExistence(timeout: 10))
        if landscape {
            XCUIDevice.shared.orientation = .portrait
            XCUIDevice.shared.orientation = .landscapeLeft
            let rotation = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height },
                object: app
            )
            XCTAssertEqual(XCTWaiter.wait(for: [rotation], timeout: 10), .completed)
        }
        let window = applicationWindowFrame(in: app)
        var referenceTitleTop: CGFloat?
        var referenceCenteredContentMinX: CGFloat?
        var referenceContentTop: CGFloat?
        for section in ["Match", "Settings", "Tracks"] {
            app.buttons[section].firstMatch.tap()
            let header = app.staticTexts.matching(identifier: "workspace.page-header")
                .matching(NSPredicate(format: "enabled == true")).firstMatch
            let title = section == "Tracks"
                ? app.staticTexts["tracks.workspace-title"].firstMatch
                : header
            let content = app.descendants(matching: .any).matching(identifier: section == "Tracks"
                ? "tracks.calendar-card" : "workspace.page-content")
                .matching(NSPredicate(format: "enabled == true")).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            XCTAssertTrue(content.waitForExistence(timeout: 5))
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "Aligned \(section) \(landscape ? "landscape" : "portrait")"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTAssertEqual(app.frame.width > app.frame.height, landscape)
            if let referenceTitleTop {
                XCTAssertEqual(title.frame.minY, referenceTitleTop, accuracy: 1, section)
            } else { referenceTitleTop = title.frame.minY }
            if section != "Tracks" {
                XCTAssertLessThanOrEqual(content.frame.width, 681, section)
                XCTAssertEqual(content.frame.midX, window.midX, accuracy: 2, section)
                XCTAssertEqual(title.frame.midX, window.midX, accuracy: 2, section)
                XCTAssertEqual(title.frame.midX, content.frame.midX, accuracy: 2, section)
                if let referenceCenteredContentMinX {
                    XCTAssertEqual(content.frame.minX, referenceCenteredContentMinX, accuracy: 1, section)
                } else { referenceCenteredContentMinX = content.frame.minX }
            } else {
                XCTAssertEqual(content.frame.minX, title.frame.minX, accuracy: 1, section)
            }
            if let referenceContentTop {
                XCTAssertEqual(content.frame.minY, referenceContentTop, accuracy: 1, section)
            } else { referenceContentTop = content.frame.minY }
        }
    }

    func testIndependentWorkspacePagesLight() throws {
        try verifyIndependentPages(dark: false)
    }

    func testIndependentWorkspacePagesDark() throws {
        try verifyIndependentPages(dark: true)
    }

    func testPersistentWorkspaceLight() throws {
        try verifyPersistentWorkspace(dark: false)
    }

    func testPersistentWorkspaceDark() throws {
        try verifyPersistentWorkspace(dark: true)
    }

    func testPersistentWorkspaceLandscapeLight() throws {
        try verifyPersistentWorkspace(dark: false, landscape: true)
    }

    func testPersistentWorkspaceLandscapeDark() throws {
        try verifyPersistentWorkspace(dark: true, landscape: true)
    }

    private func launch(arguments: [String], dark: Bool) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US", "-locationRecordingEnabled", "NO",
            "-automaticGPXExportEnabled", "NO"
        ] + arguments
        if dark { app.launchArguments.append("-uiTestWorkspaceDarkAppearance") }
        app.launch()
    }

    private func verifyIndependentPages(dark: Bool) throws {
        for (page, arguments, control) in [
            ("Photos", ["-uiTestWorkspacePhotos"], "Photos"),
            ("Settings", ["-uiTestWorkspaceSettings"], "Camera Time")
        ] {
            launch(arguments: arguments, dark: dark)
            if page == "Photos" {
                XCTAssertTrue(app.buttons[control].waitForExistence(timeout: 10))
            } else {
                XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
                    format: "label BEGINSWITH %@", control
                )).firstMatch.waitForExistence(timeout: 10))
            }
            try assertBottomCanvas(dark: dark, name: "\(page) portrait")
            app.terminate()
        }
    }

    private func verifyPersistentWorkspace(dark: Bool, landscape: Bool = false) throws {
        launch(arguments: ["-uiTestIPadWorkspace"], dark: dark)
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        if landscape {
            // Windowed iPad simulator sessions can ignore device rotation.
            // Report unavailable coverage rather than label portrait as landscape.
            XCUIDevice.shared.orientation = .landscapeLeft
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
                app.frame.width > app.frame.height
            }, object: app)
            guard XCTWaiter.wait(for: [rotated], timeout: 5) == .completed else {
                throw XCTSkip("The simulator kept a portrait window after device rotation")
            }
        }
        let orientation = landscape ? "landscape" : "portrait"
        for section in ["Match", "Settings", "Tracks", "Match"] {
            app.buttons[section].firstMatch.tap()
            XCTAssertEqual(app.frame.width > app.frame.height, landscape,
                           "Every page must retain the requested orientation")
            try assertBottomCanvas(dark: dark, name: "Persistent \(section) \(orientation)")
            XCTAssertEqual(app.alerts.count, 0)
        }
    }

    private func assertBottomCanvas(dark: Bool, name: String) throws {
        let (image, frame, scaleX, scaleY) = try captureValidatedScreen(
            "\(name) \(dark ? "dark" : "light") bottom safe area"
        )
        let color = UIColor.systemGroupedBackground.resolvedColor(with:
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        let expected = [red, green, blue].map { Int(($0 * 255).rounded()) }
        // Sample the actual 16-point trailing gutter. Proportions of a wide
        // window land inside full-width cards, not in its canvas gutter.
        for trailingInset: CGFloat in [6, 8, 10] {
            let pixel = try XCTUnwrap(image.cropping(to: CGRect(
                x: (frame.maxX - trailingInset) * scaleX,
                y: (frame.maxY - 8) * scaleY, width: 1, height: 1
            )))
            var rgba = [UInt8](repeating: 0, count: 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(
                    data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            for channel in 0..<3 {
                XCTAssertEqual(Int(rgba[channel]), expected[channel], accuracy: 3,
                               "\(name): bottom safe area must match the workspace canvas")
            }
        }
    }

    private func captureValidatedScreen(
        _ name: String
    ) throws -> (CGImage, CGRect, CGFloat, CGFloat) {
        // app.screenshot() can crop with portrait coordinates after a live
        // iPad rotation. Capture the display, then normalize UIImage's image
        // orientation before mapping screen points into its pixel buffer.
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let source = screenshot.image
        let sourcePixels = try XCTUnwrap(source.cgImage)
        let swapsAxes: Bool
        switch source.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            swapsAxes = true
        default:
            swapsAxes = false
        }
        let pixelSize = CGSize(
            width: swapsAxes ? sourcePixels.height : sourcePixels.width,
            height: swapsAxes ? sourcePixels.width : sourcePixels.height
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let normalized = UIGraphicsImageRenderer(size: pixelSize, format: format)
            .image { _ in source.draw(in: CGRect(origin: .zero, size: pixelSize)) }
        let image = try XCTUnwrap(normalized.cgImage)
        let frame = app.frame
        let window = app.windows.firstMatch
        XCTAssertTrue(window.exists)
        let windowFrame = window.frame
        // These fixtures require a full-screen window. Reject letterboxing or
        // mismatched geometry rather than testing black padding outside it.
        XCTAssertEqual(frame.minX, 0, accuracy: 1)
        XCTAssertEqual(frame.minY, 0, accuracy: 1)
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertEqual(windowFrame.minX, frame.minX, accuracy: 1)
        XCTAssertEqual(windowFrame.minY, frame.minY, accuracy: 1)
        XCTAssertEqual(windowFrame.width, frame.width, accuracy: 1)
        XCTAssertEqual(windowFrame.height, frame.height, accuracy: 1)
        let scaleX = CGFloat(image.width) / frame.width
        let scaleY = CGFloat(image.height) / frame.height
        XCTAssertEqual(scaleX, scaleY, accuracy: 0.01,
                       "The normalized display image must match the window's orientation and bounds")
        let geometry = XCTAttachment(string:
            "app=\(frame) window=\(windowFrame) sourceOrientation=\(source.imageOrientation.rawValue) normalizedPixels=\(image.width)x\(image.height) scaleX=\(scaleX) scaleY=\(scaleY)"
        )
        geometry.name = "\(name) capture geometry"
        geometry.lifetime = .keepAlways
        add(geometry)
        return (image, frame, scaleX, scaleY)
    }
}

/// Exercise the real iPhone tab/navigation containers, where a list-only
/// fixture cannot detect white bands above and below the grouped canvas.
final class TracksPageBackgroundUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                          "iPad uses its separately tested persistent workspace")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testLightTracksCanvasContinuesThroughBothSafeAreasAfterTabChanges() throws {
        launch(dark: false)
        try assertGroupedSafeAreas(dark: false, name: "Light tracks initial")

        let selectedDay = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "track-calendar-day-", "September 1, 2026"
        )).firstMatch
        XCTAssertTrue(selectedDay.waitForExistence(timeout: 5))
        selectedDay.tap()
        XCTAssertTrue(app.navigationBars["Sep 1, 2026"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["workspace.sync"].exists)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)
        app.navigationBars.buttons.firstMatch.tap()

        for title in ["Location", "Match", "Settings", "Tracks"] {
            let tab = app.tabBars.buttons[title].firstMatch
            XCTAssertTrue(tab.waitForExistence(timeout: 5))
            XCTAssertTrue(tab.isHittable)
            tab.tap()
            XCTAssertTrue(tab.isSelected)
            XCTAssertEqual(app.buttons.matching(identifier: "workspace.sync").count,
                           title == "Tracks" ? 1 : 0, title)
            if title == "Match" {
                let actions = app.descendants(matching: .any)["photos.track-source-actions"].firstMatch
                let importer = actions.buttons["photos.import-gpx"].firstMatch
                let exporter = actions.buttons["photos.export-gpx"].firstMatch
                for button in [importer, exporter] {
                    XCTAssertTrue(button.waitForExistence(timeout: 5))
                    XCTAssertTrue(button.isHittable)
                    XCTAssertTrue(button.isEnabled)
                    XCTAssertGreaterThanOrEqual(button.frame.height + 0.01, 44)
                }
                XCTAssertEqual(app.buttons.matching(identifier: "photos.import-gpx").count, 1)
                XCTAssertEqual(app.buttons.matching(identifier: "photos.export-gpx").count, 1)
                XCTAssertEqual(importer.frame.midY, exporter.frame.midY, accuracy: 1)
                XCTAssertLessThan(importer.frame.maxX, exporter.frame.minX)
                XCTAssertTrue((exporter.value as? String ?? "").contains("September 1, 2026"))
                exporter.tap()
                let filename = app.textFields.matching(NSPredicate(
                    format: "value CONTAINS %@", "ShutterMap-Sep 1, 2026"
                )).firstMatch
                let filenameAppeared = filename.waitForExistence(timeout: 10)
                attachGPXExportAccessibility(in: app)
                XCTAssertTrue(filenameAppeared,
                              "Match must export the date chosen on Tracks")
                dismissGPXExportSheet(in: app, filename: filename, exporter: exporter)
            }
        }
        assertTracksControlsReachable()
        XCTAssertTrue(selectedDay.isSelected,
                      "Changing tabs and cancelling export must preserve the selected calendar day")
        try assertGroupedSafeAreas(dark: false, name: "Light tracks after tab changes")
    }

    func testDarkTracksCanvasContinuesThroughBothSafeAreas() throws {
        launch(dark: true)
        try assertGroupedSafeAreas(dark: true, name: "Dark tracks initial")
    }

    func testTracksSyncCanPauseThenRetryWithoutOpeningGPXImporter() {
        launch(dark: false, syncFlag: "-uiTestWorkspaceSyncSlow")
        awaitSyncValue("Synced")
        let sync = app.buttons["workspace.sync"].firstMatch
        sync.tap()
        awaitSyncValue("Syncing…")
        XCTAssertEqual(sync.label, "Pause This Sync")
        XCTAssertTrue(sync.isEnabled)
        sync.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap()
        let paused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "NOT (value BEGINSWITH %@)", "Syncing…"), object: sync
        )
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["Browse"].exists, "Pausing must not open the GPX importer")
        if app.alerts.firstMatch.waitForExistence(timeout: 1) {
            app.alerts.buttons["OK"].tap()
        }
        sync.tap()
        awaitSyncValue("Synced")
        XCTAssertEqual(sync.label, "Sync Now")
        XCTAssertEqual(app.buttons.matching(identifier: "workspace.sync").count, 1)
    }

    func testTracksSyncFailureCanRetryToNormal() {
        launch(dark: true, syncFlag: "-uiTestWorkspaceSyncFailure")
        let sync = app.buttons["workspace.sync"].firstMatch
        let retry = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Retry Sync"), object: sync
        )
        XCTAssertEqual(XCTWaiter.wait(for: [retry], timeout: 10), .completed)
        XCTAssertTrue(sync.isEnabled)
        XCTAssertTrue(sync.isHittable)
        sync.tap()
        awaitSyncValue("Synced")
        XCTAssertEqual(sync.label, "Sync Now")
        XCTAssertEqual(app.alerts.count, 0)
    }

    private func awaitSyncValue(_ value: String) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value),
            object: app.buttons["workspace.sync"].firstMatch
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed)
    }

    private func launch(dark: Bool, syncFlag: String? = nil) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs",
            "-ShutterMapUITestSection", "tracks", "-skipProductIntroduction",
            "-uiTestSettingsLifetime", "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US", "-locationRecordingEnabled", "NO",
            "-automaticGPXExportEnabled", "NO"
        ]
        if let syncFlag {
            app.launchArguments += ["-uiTestIPadWorkspace", syncFlag]
        }
        if dark { app.launchArguments.append("-uiTestWorkspaceDarkAppearance") }
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 8),
                      "The fixture must include the actual iPhone TabView")
        assertTracksControlsReachable()
    }

    private func assertTracksControlsReachable() {
        let calendar = app.descendants(matching: .any)["track-calendar-region"].firstMatch
        XCTAssertTrue(calendar.waitForExistence(timeout: 8))
        XCTAssertTrue(calendar.isHittable)
        for title in ["Import GPX", "Share GPX", "Export GPX"] {
            XCTAssertFalse(app.buttons[title].exists,
                           "Tracks must expose Sync alone; GPX file actions belong on Match")
        }
        let sync = app.buttons["workspace.sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertTrue(sync.isHittable)
        XCTAssertEqual(app.buttons.matching(identifier: "workspace.sync").count, 1)
        XCTAssertGreaterThanOrEqual(sync.frame.width, 44)
        XCTAssertGreaterThanOrEqual(sync.frame.height, 44)
        XCTAssertEqual(sync.frame.width, sync.frame.height, accuracy: 1,
                       "The sync touch target must remain square; the glass outline is verified separately")
        XCTAssertLessThan(sync.frame.maxY, app.frame.minY + 190)
        XCTAssertFalse(app.descendants(matching: .any)["tracks.sync-status"].exists)
        XCTAssertEqual(app.alerts.count, 0)
        assertMobileCalendarHasNoPagingButtons(in: app)
        XCTAssertEqual(app.frame.maxX - sync.frame.maxX, 26, accuracy: 1,
                       "Sync retains the calendar card's corner inset within the page margin")
    }

    private func assertGroupedSafeAreas(dark: Bool, name: String) throws {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "\(name) real tab and navigation background"
        attachment.lifetime = .keepAlways
        add(attachment)

        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.height) / app.frame.height
        let background = UIColor.systemGroupedBackground.resolvedColor(with:
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        XCTAssertTrue(background.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        let expected = [red, green, blue].map { Int(($0 * 255).rounded()) }
        // The top samples avoid the status text, left-aligned large title,
        // and trailing import button. Bottom samples avoid the home indicator,
        // tab items and the strongest part of the floating bar's shadow.
        // Simulator screenshots contain the rectangular canvas at the edges.
        // Do not sample white cards.
        let samples: [(String, CGFloat, CGFloat)] = [
            ("top left", 0.46, 100), ("top center", 0.50, 100),
            ("top right", 0.54, 100),
            ("bottom left", 0.02, app.frame.height - 8),
            ("bottom right", 0.98, app.frame.height - 8)
        ]
        for (position, fraction, y) in samples {
            let pixel = try XCTUnwrap(image.cropping(to: CGRect(
                x: (CGFloat(image.width) * fraction).rounded(.down),
                y: (y * scale).rounded(.down), width: 1, height: 1
            )))
            var rgba = [UInt8](repeating: 0, count: 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(
                    data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            for channel in 0..<3 {
                // The native glass bar slightly shades the surrounding canvas;
                // a white safe-area band still differs by more than this limit.
                XCTAssertEqual(Int(rgba[channel]), expected[channel],
                               accuracy: position.hasPrefix("bottom") ? 5 : 3,
                               "\(name): \(position) must match the shared neutral canvas")
            }
        }
    }
}

/// Inspect icons and labels without changing preferences or starting location.
final class DashboardAppearanceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The recording dashboard is an iPhone page.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testEnglishDashboardRowsRemainVisible() {
        verifyDashboard(chinese: false)
    }

    func testChineseDarkDashboardRowsRemainVisible() {
        verifyDashboard(chinese: true, dark: true)
    }

    func testEnglishLargeTextDashboardRowsRemainVisible() {
        verifyDashboard(chinese: false, largeText: true)
    }

    func testChineseLargeTextDashboardRowsRemainVisible() {
        verifyDashboard(chinese: true, largeText: true)
    }

    func testChineseTimeUnitPopoverFitsItsChoices() {
        verifyCompactTimeUnitChoices(chinese: true)
    }

    func testEnglishLargeTextTimeUnitPopoverFitsItsChoices() {
        verifyCompactTimeUnitChoices(chinese: false, largeText: true)
    }

    func testInactiveRecordingDurationRemainsSelectable() {
        verifyDashboard(chinese: false)
        let duration = app.textFields["dashboard.recording-duration"]
        let unit = app.buttons["dashboard.recording-duration-unit"]
        XCTAssertTrue(duration.exists)
        XCTAssertTrue(duration.isEnabled)
        XCTAssertTrue(duration.isHittable)
        XCTAssertTrue(unit.exists)
        unit.tap()
        let minutes = app.buttons["Minutes"]
        XCTAssertTrue(minutes.waitForExistence(timeout: 5))
        minutes.tap()
        // The padded edge must focus the field just like its visible digits.
        duration.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        duration.typeText("90")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "90"), object: duration
        )], timeout: 5), .completed)
        let done = app.buttons["dashboard.recording-duration-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertEqual(duration.value as? String, "90")
        unit.tap()
        let hours = app.buttons["Hours"]
        XCTAssertTrue(hours.waitForExistence(timeout: 5))
        hours.tap()
        XCTAssertEqual(duration.value as? String, "1.5",
            "Selecting a display unit must convert the value without changing its duration.")
        // Merely opening the input must preserve its value. Re-entering must
        // select the complete decimal value again for direct replacement.
        app.staticTexts["Recording Duration"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(duration.value as? String, "1.5")
        done.tap()
        XCTAssertEqual(duration.value as? String, "1.5")
        duration.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        duration.typeText("2")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "2"), object: duration
        )], timeout: 5), .completed,
            "Re-entering the time must replace the complete saved value without deleting it first.")
        done.tap()
        XCTAssertEqual(duration.value as? String, "2")
        XCTAssertEqual(app.switches["dashboard.continuousRecording-toggle"].value as? String, "0")
        XCTAssertEqual(app.alerts.count, 0)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Continuous duration input and unit selector"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testInactiveTimeInputsConvertMinutesAndHoursIndependently() throws {
        verifyDashboard(chinese: false)
        let rows = [
            (identifier: "dashboard.stationary-interval", mode: "lowPower", minutes: "90", hours: "1.5"),
            (identifier: "dashboard.gpx-interval", mode: "timedLocation", minutes: "150", hours: "2.5"),
            (identifier: "dashboard.recording-duration", mode: "continuousRecording", minutes: "45", hours: "0.75")
        ]
        let scroll = app.scrollViews.firstMatch.exists
            ? app.scrollViews.firstMatch : app.collectionViews.firstMatch

        func reveal(_ element: XCUIElement) {
            // verifyDashboard finishes at the last card. Previously visited
            // rows may now be above the viewport or absent from a lazy stack.
            if !element.exists {
                for _ in 0..<6 {
                    scroll.swipeDown()
                    if element.exists { break }
                }
            }
            for _ in 0..<12 {
                if element.exists && element.isHittable
                    && element.frame.minY >= scroll.frame.minY + 4
                    && element.frame.maxY <= scroll.frame.maxY - 4 { return }
                let towardTop = element.exists && element.frame.minY < scroll.frame.minY + 4
                scroll.coordinate(withNormalizedOffset: CGVector(
                    dx: 0.93, dy: towardTop ? 0.32 : 0.78
                )).press(forDuration: 0.1, thenDragTo: scroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.93, dy: towardTop ? 0.78 : 0.32)
                ))
            }
            XCTAssertTrue(element.exists && element.isHittable,
                          "The inactive time control must remain reachable: \(element.identifier)")
        }

        func assertValue(_ field: XCUIElement, equals value: String) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value), object: field
            )], timeout: 5), .completed,
                "The displayed time must retain its own value: \(field.identifier)")
        }

        func selectUnit(_ label: String, for identifier: String) {
            let picker = app.buttons[identifier + "-unit"].firstMatch
            reveal(picker)
            XCTAssertTrue(picker.isEnabled)
            picker.tap()
            let popover = app.otherElements[identifier + "-unit-popover"].firstMatch
            XCTAssertTrue(popover.waitForExistence(timeout: 5))
            XCTAssertLessThanOrEqual(popover.frame.width, 180,
                                     "Two short unit choices must not open a wide menu")
            for option in ["Minutes", "Hours"] {
                XCTAssertTrue(app.buttons[option].firstMatch.waitForExistence(timeout: 5))
            }
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@", "Seconds"
            )).firstMatch.exists, "The time-unit menu must expose only minutes and hours")
            app.buttons[label].firstMatch.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: popover
            )], timeout: 5), .completed, "Choosing a unit must close its popover")
        }

        func enter(_ value: String, for identifier: String) throws {
            let field = app.textFields[identifier].firstMatch
            reveal(field)
            XCTAssertTrue(field.isEnabled, "A mode does not need to run before its time can be edited")
            let current = try XCTUnwrap(field.value as? String)
            // Exercise the entire input target, including its padded edge.
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            assertValue(field, equals: current)
            field.typeText(value)
            assertValue(field, equals: value)
            let done = app.buttons[identifier + "-done"].firstMatch
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in done.exists && done.isHittable },
                object: done
            )], timeout: 5), .completed, "Done must become hittable after the keyboard settles")
            done.tap()
            func assertCommittedState(_ succeeded: Bool, _ message: String) -> Bool {
                guard succeeded else {
                    let attachment = XCTAttachment(screenshot: app.screenshot())
                    attachment.name = "\(identifier) completion failure"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    let actualValue = field.value as? String ?? "<unavailable>"
                    XCTFail("\(message); field=\(identifier), expected=\(value), actual=\(actualValue)")
                    return false
                }
                return true
            }
            // Each bounded wait observes one remote property. A slow keyboard
            // query must not consume the wait for the separate Done element.
            guard assertCommittedState(done.waitForNonExistence(timeout: 15),
                                       "Done must disappear after committing the value") else { return }
            let keyboard = app.keyboards.firstMatch
            guard assertCommittedState(keyboard.waitForNonExistence(timeout: 15),
                                       "Done must dismiss the keyboard") else { return }
            let retainedValue = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value), object: field
            )], timeout: 15)
            _ = assertCommittedState(retainedValue == .completed,
                                     "The committed time must retain its own value")
        }

        var expectedValues: [String: String] = [:]
        for row in rows {
            let field = app.textFields[row.identifier].firstMatch
            reveal(field)
            expectedValues[row.identifier] = try XCTUnwrap(field.value as? String)
        }

        func assertIndependentValuesAndInactiveModes() {
            for row in rows {
                let field = app.textFields[row.identifier].firstMatch
                reveal(field)
                XCTAssertTrue(field.isEnabled)
                if let expected = expectedValues[row.identifier] {
                    assertValue(field, equals: expected)
                } else {
                    XCTFail("Missing expected time value for \(row.identifier)")
                }
                let mode = app.switches["dashboard.\(row.mode)-toggle"].firstMatch
                XCTAssertTrue(mode.exists)
                XCTAssertEqual(mode.value as? String, "0",
                               "Editing a time value or unit must not start \(row.mode)")
            }
            XCTAssertEqual(app.alerts.count, 0,
                           "Editing inactive time settings must not request location or purchases")
        }

        assertIndependentValuesAndInactiveModes()
        for row in rows {
            selectUnit("Minutes", for: row.identifier)
            try enter(row.minutes, for: row.identifier)
            expectedValues[row.identifier] = row.minutes
            assertIndependentValuesAndInactiveModes()
        }
        for row in rows {
            selectUnit("Hours", for: row.identifier)
            expectedValues[row.identifier] = row.hours
            assertIndependentValuesAndInactiveModes()
        }
        for row in rows {
            selectUnit("Minutes", for: row.identifier)
            expectedValues[row.identifier] = row.minutes
            assertIndependentValuesAndInactiveModes()
        }
    }

    private func verifyCompactTimeUnitChoices(chinese: Bool, largeText: Bool = false) {
        verifyDashboard(chinese: chinese, largeText: largeText)
        let identifier = "dashboard.recording-duration"
        let trigger = app.buttons[identifier + "-unit"].firstMatch
        let scroll = app.scrollViews.firstMatch.exists
            ? app.scrollViews.firstMatch : app.collectionViews.firstMatch
        for _ in 0..<8 {
            if trigger.exists && trigger.isHittable { break }
            scroll.swipeDown()
        }
        XCTAssertTrue(trigger.isHittable)
        trigger.tap()
        let popover = app.otherElements[identifier + "-unit-popover"].firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        XCTAssertEqual(popover.buttons.count, 2)
        XCTAssertLessThanOrEqual(popover.frame.width, largeText ? app.frame.width - 24 : 180)
        if !largeText { XCTAssertLessThanOrEqual(popover.frame.height, 140) }
        XCTAssertGreaterThanOrEqual(popover.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(popover.frame.maxX, app.frame.maxX)
        for choice in ["minutes", "hours"] {
            let option = app.buttons[identifier + "-unit-" + choice].firstMatch
            XCTAssertTrue(option.exists && option.isHittable)
            XCTAssertGreaterThanOrEqual(option.frame.height + 0.01, 44)
            if largeText {
                XCTAssertGreaterThan(option.frame.height, 44,
                                     "The popover must inherit accessibility text sizing")
            }
        }
        XCTAssertEqual(app.sheets.count, 0, "Choosing units must remain a small anchored popover")
        XCTAssertEqual(app.alerts.count, 0)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Compact time units \(chinese ? "Chinese" : "English") \(largeText ? "AX5" : "normal")"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons[identifier + "-unit-minutes"].tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: popover
        )], timeout: 5), .completed)
        XCTAssertEqual(trigger.value as? String, chinese ? "分钟" : "Minutes")

        // Dismissing without a selection must preserve the chosen unit and value.
        let field = app.textFields[identifier].firstMatch
        let value = field.value as? String
        trigger.tap()
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.12)).tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: popover
        )], timeout: 5), .completed)
        XCTAssertEqual(trigger.value as? String, chinese ? "分钟" : "Minutes")
        XCTAssertEqual(field.value as? String, value)
    }

    private func verifyDashboard(chinese: Bool, dark: Bool = false, largeText: Bool = false) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestDashboard",
            "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO",
            "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
            "-AppleLocale", chinese ? "zh_CN" : "en_US"
        ]
        if UIDevice.current.userInterfaceIdiom == .pad {
            app.launchArguments.append("-uiTestWorkspaceDashboard")
        }
        if dark { app.launchArguments.append("-uiTestWorkspaceDarkAppearance") }
        if largeText { app.launchArguments.append("-uiTestCalendarAccessibilitySize") }
        app.launch()

        let scroll = app.scrollViews.firstMatch.exists
            ? app.scrollViews.firstMatch : app.collectionViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        let labels = chinese
            ? ["全天候低功耗", "静止记录间隔", "定时定位", "定位间隔", "连续记录", "记录时长", "手动更新 GPX"]
            : ["Low Power", "Stationary Interval", "Scheduled Location", "Location Interval", "Continuous", "Recording Duration", "Update GPX Now"]
        for label in labels {
            let element = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@", label, label + ","
            )).firstMatch
            for _ in 0..<12 {
                if element.exists && scroll.frame.intersects(element.frame)
                    && element.frame.minY >= scroll.frame.minY
                    && element.frame.maxY <= scroll.frame.maxY { break }
                scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.78))
                    .press(forDuration: 0.1, thenDragTo: scroll.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.93, dy: 0.32)
                    ))
            }
            XCTAssertTrue(element.exists, label)
            XCTAssertGreaterThan(element.frame.width, 0, label)
            XCTAssertGreaterThanOrEqual(element.frame.minX, scroll.frame.minX - 2, label)
            XCTAssertLessThanOrEqual(element.frame.maxX, scroll.frame.maxX + 2, label)
            XCTAssertTrue(scroll.frame.intersects(element.frame), label)
            if !largeText, let index = labels.firstIndex(of: label), [0, 2, 4].contains(index) {
                let mode = ["lowPower", "timedLocation", "continuousRecording"][index / 2]
                let title = app.staticTexts[label].firstMatch
                let toggle = app.switches["dashboard.\(mode)-toggle"].firstMatch
                let help = app.buttons["dashboard.help.\(mode)"].firstMatch
                XCTAssertTrue(title.exists && toggle.exists && help.exists, label)
                XCTAssertEqual(title.frame.midY, toggle.frame.midY, accuracy: 1,
                               "\(label): the switch must stay beside its title at ordinary text sizes")
                XCTAssertEqual(help.frame.midY, toggle.frame.midY, accuracy: 1,
                               "\(label): help and switch must share the same row")
                XCTAssertLessThanOrEqual(title.frame.maxX, help.frame.minX + 1,
                                         "\(label): the title must not overlap help")
                XCTAssertLessThanOrEqual(help.frame.maxX, toggle.frame.minX + 1,
                                         "\(label): help must not overlap the switch")
                XCTAssertTrue(toggle.isHittable && help.isHittable, label)
            }
            if !largeText, let index = labels.firstIndex(of: label), [1, 3, 5].contains(index) {
                let identifiers = [
                    "dashboard.stationary-interval", "dashboard.gpx-interval",
                    "dashboard.recording-duration"
                ]
                let identifier = identifiers[(index - 1) / 2]
                let title = app.staticTexts[label].firstMatch
                let field = app.textFields[identifier].firstMatch
                let unit = app.buttons[identifier + "-unit"].firstMatch
                XCTAssertTrue(title.exists && field.exists && unit.exists, label)
                let inline = abs(title.frame.midY - field.frame.midY) <= 1
                if chinese {
                    XCTAssertTrue(inline,
                                  "\(label): ordinary Chinese time rows must remain on one line")
                }
                XCTAssertEqual(field.frame.midY, unit.frame.midY, accuracy: 1,
                               "\(label): the value and unit must share the same row")
                if inline {
                    XCTAssertLessThanOrEqual(title.frame.maxX, field.frame.minX + 1, label)
                } else {
                    // Longer localized labels use the existing adaptive row.
                    XCTAssertLessThanOrEqual(title.frame.maxY, field.frame.minY + 1, label)
                }
                XCTAssertLessThanOrEqual(field.frame.maxX, unit.frame.minX + 1, label)
                XCTAssertTrue(field.isHittable && unit.isHittable, label)
            }
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Dashboard \(label) \(dark ? "dark" : "light") \(largeText ? "AX5" : "normal")"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        XCTAssertEqual(app.alerts.count, 0, "Visual inspection must not request location or purchases")
    }
}

/// Appearance and isolated-fixture checks of actual workspace content. These
/// tests never import media, request permissions, contact CloudKit, or buy items.
/// Screenshots support visual inspection; geometry alone cannot prove contrast.
final class WorkspaceAppearanceUITests: XCTestCase {
    private enum GPXCleanupFixture: String {
        case generatedFiles = "-uiTestGPXCleanup"
        case conflictingDailyFile = "-uiTestGPXCleanupNameConflict"
    }

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testPhotosEnglishLightKeepsSourcesAndMetadataReachable() {
        launch(page: "Photos")
        assertPhotoControls(chinese: false, screenshotPrefix: "Photos English light")
    }

    func testStandalonePhotosEnglishLightKeepsSourcesAndMetadataReachable() {
        launch(page: "Photos", standalone: true)
        assertPhotoControls(chinese: false, screenshotPrefix: "Standalone photos English light")
    }

    func testPhotosChineseDarkAccessibilityKeepsSourcesAndMetadataReachable() {
        launch(page: "Photos", chinese: true, dark: true, accessibilitySize: true)
        assertPhotoControls(chinese: true, screenshotPrefix: "Photos Chinese dark AX5")
    }

    func testSettingsEnglishDarkKeepsAllSectionsReachable() {
        launch(page: "Settings", dark: true)
        assertSettingsControls(chinese: false, screenshotPrefix: "Settings English dark")
    }

    func testSettingsChineseLightKeepsAllSectionsReachable() {
        launch(page: "Settings", chinese: true)
        assertSettingsControls(chinese: true, screenshotPrefix: "Settings Chinese light")
    }

    func testGPXCleanupChineseShowsGroupingAndKeepsFilesOnCancel() {
        verifyGPXCleanup(chinese: true)
    }

    func testGPXCleanupEnglishShowsGroupingAndKeepsFilesOnCancel() {
        verifyGPXCleanup(chinese: false)
    }

    func testGPXCleanupKeepsConflictingDailyFileInBothLanguages() {
        for chinese in [true, false] {
            launch(page: "Settings", chinese: chinese, standalone: true, gpxCleanup: .conflictingDailyFile)
            let button = app.buttons[chinese ? "清理其他分组的 GPX 文件" : "Remove GPX Files Grouped Differently"]
            assertReachable(button)
            button.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 15))
            let preserved = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                        chinese ? "ShutterMap 归档" : "ShutterMap archive",
                                        chinese ? "已保留" : "was kept")
            XCTAssertTrue(alert.staticTexts.matching(preserved).firstMatch.exists)
            XCTAssertFalse(app.buttons[chinese ? "删除 1 个 GPX 文件" : "Delete 1 GPX File"].exists)
            saveScreenshot("GPX protected file " + (chinese ? "Chinese" : "English"))
            alert.buttons.firstMatch.tap()
            app.terminate()
        }
    }

    private func verifyGPXCleanup(chinese: Bool) {
        launch(page: "Settings", chinese: chinese, dark: !chinese, standalone: true, gpxCleanup: .generatedFiles)
        let cleanup = app.buttons[chinese ? "清理其他分组的 GPX 文件" : "Remove GPX Files Grouped Differently"]
        assertReachable(cleanup)
        let language = chinese ? "Chinese" : "English"
        saveScreenshot("GPX cleanup \(language) settings")

        let deletion = app.buttons[chinese ? "删除 1 个 GPX 文件" : "Delete 1 GPX File"]
        let filenames = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "ShutterMap.gpx"))
        cleanup.tap()
        XCTAssertTrue(deletion.waitForExistence(timeout: 15))
        XCTAssertTrue(filenames.firstMatch.exists)
        saveScreenshot("GPX cleanup \(language) confirmation")
        let cancel = app.buttons[chinese ? "取消" : "Cancel"]
        if cancel.exists {
            cancel.tap()
        } else {
            // iOS can present this confirmation as a popover with tap-outside dismissal.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.09)).tap()
        }
        XCTAssertTrue(deletion.waitForNonExistence(timeout: 5))
        cleanup.tap()
        XCTAssertTrue(deletion.waitForExistence(timeout: 10))
        XCTAssertTrue(filenames.firstMatch.exists, "Cancelling must keep the generated GPX file.")
        deletion.tap()
        let result = app.alerts.firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let success = chinese ? "已删除其他分组的 1 个 GPX 文件" : "Deleted 1 GPX file from another grouping"
        XCTAssertTrue(result.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", success)).firstMatch.exists)
        result.buttons.firstMatch.tap()
        cleanup.tap()
        let empty = chinese ? "其他分组中没有需要清理的 GPX 文件。" : "There are no GPX files from other groupings to remove."
        XCTAssertTrue(app.alerts.staticTexts[empty].waitForExistence(timeout: 10))
    }

    func testIPadSettingsUsesCenteredSingleColumnLayout() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad,
                          "This check requires the native iPad workspace")
        launch(page: "Settings")
        let window = applicationWindowFrame(in: app)
        let header = app.staticTexts["workspace.page-header"].firstMatch
        let content = app.descendants(matching: .any)
            .matching(identifier: "workspace.page-content").firstMatch
        let matching = app.buttons["settings.matchRange"].firstMatch
        let mapDisplay = app.buttons["settings.mapDisplay"].firstMatch
        let storage = app.buttons["settings.storageMode"].firstMatch
        let gpx = app.buttons["settings.gpxGrouping"].firstMatch
        for control in [header, content, matching, mapDisplay, storage, gpx] {
            XCTAssertTrue(control.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(control.frame.width, 0)
            XCTAssertGreaterThan(control.frame.height, 0)
        }
        XCTAssertLessThanOrEqual(content.frame.width, 681,
                                 "iPad Settings should use the centered iOS readable form width")
        XCTAssertEqual(content.frame.midX, window.midX, accuracy: 2,
                       "iPad Settings column should be horizontally centered")
        XCTAssertEqual(header.frame.midX, content.frame.midX, accuracy: 2,
                       "iPad Settings header should be horizontally centered with the column")
        for control in [matching, mapDisplay, storage, gpx] {
            assertReachable(control)
            XCTAssertGreaterThanOrEqual(control.frame.minX, content.frame.minX - 1)
            XCTAssertLessThanOrEqual(control.frame.maxX, content.frame.maxX + 1)
        }
        XCTAssertLessThanOrEqual(matching.frame.maxY, mapDisplay.frame.minY)
        XCTAssertLessThanOrEqual(mapDisplay.frame.maxY, storage.frame.minY)
        XCTAssertLessThanOrEqual(storage.frame.maxY, gpx.frame.minY)
        saveScreenshot("iPad settings centered single column")
    }

    func testEnglishAccessibilitySettingsMenusStayInsidePage() {
        launch(page: "Settings", accessibilitySize: true, standalone: true)
        for identifier in ["settings.matchRange", "settings.mapDisplay"] {
            let menu = app.buttons[identifier].firstMatch
            assertReachable(menu)
            let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
            XCTAssertGreaterThanOrEqual(menu.frame.minX, viewport.minX + 16)
            XCTAssertLessThanOrEqual(menu.frame.maxX, viewport.maxX - 16,
                                     "The entire menu label must fit inside its card")
        }
        saveScreenshot("English AX5 settings menus fit their cards")
    }

    func testEnglishLargestStandardTextMetadataControlsStayInsidePage() {
        launch(page: "Photos", standalone: true, largestStandardText: true)
        for (name, label) in zip(
            ["author", "email", "website", "copyright"],
            ["Include Author", "Include Email", "Include Website", "Include Copyright"]
        ) {
            let toggle = app.switches[label].firstMatch
            assertReachable(toggle)
            let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
            XCTAssertGreaterThanOrEqual(toggle.frame.minX, viewport.minX + 16)
            XCTAssertLessThanOrEqual(toggle.frame.maxX, viewport.maxX - 16)
            let field = app.textFields["metadata.\(name)"].firstMatch
            assertReachable(field)
            XCTAssertGreaterThanOrEqual(field.frame.minX, viewport.minX + 16)
            XCTAssertLessThanOrEqual(field.frame.maxX, viewport.maxX - 16)
        }
        saveScreenshot("English XXXL metadata fields and switches fit their cards")
    }

    func testStandaloneSettingsMenusKeepMatchingRangeAndGPXGroupingIndependent() {
        // This fixture owns an isolated settings suite and bypasses the app's
        // GPX export observer. Changing these menus must only update its values.
        launch(page: "Settings", chinese: true, standalone: true)
        let matchRange = app.buttons["settings.matchRange"].firstMatch
        let gpxGrouping = app.buttons["settings.gpxGrouping"].firstMatch
        assertReachable(matchRange)
        assertReachable(gpxGrouping)
        let originalRange = matchRange.value as? String
        let originalGrouping = gpxGrouping.value as? String
        XCTAssertNotNil(originalRange)
        XCTAssertNotNil(originalGrouping)
        let selectedRange = originalRange == "前后 3 小时" ? "前后 4 小时" : "前后 3 小时"
        let selectedGrouping = originalGrouping == "每月一个" ? "每周一个" : "每月一个"

        matchRange.tap()
        let rangeOption = app.buttons[selectedRange].firstMatch
        XCTAssertTrue(rangeOption.waitForExistence(timeout: 5))
        XCTAssertTrue(rangeOption.isHittable)
        saveScreenshot("Settings matching range menu")
        rangeOption.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", selectedRange), object: matchRange
        )], timeout: 5), .completed)
        XCTAssertEqual(gpxGrouping.value as? String, originalGrouping,
                       "Selecting a matching range must not change GPX organization")

        assertReachable(gpxGrouping)
        gpxGrouping.tap()
        let groupingOption = app.buttons[selectedGrouping].firstMatch
        XCTAssertTrue(groupingOption.waitForExistence(timeout: 5))
        XCTAssertTrue(groupingOption.isHittable)
        saveScreenshot("Settings GPX grouping menu")
        groupingOption.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", selectedGrouping), object: gpxGrouping
        )], timeout: 5), .completed)
        XCTAssertEqual(matchRange.value as? String, selectedRange,
                       "Selecting GPX organization must preserve the chosen matching range")
        XCTAssertEqual(gpxGrouping.value as? String, selectedGrouping)
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("Settings independent menu selections")
    }

    func testStandaloneSettingsHelpButtonsPresentAnchoredPopovers() {
        launch(page: "Settings", chinese: true, standalone: true)
        let cameraTime = app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", "相机时间"
        )).firstMatch
        assertReachable(cameraTime)
        cameraTime.tap()
        let cameraNavigation = app.navigationBars["相机时间"]
        XCTAssertTrue(cameraNavigation.waitForExistence(timeout: 5))
        assertHelpPopover(
            buttonLabel: "了解时钟校正", title: "时钟校正",
            bodyContains: "相机时间慢了用正值",
            screenshotName: "Settings clock correction anchored help"
        )
        cameraNavigation.buttons.firstMatch.tap()
        XCTAssertTrue(cameraTime.waitForExistence(timeout: 5))

        for (button, title, message) in [
            ("了解照片匹配设置", "匹配范围", "范围内没有记录，就不匹配"),
            ("了解地图显示", "地图显示", "保存的 GPS 坐标不变"),
            ("了解地点保存位置", "地点保存位置", "本机与 iCloud：地点同时保存在当前设备和 iCloud"),
            ("了解 GPX 文件保存方式", "GPX 文件保存方式", "按日、周、月分别生成文件")
        ] {
            assertHelpPopover(
                buttonLabel: button, title: title, bodyContains: message,
                screenshotName: "Standalone settings \(title) anchored help"
            )
        }
        assertHelpPopover(
            buttonLabel: "了解 iCloud 同步", title: "iCloud 同步",
            bodyContains: "GPX 文件",
            alsoContains: ["仅本机", "写入信息", "不会自动删除"],
            screenshotName: "Standalone settings iCloud 同步 anchored help"
        )
    }

    func testStandalonePhotosHelpButtonsPresentAnchoredPopovers() {
        // The existing selection fixture exposes output options without reading
        // media or executing a metadata/export operation.
        launch(page: "Photos", chinese: true, standalone: true, photoLayoutSelected: true)
        for (button, title, message) in [
            ("了解地点匹配", "地点匹配", "查找最接近拍摄时间的地点"),
            ("了解清除信息", "清除信息", "单独清除位置信息，也可以清除写入信息（作者、邮箱、网址和版权）。选择“全部清除”"),
            ("了解输出方式", "输出方式", "另存一份，保留原件"),
            ("了解写入信息", "写入信息", "开启后写入对应信息，关闭则不写入")
        ] {
            assertHelpPopover(
                buttonLabel: button, title: title, bodyContains: message,
                screenshotName: "Standalone photos \(title) anchored help"
            )
        }
    }

    func testStandalonePhotosAccessibilityHelpRemainsScrollableAndDismissible() {
        launch(page: "Photos", chinese: true, dark: true, accessibilitySize: true, standalone: true)
        assertHelpPopover(
            buttonLabel: "了解写入信息", title: "写入信息",
            bodyContains: "开启后写入对应信息，关闭则不写入",
            screenshotName: "Standalone photos metadata help Chinese dark AX5"
        )
        launch(page: "Settings", chinese: true, dark: true, accessibilitySize: true, standalone: true)
        assertHelpPopover(
            buttonLabel: "了解 iCloud 同步", title: "iCloud 同步",
            bodyContains: "GPX 文件", alsoContains: ["仅本机", "写入信息", "不会自动删除"],
            screenshotName: "Standalone iCloud help Chinese dark AX5", scrollBody: true
        )
    }

    func testWorkspaceEnglishPhotosHelpHasReadableDismissButton() {
        launch(page: "Photos", photoLayoutSelected: true)
        for (button, title, message) in [
            ("About Location Matching", "Location Matching", "closest to the capture time in saved records or imported GPX"),
            ("About Clearing Information", "Clear Information", "Remove Location clears the location. Clear Written Metadata removes the author, email, website, and copyright. Clear Both"),
            ("About Output", "Output", "keeps the original"),
            ("About Metadata", "Metadata", "Enabled fields are written; disabled fields are not")
        ] {
            assertHelpPopover(
                buttonLabel: button, title: title, bodyContains: message,
                screenshotName: "Workspace English \(title) help"
            )
        }
    }

    func testWorkspaceEnglishSettingsHelpHasReadableDismissButton() {
        launch(page: "Settings")
        for (button, title, message) in [
            ("About Photo Matching", "Matching Range", "No record in range means no match"),
            ("About Map Display", "Map Display", "Saved GPS coordinates stay unchanged"),
            ("About Location Storage", "Location Storage", "This Device & iCloud: keeps locations on this device and in iCloud"),
            ("About GPX File Organization", "GPX File Organization", "Create separate files for each day, week, or month")
        ] {
            assertHelpPopover(
                buttonLabel: button, title: title, bodyContains: message,
                screenshotName: "Workspace English \(title) help"
            )
        }
        assertHelpPopover(
            buttonLabel: "About iCloud Sync", title: "iCloud Sync",
            bodyContains: "GPX files",
            alsoContains: [
                "On This Device",
                "photo metadata",
                "not deleted automatically"
            ],
            screenshotName: "Workspace English iCloud Sync help"
        )
    }

    private func assertHelpPopover(
        buttonLabel: String,
        title: String,
        bodyContains: String,
        alsoContains: [String] = [],
        screenshotName: String,
        scrollBody: Bool = false
    ) {
        let help = app.buttons[buttonLabel].firstMatch
        assertReachable(help)
        help.tap()
        let popover = app.descendants(matching: .any)["help.popover"].firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        XCTAssertEqual(app.alerts.count, 0, "Information buttons must open the shared popover")
        let heading = app.staticTexts["help.title"].firstMatch
        let message = app.staticTexts["help.message"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        XCTAssertEqual(heading.label, title)
        XCTAssertTrue(message.waitForExistence(timeout: 3))
        XCTAssertTrue(message.label.localizedCaseInsensitiveContains(bodyContains),
                      "The requested topic's explanation must remain intact")
        for phrase in alsoContains {
            XCTAssertTrue(
                message.label.localizedCaseInsensitiveContains(phrase),
                "The help text must explain \(phrase)"
            )
        }
        let dismiss = app.buttons["help.dismiss"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 3))
        // AX frame subtraction can return 43.99999999999994 for a 44 pt button.
        XCTAssertGreaterThanOrEqual(dismiss.frame.width + 0.01, 88, "A short OK label must still provide a comfortable button")
        XCTAssertGreaterThanOrEqual(dismiss.frame.height + 0.01, 44, "Help dismissal must retain a full touch target")
        XCTAssertEqual(dismiss.label, title.unicodeScalars.contains(where: { $0.value > 0x2E80 }) ? "好" : "OK")
        saveScreenshot(screenshotName)
        XCTAssertTrue(dismiss.isHittable, "The close action must remain reachable at the current text size")

        if scrollBody {
            let bodyScroll = popover.scrollViews.firstMatch
            if ProcessInfo.processInfo.environment["SHUTTERMAP_SYSTEM_AX5_HELP_FIXTURE"] == "1" {
                XCTAssertTrue(bodyScroll.exists,
                              "The system AX5 fixture must exercise the overflowing scroll candidate")
            }
            if bodyScroll.exists {
                XCTAssertTrue(bodyScroll.isHittable, "The overflowing explanation must use a visible scroll area")
                let scrollingMessage = bodyScroll.staticTexts["help.message"].firstMatch
                XCTAssertTrue(scrollingMessage.exists)
                XCTAssertGreaterThan(scrollingMessage.frame.height, bodyScroll.frame.height,
                                     "This case must exercise an explanation that actually overflows")
                let originalMessageTop = scrollingMessage.frame.minY
                bodyScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                    .press(forDuration: 0.1, thenDragTo: bodyScroll.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)
                    ))
                XCTAssertLessThan(scrollingMessage.frame.minY, originalMessageTop - 1,
                                  "Dragging the visible body must move the explanation")
                XCTAssertTrue(message.exists)
                XCTAssertTrue(dismiss.isHittable, "Scrolling a long explanation must not hide its close action")
                saveScreenshot("\(screenshotName) body scrolled")
            } else {
                let visiblePopover = popover.frame.intersection(app.frame)
                let messageFrame = message.frame
                XCTAssertGreaterThan(messageFrame.width, 0)
                XCTAssertGreaterThan(messageFrame.height, 0)
                XCTAssertTrue(visiblePopover.contains(messageFrame),
                              "A fitting explanation must remain completely visible")
                XCTAssertLessThanOrEqual(messageFrame.maxY, dismiss.frame.minY,
                                         "The close action must not cover the explanation")
                XCTAssertTrue(message.isHittable, "The complete explanation must remain reachable")
                XCTAssertTrue(dismiss.isHittable, "A fitting explanation must retain its close action")
            }
        }

        dismiss.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: popover
        )], timeout: 5), .completed)
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testStandaloneICloudRowAlignsWithStorageAndGPXRows() {
        launch(page: "Settings", chinese: true, standalone: true, cloudStatusFixture: true)
        let cloud = app.staticTexts["iCloud"].firstMatch
        let gpx = app.staticTexts["GPX 文件"].firstMatch
        // The storage title intentionally stays hidden from VoiceOver because
        // its menu already announces it. Compare visible titles and the actual
        // storage row's help/value controls instead of a hidden sizing label.
        for element in [cloud, gpx] { assertReachable(element) }
        XCTAssertEqual(cloud.frame.minX, gpx.frame.minX, accuracy: 1)
        let cloudHelp = app.buttons["了解 iCloud 同步"].firstMatch
        let storageHelp = app.buttons["了解地点保存位置"].firstMatch
        XCTAssertEqual(cloudHelp.frame.midX, storageHelp.frame.midX, accuracy: 1)
        let action = app.buttons["settings.cloudRefresh"].firstMatch
        XCTAssertEqual(action.frame.maxX, app.buttons["settings.storageMode"].firstMatch.frame.maxX, accuracy: 1)
        XCTAssertEqual(action.frame.maxX, app.buttons["settings.gpxGrouping"].firstMatch.frame.maxX, accuracy: 1)
        saveScreenshot("Settings iCloud aligned columns")
    }

    func testLocalOnlyIgnoresSlowCloudFixtureWithoutProgressOrAlert() {
        launch(page: "Settings", chinese: true, standalone: true,
               cloudStatusFixture: true, cloudSlowProgress: true)
        let action = app.buttons["settings.cloudRefresh"].firstMatch
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "不同步"), object: action
        )], timeout: 10), .completed)
        XCTAssertFalse(action.isEnabled)
        XCTAssertFalse(app.staticTexts["settings.cloudFailureReason"].exists)
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("Settings local-only ignores slow cloud fixture")
    }

    func testStandaloneLocalOnlyShowsDisabledSyncOff() {
        verifyLocalOnlySettingsCloudStatus(chinese: true, startsWithFailure: false)
    }

    func testWorkspaceLocalOnlyIgnoresMetadataFailureAndShowsDisabledSyncOff() {
        verifyLocalOnlySettingsCloudStatus(chinese: false, startsWithFailure: true)
    }

    private func verifyLocalOnlySettingsCloudStatus(chinese: Bool, startsWithFailure: Bool) {
        launch(
            page: "Settings", chinese: chinese, dark: !chinese, standalone: !startsWithFailure,
            cloudStatusFixture: true, cloudStartsWithFailure: startsWithFailure
        )
        let cloudButton = app.buttons["settings.cloudRefresh"].firstMatch
        let title = app.staticTexts["iCloud"].firstMatch
        assertReachable(title)
        assertReachable(cloudButton, interactive: false)
        let localOnlyLabel = chinese ? "不同步" : "Sync Off"
        let initialPredicate = NSPredicate(format: "label == %@", localOnlyLabel)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: initialPredicate, object: cloudButton
        )], timeout: 10), .completed)
        XCTAssertEqual(app.buttons.matching(identifier: "settings.cloudRefresh").count, 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "iCloud")).count, 0,
                       "The left iCloud title is static; the status on the right is the action")
        if abs(title.frame.midY - cloudButton.frame.midY) <= 2 {
            XCTAssertGreaterThan(cloudButton.frame.minX, title.frame.maxX)
        } else {
            // Long localized titles use the shared row's narrow-width fallback.
            // The action stays below and to the right without overlapping text.
            XCTAssertGreaterThan(cloudButton.frame.minY, title.frame.maxY)
            XCTAssertGreaterThan(cloudButton.frame.minX, title.frame.minX)
        }
        XCTAssertFalse(cloudButton.isEnabled)
        XCTAssertEqual(app.alerts.count, 0)
        let prefix = "Settings iCloud \(startsWithFailure ? "workspace English dark" : "standalone Chinese light")"
        XCTAssertFalse(app.staticTexts["settings.cloudFailureReason"].exists)
        XCTAssertTrue(app.buttons["settings.gpxGrouping"].firstMatch.isEnabled,
                      "Local GPX file organization remains editable")
        saveScreenshot("\(prefix) local-only sync disabled")
    }

    func testStandaloneSettingsLockedAccessHasOneInlineRestoreAction() {
        launch(page: "Settings", chinese: true, standalone: true)
        assertInlineSettingsRestore()
        XCTAssertFalse(app.staticTexts["已永久解锁"].exists)
        assertReachable(app.buttons["试用与购买"])
        saveScreenshot("Standalone settings locked access with inline restoration")
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testStandaloneSettingsLifetimeAccessHasNoRedundantRestoreRow() {
        launch(page: "Settings", chinese: true, standalone: true, lifetimePurchase: true)
        let fullAccess = app.staticTexts["完整功能"].firstMatch
        assertReachable(fullAccess)
        let unlocked = app.staticTexts["已永久解锁"].firstMatch
        assertReachable(unlocked)
        XCTAssertEqual(fullAccess.frame.midY, unlocked.frame.midY, accuracy: 2)
        XCTAssertFalse(app.buttons["purchase.restore"].exists)
        XCTAssertFalse(app.buttons["恢复购买"].exists)
        XCTAssertFalse(app.buttons["试用与购买"].exists)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        assertReachable(app.buttons["productIntroductionButton"])
        saveScreenshot("Standalone settings permanently unlocked single access row")
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testStandaloneSettingsVerifiedLifetimeIsNeverBlockedByOldInstallationFailure() {
        launch(page: "Settings", chinese: true, standalone: true, rejectedInstallation: true)
        assertReachable(app.staticTexts["已永久解锁"].firstMatch)
        XCTAssertFalse(app.buttons["purchase.retryVerification"].exists)
        XCTAssertFalse(app.staticTexts["安装来源验证失败"].exists)
        saveScreenshot("Verified purchase no longer has an installation failure gate")
    }

    private func assertInlineSettingsRestore(statusLabel: String? = nil) {
        let fullAccess = app.staticTexts["完整功能"].firstMatch
        assertReachable(fullAccess)
        let restore = app.buttons["purchase.restore"].firstMatch
        assertReachable(restore)
        XCTAssertEqual(restore.label, "恢复购买")
        XCTAssertTrue(restore.isEnabled)
        XCTAssertEqual(app.buttons.matching(identifier: "purchase.restore").count, 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "恢复购买")).count, 1)
        let titleFrame: CGRect
        if let statusLabel {
            let status = app.staticTexts[statusLabel].firstMatch
            assertReachable(status)
            titleFrame = fullAccess.frame.union(status.frame)
        } else {
            titleFrame = fullAccess.frame
        }
        XCTAssertEqual(titleFrame.midY, restore.frame.midY, accuracy: 2,
                       "Restoration belongs on the Full Access row")
        XCTAssertGreaterThan(restore.frame.minX, fullAccess.frame.maxX)
    }

    private func launch(
        page: String,
        chinese: Bool = false,
        dark: Bool = false,
        accessibilitySize: Bool = false,
        standalone: Bool = false,
        lifetimePurchase: Bool = false,
        rejectedInstallation: Bool = false,
        cloudStatusFixture: Bool = false,
        cloudStartsWithFailure: Bool = false,
        cloudSlowProgress: Bool = false,
        photoLayoutSelected: Bool = false,
        largestStandardText: Bool = false,
        gpxCleanup: GPXCleanupFixture? = nil
    ) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestWorkspace\(page)",
            "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
            "-AppleLocale", chinese ? "zh_CN" : "en_US"
        ]
        if dark { app.launchArguments.append("-uiTestWorkspaceDarkAppearance") }
        if accessibilitySize { app.launchArguments.append("-uiTestCalendarAccessibilitySize") }
        if largestStandardText { app.launchArguments.append("-uiTestLargestStandardText") }
        if standalone { app.launchArguments.append("-uiTestStandalone\(page)") }
        if lifetimePurchase { app.launchArguments.append("-uiTestSettingsLifetime") }
        if let gpxCleanup { app.launchArguments.append(gpxCleanup.rawValue) }
        if rejectedInstallation { app.launchArguments.append("-uiTestSettingsLifetimeRejected") }
        if cloudStatusFixture { app.launchArguments.append("-uiTestSettingsCloudStatus") }
        if cloudStartsWithFailure { app.launchArguments.append("-uiTestSettingsCloudFailure") }
        if cloudSlowProgress { app.launchArguments.append("-uiTestSettingsSlowProgress") }
        if photoLayoutSelected { app.launchArguments.append("-uiTestPhotoLayoutSelected") }
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()
        XCTAssertTrue(scrollView.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["tracks.page-scroll"].exists,
                       "Appearance tests must not silently fall back to the calendar fixture")
        if page == "Photos" {
            if !standalone {
                XCTAssertTrue(app.buttons[chinese ? "照片" : "Photos"].firstMatch
                    .waitForExistence(timeout: 5))
            }
        } else if !standalone {
            // Verify a real Settings control. SwiftUI may merge the lazy card
            // group into its containing page's accessibility node.
            XCTAssertTrue(app.buttons.matching(NSPredicate(
                format: "label BEGINSWITH %@ AND value != nil",
                chinese ? "匹配范围" : "Matching Range"
            )).firstMatch
                .waitForExistence(timeout: 5))
        } else {
            XCTAssertTrue(app.navigationBars[chinese ? "设置" : "Settings"]
                .waitForExistence(timeout: 5))
        }
    }

    private func assertPhotoControls(chinese: Bool, screenshotPrefix: String) {
        assertReachable(app.buttons[chinese ? "照片" : "Photos"])
        assertReachable(app.buttons[chinese ? "文件" : "Files"])
        assertReachable(app.buttons["photos.import-gpx"])
        assertReachable(app.buttons["photos.export-gpx"])
        saveScreenshot("\(screenshotPrefix) source cards")

        let metadataHeader = app.staticTexts["photos.metadata-header"].firstMatch
        assertReachable(metadataHeader)
        XCTAssertFalse(app.buttons["photos.metadata-toggle"].exists,
                       "Metadata must not expose a disclosure button")
        XCTAssertEqual(metadataHeader.label, chinese ? "写入信息" : "Metadata",
                       "The static title must not repeat the metadata field names")
        XCTAssertFalse(["Expanded", "Collapsed", "已展开", "已折叠"]
            .contains(metadataHeader.value as? String ?? ""))
        assertReachable(app.buttons[chinese ? "了解写入信息" : "About Metadata"].firstMatch)
        metadataHeader.tap()
        for field in ["author", "email", "website", "copyright"] {
            assertReachable(app.textFields["metadata.\(field)"])
        }
        saveScreenshot("\(screenshotPrefix) metadata card")
        XCTAssertFalse(app.descendants(matching: .any)["photo-results-detail-toggle"].exists,
                       "An empty media selection must not introduce a stale results card")
    }

    private func assertSettingsControls(chinese: Bool, screenshotPrefix: String) {
        let cameraTime = app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", chinese ? "相机时间" : "Camera Time"
        )).firstMatch
        assertReachable(cameraTime)
        let originalCameraTime = cameraTime.label
        // The whole row, including the blank middle, must remain a native
        // navigation target after adopting plain, semantic-color styling.
        cameraTime.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let cameraNavigation = app.navigationBars[chinese ? "相机时间" : "Camera Time"]
        XCTAssertTrue(cameraNavigation.waitForExistence(timeout: 5))
        saveScreenshot("\(screenshotPrefix) camera navigation from row center")
        cameraNavigation.buttons.firstMatch.tap()
        XCTAssertTrue(cameraTime.waitForExistence(timeout: 5))
        XCTAssertEqual(cameraTime.label, originalCameraTime)
        // Native menu pickers expose their title and explicit accessibility
        // label together. Require a value to distinguish the actual picker
        // from a heading or the adjacent help button.
        assertReachable(app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND value != nil",
            chinese ? "匹配范围" : "Matching Range"
        )).firstMatch)
        saveScreenshot("\(screenshotPrefix) matching card")
        assertReachable(app.descendants(matching: .any)["settings.storageMode"])
        assertReachable(app.descendants(matching: .any)["settings.cloudRefresh"], interactive: false)
        assertReachable(app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@ AND value != nil",
            chinese ? "GPX 文件保存方式" : "GPX File Organization"
        )).firstMatch)
        assertReachable(app.buttons[chinese ? "清理其他分组的 GPX 文件" : "Remove GPX Files Grouped Differently"])
        saveScreenshot("\(screenshotPrefix) storage card")
        assertReachable(app.staticTexts[chinese ? "完整功能" : "Full Access"])
        assertReachable(app.buttons[chinese ? "恢复购买" : "Restore Purchases"])
        assertReachable(app.buttons["productIntroductionButton"])
        saveScreenshot("\(screenshotPrefix) purchase and about cards")
    }

    private var scrollView: XCUIElement {
        app.scrollViews.firstMatch.exists ? app.scrollViews.firstMatch : app.collectionViews.firstMatch
    }

    private func assertReachable(
        _ element: XCUIElement,
        interactive: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // Lazy stacks may instantiate a row only after it enters the viewport.
        // Work top to bottom, using only drags on the page, never the controls.
        for _ in 0..<12 {
            if element.exists && (!interactive || element.isHittable) { break }
            scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.78))
                .press(forDuration: 0.1, thenDragTo: scrollView.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.01, dy: 0.3)
                ))
        }
        guard element.exists else {
            saveDiagnosticState("Missing workspace control")
            XCTFail("Missing workspace control: \(element)", file: file, line: line)
            return
        }
        if interactive {
            let isHittable = element.isHittable
            if !isHittable { saveDiagnosticState("Unreachable workspace control") }
            XCTAssertTrue(isHittable, "Unreachable workspace control: \(element)", file: file, line: line)
        }
        let viewport = scrollView.frame.intersection(app.frame)
        XCTAssertGreaterThan(element.frame.width, 0, file: file, line: line)
        XCTAssertGreaterThan(element.frame.height, 0, file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.minX, viewport.minX - 2, file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxX, viewport.maxX + 2, file: file, line: line)
        XCTAssertTrue(viewport.intersects(element.frame), file: file, line: line)
    }

    private func saveScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func saveDiagnosticState(_ name: String) {
        saveScreenshot(name)
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = "\(name) accessibility tree"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Opt-in simulator integration uses only assets identified by the app's test
/// fixture. Native confirmations are observed and matched explicitly; unrelated
/// permission dialogs and alerts are never approved by this driver.
final class PhotoLibraryBatchIntegrationUITests: XCTestCase {
    func testSimulatorBatchLibraryReplacementAndUndoNativeConfirmations() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Batch PhotoKit transactions require an isolated simulator library")
        #endif
        continueAfterFailure = false
        let app = XCUIApplication()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["-uiTestPhotoLibraryBatch", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["SHUTTERMAP_BATCH_PHOTOS_INTEGRATION"] = "1"
        let seedPrefix = ProcessInfo.processInfo.environment["SHUTTERMAP_BATCH_PHOTOS_IMPORT_PREFIX"]
        if let seedPrefix, !seedPrefix.isEmpty {
            app.launchEnvironment["SHUTTERMAP_BATCH_PHOTOS_IMPORT_PREFIX"] = seedPrefix
        }
        for key in ["SHUTTERMAP_BATCH_PHOTOS_CLEANUP_ASSET_UUIDS", "SHUTTERMAP_BATCH_PHOTOS_CLEANUP_ALBUM_UUIDS"] {
            if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
                app.launchEnvironment[key] = value
            }
        }
        let expectedPhases = ["replacement", "undo", "mixed-replacement", "mixed-undo", "cleanup"]
        let confirmationOrder = ["authorization", "import", "initial-edit"] + expectedPhases
        var counts = Dictionary(uniqueKeysWithValues: confirmationOrder.map { ($0, 0) })
        var confirmations: [String] = []
        var events: [String] = []
        let started = Date()
        func record(_ message: String) {
            events.append(String(format: "%.3fs %@", Date().timeIntervalSince(started), message))
        }
        func screenshot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let receiptElement = app.staticTexts["photo-library-batch.receipt"]
        defer {
            let rawReceipt = receiptElement.exists ? (receiptElement.value as? String ?? receiptElement.label) : "unavailable"
            let summary = confirmationOrder.map { "\($0)=\(counts[$0, default: 0])" }.joined(separator: " ")
            let evidence = XCTAttachment(string: (events + ["Native confirmations: " + summary,
                "Confirmation sequence: " + confirmations.joined(separator: " -> "),
                "Receipt: " + rawReceipt]).joined(separator: "\n"))
            evidence.name = "Photo library batch native-confirmation sequence and receipt"
            evidence.lifetime = .keepAlways
            add(evidence)
            app.terminate()
        }
        app.launch()
        let run = app.buttons["photo-library-batch.run"]
        XCTAssertTrue(run.waitForExistence(timeout: 15))
        XCTAssertTrue(run.isHittable)
        screenshot("Photo library batch integration-ready")
        run.tap()
        let phaseElement = app.staticTexts["photo-library-batch.phase"]
        let statusElement = app.staticTexts["photo-library-batch.status"]
        let resultElement = app.staticTexts["photo-library-batch.result"]
        var previousPhase = ""
        var acceptedVisibleSignature: String?
        var lastConfirmationAt = Date.distantPast
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            let phase = phaseElement.exists ? (phaseElement.value as? String ?? phaseElement.label) : previousPhase
            if !phase.isEmpty, phase != previousPhase {
                record("phase=" + phase)
                previousPhase = phase
            }
            var alert = app.alerts.firstMatch
            if !alert.exists { alert = springboard.alerts.firstMatch }
            if alert.exists {
                // Let the previous dialog finish dismissing before inspecting
                // another phase; never tap the same still-visible alert twice.
                if Date().timeIntervalSince(lastConfirmationAt) < 1 {
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                // Native dialogs can rebuild their text children during a
                // transition. Read one modal snapshot instead of stale indexes.
                let description = alert.debugDescription
                let delete = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Delete", "删除"] as NSArray)).firstMatch
                let allowModification = alert.buttons.matching(NSPredicate(format: "label IN %@",
                    ["Allow Changes", "Allow", "允许", "允许更改", "允许修改"] as NSArray)).firstMatch
                let identifiesShutterMap = description.localizedCaseInsensitiveContains("ShutterMap")
                let describesDeletion = description.localizedCaseInsensitiveContains("delete") || description.contains("删除")
                let describesModification = description.localizedCaseInsensitiveContains("modify")
                    || description.localizedCaseInsensitiveContains("make changes")
                    || description.contains("修改") || description.contains("更改")
                let describesPhotos = description.localizedCaseInsensitiveContains("photo")
                    || description.localizedCaseInsensitiveContains("video")
                    || description.contains("照片") || description.contains("视频")
                let fullAccess = alert.buttons.matching(NSPredicate(format: "label IN %@",
                    ["Allow Full Access", "允许完全访问"] as NSArray)).firstMatch
                if phase == "authorization", identifiesShutterMap, describesPhotos,
                   description.localizedCaseInsensitiveContains("access") || description.contains("访问"),
                   fullAccess.exists, fullAccess.isHittable {
                    counts[phase, default: 0] += 1
                    confirmations.append(phase)
                    record("Approved this isolated fixture's initial full Photos authorization")
                    screenshot("Photo library batch initial Photos authorization")
                    fullAccess.tap()
                    lastConfirmationAt = Date()
                    continue
                }
                let describesCleanupAlbum = phase == "cleanup"
                    && (description.localizedCaseInsensitiveContains("album") || description.contains("相册"))
                let isDeletion = expectedPhases.contains(phase) && describesDeletion
                    && (describesPhotos || describesCleanupAlbum) && delete.exists
                let isInitialModification = ["import", "initial-edit"].contains(phase)
                    && describesModification && describesPhotos && allowModification.exists
                let action = isDeletion ? delete : allowModification
                guard identifiesShutterMap, isDeletion || isInitialModification, action.isHittable else {
                    record("Refused unrelated or unrecognized alert in phase \(phase): \(description)")
                    screenshot("Photo library batch unrecognized alert-not approved")
                    XCTFail("Only ShutterMap deletion or fixture-initialization modification confirmations can be approved: \(description)")
                    return
                }
                let signature = phase + "\n" + description + "\n" + action.label
                if acceptedVisibleSignature == signature {
                    if Date().timeIntervalSince(lastConfirmationAt) < 15 {
                        Thread.sleep(forTimeInterval: 0.2)
                        continue
                    }
                    screenshot("Photo library batch repeated or undismissed native dialog")
                    XCTFail("The native dialog did not dismiss or an identical second confirmation blocked phase \(phase)")
                    return
                }
                counts[phase, default: 0] += 1
                confirmations.append(phase)
                record("Approved native \(isDeletion ? "deletion" : "initial modification") phase=\(phase) count=\(counts[phase, default: 0]) text=\(description)")
                screenshot("Photo library batch native confirmation-\(phase)-\(counts[phase, default: 0])")
                action.tap()
                lastConfirmationAt = Date()
                acceptedVisibleSignature = signature
                continue
            }
            acceptedVisibleSignature = nil
            let status = statusElement.exists ? (statusElement.value as? String ?? statusElement.label) : ""
            if status == "PASS" || status == "FAIL" {
                record("status=" + status)
                break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        screenshot("Photo library batch integration-final result")
        XCTAssertTrue(statusElement.exists)
        XCTAssertEqual(statusElement.value as? String ?? statusElement.label, "PASS",
                       resultElement.exists ? resultElement.label : "No batch result before the 300-second deadline")
        let result = try XCTUnwrap(resultElement.exists ? resultElement.label : nil)
        for field in ["replacementMembers=2", "undoMembers=2", "mixedServiceMembers=3", "mixedUndoMembers=3",
                      "sharedAlbumOrder=preserved", "cleanup=passed"] {
            XCTAssertTrue(result.contains(field), "The real PhotoKit fixture must verify \(field): \(result)")
        }
        let rawReceipt = try XCTUnwrap(receiptElement.value as? String)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawReceipt.utf8)) as? [String: Any])
        for (field, expected) in [("replacementMembers", 2), ("undoMembers", 2),
                                  ("mixedServiceMembers", 3), ("mixedUndoMembers", 3)] {
            XCTAssertEqual((receipt[field] as? NSNumber)?.intValue, expected)
        }
        XCTAssertEqual(receipt["sharedAlbumOrder"] as? Bool, true)
        XCTAssertEqual(receipt["cleanupPassed"] as? Bool, true)
        for phase in expectedPhases where phase != "cleanup" {
            XCTAssertLessThanOrEqual(counts[phase, default: 0], 1,
                "A single fixture batch must not require repeated native confirmations: \(phase)")
        }
        let observedOrder = confirmations.compactMap { confirmationOrder.firstIndex(of: $0) }
        XCTAssertEqual(observedOrder, observedOrder.sorted(), "Native confirmations must follow the fixture's transaction order")
        let externallyImported = receipt["assetSource"] as? String == "user-imported"
            || receipt["externallyImported"] as? Bool == true
        record("assetSource=\(receipt["assetSource"] as? String ?? "unspecified") externallyImported=\(externallyImported)")
        if let seedPrefix, !seedPrefix.isEmpty {
            XCTAssertTrue(externallyImported, "A seeded run must confirm it used externally imported simulator assets")
        }
        if externallyImported {
            XCTAssertEqual(counts["replacement", default: 0], 1)
        }
        // Recreated assets belong to this app. The OS may omit undo/mixed
        // confirmations. Cleanup may confirm albums and assets separately;
        // these actual policy-dependent counts remain in the test evidence.
    }
}

/// Synthetic layout states exercise the real photo configuration/results views
/// without processing files, opening Photos, or changing production metadata.
/// Editable values use the fixture's isolated defaults with cloud access disabled.
/// Run this same class on iPhone and iPad to cover their workspace containers.
final class PhotoLayoutUITests: XCTestCase {
    private var app: XCUIApplication!
    private var isChinese = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testIPadWorkspaceUsesCenteredSingleColumnPhotoLayout() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad,
                          "This check requires the native iPad workspace")
        launch(state: "Selected")

        let window = applicationWindowFrame(in: app)
        let pageHeader = app.staticTexts["workspace.page-header"].firstMatch
        let pageContent = element("workspace.page-content")
        let source = element("photos.source-card")
        let processAction = app.buttons["photos.process-action"].firstMatch
        let tracks = element("photos.track-source-card")
        let header = app.staticTexts["photos.metadata-header"].firstMatch
        let author = app.textFields["metadata.author"].firstMatch
        for control in [pageHeader, pageContent, source, processAction, tracks] {
            XCTAssertTrue(control.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(control.frame.width, 0)
            XCTAssertGreaterThan(control.frame.height, 0)
        }
        XCTAssertFalse(element("photos.processing-card").exists,
                       "iPad Match follows iOS single-column cards with processing inside the source card")
        XCTAssertLessThanOrEqual(pageContent.frame.width, 681,
                                 "iPad Match should use the centered iOS readable form width")
        XCTAssertEqual(pageContent.frame.midX, window.midX, accuracy: 2,
                       "iPad Match column should be horizontally centered")
        XCTAssertEqual(pageHeader.frame.midX, pageContent.frame.midX, accuracy: 2,
                       "iPad Match header should be horizontally centered with the column")
        XCTAssertLessThanOrEqual(source.frame.maxY, tracks.frame.minY,
                                 "Media source card precedes matching locations in iOS single-column order")
        assertReachable(header, interactive: false)
        XCTAssertLessThanOrEqual(tracks.frame.maxY, header.frame.minY,
                                 "Metadata follows matching locations in iOS single-column order")
        saveScreenshot("iPad centered single column photo layout")

        for identifier in ["metadata.author", "metadata.email", "metadata.website", "metadata.copyright"] {
            let field = app.textFields[identifier].firstMatch
            assertReachable(field)
            XCTAssertTrue(field.isEnabled)
        }
        assertReachable(author)
        author.tap()
        let sampleAuthor = "iPad Single Column QA"
        author.typeText(sampleAuthor)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", sampleAuthor), object: author
        )], timeout: 5), .completed,
        "The centered single-column author field must accept and retain input")
        let done = app.buttons["metadata.done-editing"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 0"), object: app.keyboards
        )], timeout: 5), .completed)
        XCTAssertEqual(author.value as? String, sampleAuthor)
    }

    func testChineseReplacementNoticeContinueCancelAndRemember() {
        verifyReplacementNotice(chinese: true)
    }

    func testEnglishReplacementNoticeContinueCancelAndRemember() {
        verifyReplacementNotice(chinese: false)
    }

    func testSwitchingAwayDuringLibraryPreparationCancelsOnlyTheHiddenConfirmation() {
        let session = "shuttermap.ui.notice." + UUID().uuidString
        app.launchEnvironment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] = session
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
            "-skipProductIntroduction", "-ShutterMapUITestSection", "photos",
            "-uiTestDeferFirstReplacementNotice", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()

        let settings = app.buttons["Settings"].firstMatch
        let photos = app.buttons["Match"].firstMatch
        let preview = app.buttons["photos.replacement-notice.preview"].firstMatch
        let confirm = app.buttons["photos.replacement-notice.continue"].firstMatch
        func openPreview() {
            for _ in 0..<5 where !preview.isHittable { app.swipeUp() }
            XCTAssertTrue(preview.isHittable)
            preview.tap()
        }
        openPreview()
        XCTAssertTrue(app.staticTexts["Notice preparing"].waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(settings.isSelected)

        let finished = expectation(description: "Confirmation resolves while Settings is selected")
        var token: Int32 = 0
        XCTAssertEqual(notify_register_dispatch(session + ".finished", &token, .main) { _ in
            finished.fulfill()
        }, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        XCTAssertEqual(notify_post(session + ".prepare"), UInt32(NOTIFY_STATUS_OK))
        wait(for: [finished], timeout: 10)
        XCTAssertFalse(confirm.exists)
        XCTAssertTrue(photos.isHittable)
        photos.tap()
        XCTAssertTrue(app.staticTexts["Notice cancelled"].waitForExistence(timeout: 5))

        openPreview()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.isEnabled && confirm.isHittable)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Notice continued"].waitForExistence(timeout: 5))
    }

    func testEnglishAccessibilityReplacementNoticeKeepsActionsReachable() {
        app.launchEnvironment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] = UUID().uuidString
        launch(state: "Selected", accessibilitySize: true, standalone: true)
        let preview = app.buttons["photos.replacement-notice.preview"]
        assertReachable(preview)
        preview.tap()
        let cancel = app.buttons["photos.replacement-notice.cancel"]
        let confirm = app.buttons["photos.replacement-notice.continue"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        for action in [cancel, confirm] {
            XCTAssertTrue(action.isHittable)
            let viewport = applicationWindowFrame(in: app)
            XCTAssertGreaterThanOrEqual(action.frame.minX, viewport.minX)
            XCTAssertLessThanOrEqual(action.frame.maxX, viewport.maxX)
            XCTAssertLessThanOrEqual(action.frame.maxY, viewport.maxY)
        }
        saveScreenshot("English AX5 replacement explanation with reachable actions")
        let noticeScroll = app.scrollViews["photos.replacement-notice.scroll"]
        let skip = app.switches["photos.replacement-notice.skip"]
        for _ in 0..<16 {
            if skip.isHittable { break }
            noticeScroll.swipeUp()
        }
        XCTAssertTrue(skip.isHittable, "The full explanation must scroll to its preference")
        XCTAssertTrue(cancel.isHittable && confirm.isHittable,
                      "Reading the explanation must keep both actions available")
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Notice cancelled"].waitForExistence(timeout: 5))
    }

    func testChineseLibraryReplacementPreparationCanCancelAndCommitMustWait() {
        verifyLibraryReplacementProgress(chinese: true)
    }

    func testEnglishLibraryReplacementPreparationCanCancelAndCommitMustWait() {
        verifyLibraryReplacementProgress(chinese: false)
    }

    private func verifyLibraryReplacementProgress(chinese: Bool) {
        let session = UUID().uuidString
        app.launchEnvironment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] = session
        app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = session
        for phase in ["preparing", "committing"] {
            app.terminate()
            app.launchEnvironment["SHUTTERMAP_UI_LIBRARY_REPLACEMENT_PHASE"] = phase
            launch(state: "Selected", chinese: chinese,
                   standalone: UIDevice.current.userInterfaceIdiom != .pad)
            let progress = element("photos.library-replacement-progress")
            let cancel = app.buttons["photos.cancel-library-replacement"]
            let waitingLabel = chinese ? "整批替换进行中，请等待结果。"
                : "The batch replacement is in progress. Wait for the result."
            let waiting = app.staticTexts[waitingLabel]
            let phaseLabel = phase == "preparing"
                ? (chinese ? "正在准备图库替换 2/3…" : "Preparing library replacements 2/3…")
                : (chinese ? "正在替换整批图库项目（3）…" : "Replacing library batch (3)…")
            let phaseText = app.staticTexts[phaseLabel]
            assertReachable(phaseText, interactive: false)
            XCTAssertTrue(progress.exists)
            XCTAssertEqual(app.alerts.count, 0, "A synthetic phase must not request access to Photos")
            if phase == "preparing" {
                assertReachable(cancel)
                XCTAssertFalse(waiting.exists)
                saveScreenshot(chinese ? "图库替换-准备阶段可取消" : "Library replacement-preparation can cancel")
                cancel.tap()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "exists == false"), object: progress
                )], timeout: 5), .completed)
                XCTAssertFalse(phaseText.exists)
                XCTAssertFalse(cancel.exists)
            } else {
                XCTAssertFalse(cancel.exists, "A submitted batch must wait for its committed result")
                assertReachable(waiting, interactive: false)
                saveScreenshot(chinese ? "图库替换-整批提交等待结果" : "Library replacement-commit waits for result")
            }
        }
    }

    private func verifyReplacementNotice(chinese: Bool) {
        app.launchEnvironment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] = UUID().uuidString
        launch(state: "Selected", chinese: chinese, standalone: true)
        let preview = app.buttons["photos.replacement-notice.preview"]
        let title = app.staticTexts["photos.replacement-notice.title"]
        let confirm = app.buttons["photos.replacement-notice.continue"]
        let cancel = app.buttons["photos.replacement-notice.cancel"]
        let skip = app.switches["photos.replacement-notice.skip"]
        let skipLabel = chinese ? "以后不再显示本应用说明" : "Don’t show this app explanation again"
        let confirmationExplanation = chinese
            ? "仅关闭本应用说明；系统仍会对每批替换请求确认一次。"
            : "This only hides the app explanation. Each replacement batch still requires one system confirmation."
        func openNotice() {
            assertReachable(preview)
            preview.tap()
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            XCTAssertTrue(confirm.isHittable)
            XCTAssertTrue(cancel.isHittable)
            XCTAssertTrue(skip.label.contains(skipLabel))
            XCTAssertTrue(app.staticTexts[confirmationExplanation].exists,
                          "The preference must distinguish the app explanation from the system confirmation")
        }
        func selectSkipExplanation() {
            let noticeScroll = app.scrollViews["photos.replacement-notice.scroll"]
            for _ in 0..<12 {
                if skip.isHittable { break }
                noticeScroll.swipeUp()
            }
            XCTAssertTrue(skip.isHittable)
            let toggleControl = skip.switches.firstMatch
            if toggleControl.exists { toggleControl.tap() } else { skip.tap() }
            XCTAssertEqual(skip.value as? String, "1")
        }
        func waitForDismissal() {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: title
            )], timeout: 5), .completed)
        }
        openNotice()
        XCTAssertEqual(title.label, chinese ? "替换图库照片前" : "Before Replacing Library Photos")
        saveScreenshot(chinese ? "替换前提示-中文" : "Replacement notice-English")
        selectSkipExplanation()
        cancel.tap()
        waitForDismissal()
        XCTAssertTrue(app.staticTexts["Notice cancelled"].waitForExistence(timeout: 5))
        openNotice()
        XCTAssertEqual(skip.value as? String, "0",
                       "Cancelling must not persist the option to skip the app explanation")
        confirm.tap()
        waitForDismissal()
        XCTAssertTrue(app.staticTexts["Notice continued"].waitForExistence(timeout: 5))
        openNotice()
        selectSkipExplanation()
        saveScreenshot(chinese ? "替换前提示-不再显示本应用说明" : "Replacement notice-remember app explanation choice")
        confirm.tap()
        waitForDismissal()
        XCTAssertTrue(app.staticTexts["Notice continued"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        preview.tap()
        XCTAssertTrue(app.staticTexts["Notice continued"].waitForExistence(timeout: 5))
        XCTAssertFalse(title.exists)

        let photosArguments = app.launchArguments
        app.terminate()
        app.launchArguments = photosArguments.map {
            if $0 == "-uiTestWorkspacePhotos" { return "-uiTestWorkspaceSettings" }
            if $0 == "-uiTestStandalonePhotos" { return "-uiTestStandaloneSettings" }
            return $0
        }
        // iPhone uses the standalone Form; only iPad exposes workspace settings.
        if !chinese && UIDevice.current.userInterfaceIdiom == .pad {
            app.launchArguments.removeAll { $0 == "-uiTestStandaloneSettings" }
        }
        app.launch()
        XCTAssertTrue(scrollView.waitForExistence(timeout: 10))
        let restore = app.buttons["settings.restore-popup-prompts"].firstMatch
        for _ in 0..<12 {
            if restore.exists && restore.isHittable && applicationWindowFrame(in: app).contains(restore.frame) { break }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.78))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.92, dy: 0.3)
                ))
        }
        XCTAssertTrue(restore.exists && restore.isHittable && applicationWindowFrame(in: app).contains(restore.frame))
        XCTAssertTrue(restore.label.contains(chinese ? "重置照片替换提醒" : "Reset Photo Replacement Reminder"))
        saveScreenshot(chinese ? "设置底部-重置照片替换提醒" : "Settings bottom-Reset Photo Replacement Reminder")
        restore.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", chinese ? "已重置" : "Reset"),
            object: restore
        )], timeout: 5), .completed)
        XCTAssertEqual(app.alerts.count, 0)
        let accuracyReset = app.buttons["settings.reset-location-accuracy-notice"].firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertFalse(accuracyReset.exists)
        } else {
            assertReachable(accuracyReset)
            XCTAssertTrue(accuracyReset.label.contains(chinese
                ? "重置定位精度提醒" : "Reset Location Accuracy Reminder"))
            accuracyReset.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", chinese ? "已重置" : "Reset"),
                object: accuracyReset
            )], timeout: 5), .completed)
            XCTAssertEqual(app.alerts.count, 0, "Reset must wait for a future observation without prompting now.")
            XCTAssertEqual(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.count, 0,
                           "Reset must not request location permission or start a system prompt.")
            saveScreenshot(chinese ? "设置底部-两项提醒已重置" : "Settings bottom-Both reminders reset")
        }
        app.terminate()
        app.launchArguments = photosArguments
        app.launch()
        openNotice()
        let warning = chinese ? "替换时无法保留原片的人物标注、回忆归属和编辑历史。"
            : "Replacement cannot preserve the original’s people labels, inclusion in Memories, or editing history."
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch.exists)
        saveScreenshot(chinese ? "恢复后再次提示-中文" : "Restored replacement notice-English")
        cancel.tap()
        waitForDismissal()
    }

    func testChineseCompletedSummaryIsCompactAndDetailsExpand() {
        verifyCompletedSummary(standalone: false)
    }

    func testConfirmedLibraryLocationUpdateDoesNotShowFileWriteWarning() {
        for chinese in [true, false] {
            launch(state: "LocationOnlyCompleted", chinese: chinese, standalone: true)
            let details = app.buttons["photo-results-detail-toggle"].firstMatch
            assertReachable(details)
            details.tap()
            let success = app.staticTexts[chinese ? "已更新位置，原片未改动。"
                : "Location updated. The original media is unchanged."].firstMatch
            assertReachable(success, interactive: false)
            XCTAssertTrue(success.exists)
            let warning = chinese ? "此图片无法无损写入文件位置" : "This image cannot receive file-based location metadata"
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch.exists)
            saveScreenshot(chinese ? "图库位置更新成功-无多余警告" : "Library location updated-no stale warning")
        }
    }

    func testPhotoWorkspaceHeadingStaysFixedWhileCardsScroll() {
        launch(state: "Completed", chinese: true, accessibilitySize: true)
        let heading = element("workspace.page-header")
        let source = element("photos.source-header")
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertFalse(scrollView.descendants(matching: .any)
            .matching(identifier: "workspace.page-header").firstMatch.exists,
            "The matching title must stay outside the scrolling cards")
        let headingBefore = heading.frame
        let sourceBefore = source.frame
        XCTAssertLessThanOrEqual(headingBefore.maxY, sourceBefore.minY)
        let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.65))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -40)))
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in source.frame.minY < sourceBefore.minY - 10 },
            object: source
        )
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        XCTAssertEqual(heading.frame.minY, headingBefore.minY, accuracy: 1,
                       "Scrolling cards must not move the title")
        XCTAssertGreaterThanOrEqual(scrollView.frame.minY, heading.frame.maxY - 1,
                                    "The card viewport must begin below the fixed title")
        saveScreenshot("Matching fixed heading above scrolling cards")
    }

    func testVideoSelectionKeepsAllWrittenInformationFieldsAvailable() {
        launch(state: "Video", chinese: true, standalone: true)
        assertAlwaysVisibleConfiguration()
        for field in ["author", "email", "website", "copyright"] {
            let input = app.textFields["metadata.\(field)"].firstMatch
            assertReachable(input)
            XCTAssertTrue(input.isEnabled)
        }
        saveScreenshot("Video metadata fields remain available")
    }

    func testStandaloneChineseCompletedSummaryIsCompactAndDetailsExpand() {
        verifyCompletedSummary(standalone: true)
    }

    func testForcedRTLMetadataRowsStayWithinCardAndReverseSemanticOrder() throws {
        func attachDirectionEvidence(_ stage: String, frames: [String: CGRect]) {
            let geometry = frames.keys.sorted().map { "\($0)=\(frames[$0]!)" }
                .joined(separator: "\n")
            let evidence = XCTAttachment(string: geometry + "\n" + app.debugDescription)
            evidence.name = "\(stage) layout direction and accessibility"
            evidence.lifetime = .keepAlways
            add(evidence)
            saveScreenshot(stage)
        }

        // Verify the standard source HStack independently of the custom
        // metadata Layout. A launch flag alone is not proof of an RTL render.
        launch(state: "Selected", standalone: true)
        let ltrPhotos = app.buttons["Photos"].firstMatch
        let ltrFiles = app.buttons["Files"].firstMatch
        assertReachable(ltrPhotos)
        assertReachable(ltrFiles)
        attachDirectionEvidence("LTR source-order baseline", frames: [
            "photos": ltrPhotos.frame, "files": ltrFiles.frame
        ])
        XCTAssertLessThan(ltrPhotos.frame.midX, ltrFiles.frame.midX)

        app.terminate()
        launch(state: "Selected", standalone: true, rightToLeft: true)
        let rtlPhotos = app.buttons["Photos"].firstMatch
        let rtlFiles = app.buttons["Files"].firstMatch
        assertReachable(rtlPhotos)
        assertReachable(rtlFiles)
        attachDirectionEvidence("Forced RTL source-order sentinel", frames: [
            "photos": rtlPhotos.frame, "files": rtlFiles.frame
        ])
        XCTAssertGreaterThan(rtlPhotos.frame.midX, rtlFiles.frame.midX,
                             "The standard source HStack must reverse before this run can assess metadata RTL behavior")

        let header = app.staticTexts["photos.metadata-header"].firstMatch
        assertReachable(header, interactive: false)
        // The production card has a semantic accessibility container, without
        // a test-only identifier. Choose its smallest real ancestor containing
        // both the metadata heading and author field, rather than the page.
        let cardCandidates = app.otherElements.containing(
            .staticText, identifier: "photos.metadata-header"
        ).allElementsBoundByIndex.compactMap { candidate -> (XCUIElement, CGRect)? in
            let frame = candidate.frame
            guard frame.width > 0, frame.height > 0,
                  candidate.descendants(matching: .any)
                    .matching(identifier: "metadata.author").firstMatch.exists else { return nil }
            return (candidate, frame)
        }
        let card = try XCTUnwrap(cardCandidates.min {
            $0.1.width * $0.1.height < $1.1.width * $1.1.height
        }?.0, "The rendered metadata card must expose its existing semantic container")
        let scroll = scrollView

        for (name, title) in [("author", "Author"), ("email", "Email"),
                              ("website", "Website"), ("copyright", "Copyright")] {
            let label = app.staticTexts.matching(NSPredicate(format: "label == %@", title)).firstMatch
            let field = app.descendants(matching: .any)
                .matching(identifier: "metadata.\(name)").firstMatch
            let toggle = app.switches["Include \(title)"].firstMatch
            let elements = [label, field, toggle]
            // Scroll the entire row into view before testing containment. A
            // horizontal placement defect cannot be repaired by page scrolling.
            for _ in 0..<10 {
                let viewport = scroll.frame.intersection(applicationWindowFrame(in: app))
                guard elements.allSatisfy({ $0.exists }) else {
                    scroll.swipeUp()
                    continue
                }
                let row = elements.map(\.frame).reduce(CGRect.null) { $0.union($1) }
                if row.maxY > viewport.maxY + 1 {
                    scroll.swipeUp()
                } else if row.minY < viewport.minY - 1 {
                    scroll.swipeDown()
                } else {
                    break
                }
            }
            for element in elements { XCTAssertTrue(element.waitForExistence(timeout: 5)) }
            let labelFrame = label.frame
            let fieldFrame = field.frame
            let toggleFrame = toggle.frame
            let viewport = scroll.frame.intersection(applicationWindowFrame(in: app))
            attachDirectionEvidence("RTL \(name) metadata row", frames: [
                "card": card.frame, "viewport": viewport,
                "label": labelFrame, "field": fieldFrame, "toggle": toggleFrame
            ])
            for (control, frame) in [("label", labelFrame), ("field", fieldFrame), ("toggle", toggleFrame)] {
                XCTAssertGreaterThan(frame.width, 0, "\(name) \(control)")
                XCTAssertGreaterThan(frame.height, 0, "\(name) \(control)")
                XCTAssertTrue(card.frame.insetBy(dx: -1, dy: -1).contains(frame),
                              "\(name) \(control) must remain inside the metadata card")
                XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(frame),
                              "\(name) \(control) must be fully reachable in the rendered viewport")
            }
            XCTAssertTrue(field.isHittable)
            XCTAssertTrue(toggle.isHittable)
            let headerBottom = max(labelFrame.maxY, toggleFrame.maxY)
            if fieldFrame.minY >= headerBottom - 1 {
                XCTAssertLessThanOrEqual(toggleFrame.maxX, labelFrame.minX + 1,
                                         "A stacked RTL row keeps its label on the right and switch on the left")
                XCTAssertGreaterThanOrEqual(fieldFrame.minY, headerBottom - 1)
            } else {
                XCTAssertLessThanOrEqual(toggleFrame.maxX, fieldFrame.minX + 1,
                                         "The RTL switch must precede the input from the physical left")
                XCTAssertLessThanOrEqual(fieldFrame.maxX, labelFrame.minX + 1,
                                         "An inline RTL row reads label, input, then switch from right to left")
            }
        }
    }

    func testEnglishSelectedMetadataIsEditableBeforeProcessing() {
        verifySelectedMetadataEditing(standalone: false)
    }

    func testStandaloneEnglishSelectedMetadataIsEditableBeforeProcessing() {
        verifySelectedMetadataEditing(standalone: true)
    }

    func testStandaloneChineseHelpOpensOnFirstTapAndAfterScrolling() {
        launch(state: "Selected", chinese: true, standalone: true, lifetimePurchase: true)
        continueAfterFailure = true

        func openAndClose(_ button: XCUIElement, title expectedTitle: String, stage: String) {
            assertReachable(button)
            XCTAssertTrue(button.isEnabled, stage)
            button.tap()
            let title = app.staticTexts["help.title"].firstMatch
            let opened = title.waitForExistence(timeout: 5)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Help first-tap \(stage) accessibility tree"
            tree.lifetime = .keepAlways
            add(tree)
            saveScreenshot("Help first-tap \(stage)")
            XCTAssertTrue(opened, "\(stage): one tap must present help")
            guard opened else { return }
            XCTAssertEqual(title.label, expectedTitle, stage)
            let dismiss = app.buttons["help.dismiss"].firstMatch
            XCTAssertTrue(dismiss.isHittable, stage)
            dismiss.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: title
            )], timeout: 5), .completed, stage)
        }

        openAndClose(app.buttons["photos.output-help"].firstMatch,
                     title: "输出方式", stage: "output before scrolling")
        openAndClose(app.buttons["photos.selection-help"].firstMatch,
                     title: "清除写入信息", stage: "selection before scrolling")
        openAndClose(app.buttons["了解写入信息"].firstMatch,
                     title: "写入信息", stage: "metadata after scrolling down")
        openAndClose(app.buttons["photos.output-help"].firstMatch,
                     title: "输出方式", stage: "output after scrolling back")
    }

    func testStandaloneChineseSourceActionRunsDirectlyWithoutUpdateConfirmation() {
        launch(state: "Selected", chinese: true, standalone: true, lifetimePurchase: true)
        assertReachable(element("photos.source-header"), interactive: false)
        XCTAssertEqual(element("photos.source-header").label, "选择来源")
        assertReachable(element("photos.selection-summary"), interactive: false)
        assertReachable(element("photos.output-mode"), interactive: false)
        let process = app.buttons["photos.process-action"].firstMatch
        assertReachable(process)
        XCTAssertEqual(app.buttons.matching(identifier: "photos.process-action").count, 1,
                       "The source card must contain one matching action, without a second action below metadata")
        XCTAssertTrue(process.isEnabled)
        XCTAssertTrue(process.label.contains("匹配并更新"))
        assertOutputHelpButtons(in: ["photo"], singleGroup: true)
        assertReachable(process)
        saveScreenshot("Chinese standalone selected source with output and matching action")

        // The production fixture contains two nonexistent synthetic media URLs
        // and nil Photos asset IDs. Run the real pipeline: both items must
        // finish as controlled failures, with no Photos replacements to submit.
        process.tap()
        XCTAssertFalse(app.buttons["确认更新"].exists,
                       "Matching must start without a second app confirmation")
        let summary = element("photos.result-summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 15),
                      "Direct matching must produce real results for both synthetic items")
        let completed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: process
        )
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 10), .completed,
                       "A controlled failure must release the processing gate")
        assertReachable(summary, interactive: false)
        let incompleteTitle = summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "部分未完成"
        )).firstMatch
        let successTitle = summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "处理完成"
        )).firstMatch
        if !incompleteTitle.exists || successTitle.exists {
            saveScreenshot("Chinese direct matching failure summary")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Chinese direct matching failure summary accessibility"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertTrue(incompleteTitle.exists, "Both controlled failures must remain visibly incomplete")
        XCTAssertFalse(successTitle.exists, "Failed items must not claim processing completed successfully")
        assertSummaryMetric("匹配成功", count: 0)
        assertSummaryMetric("匹配失败", count: 2)
        expandAndVerifyDetailFiles(chinese: true, screenshotPrefix: "Chinese direct matching")
        assertReachable(process)
        XCTAssertTrue(process.isEnabled)
        XCTAssertTrue(process.label.contains("匹配并更新"))
        XCTAssertFalse(app.buttons["确认更新"].exists)
        XCTAssertFalse(app.buttons["Confirm Update"].exists)
        assertAlwaysVisibleConfiguration()
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("Chinese direct matching completed with editable metadata")
    }

    private func verifySelectedMetadataEditing(standalone: Bool) {
        launch(state: "Selected", standalone: standalone)
        assertReachable(element("photos.selection-summary"), interactive: false)
        assertAlwaysVisibleConfiguration()

        let author = app.textFields["metadata.author"].firstMatch
        assertReachable(author)
        XCTAssertTrue(author.isEnabled)
        author.tap()
        let sampleAuthor = "ShutterMap QA Author"
        author.typeText(sampleAuthor)
        let edited = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", sampleAuthor), object: author
        )
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 5), .completed,
                       "The author field must accept and retain real input before processing")
        saveScreenshot("English selected configuration editing")
        let done = app.buttons["metadata.done-editing"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5),
                      "Both photo presentations must expose the keyboard Done action")
        XCTAssertTrue(done.isHittable)
        let editingBar = app.otherElements["metadata.editing-bar"].firstMatch
        XCTAssertTrue(editingBar.exists)
        XCTAssertLessThanOrEqual(author.frame.maxY, editingBar.frame.minY + 2,
                                 "The editing bar must not cover the focused field")
        let authorSwitch = app.switches["Include Author"].firstMatch
        XCTAssertTrue(authorSwitch.exists)
        XCTAssertLessThanOrEqual(authorSwitch.frame.maxY, editingBar.frame.minY + 2,
                                 "The editing bar must not cover the metadata switch")
        done.tap()
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 0"), object: app.keyboards
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed,
                       "Done must dismiss the keyboard so the remaining fields are reachable")
        XCTAssertFalse(done.exists, "The editing action must disappear after focus is cleared")
        assertReachable(author)
        author.tap()
        author.typeText(" 2")
        // A tap may place the caret inside the text, especially on iPad.
        // Verify insertion and preservation without assuming an end position.
        let revisedAuthor = author.value as? String ?? ""
        XCTAssertEqual(revisedAuthor.count, sampleAuthor.count + 2)
        XCTAssertEqual(revisedAuthor.replacingOccurrences(of: " 2", with: ""), sampleAuthor,
                       "Reopening the field must allow input without losing existing text")
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.isHittable)
        // Reopening the keyboard can finish its scroll transition after input.
        // Wait for the same visibility bounds instead of sampling that transition.
        let focusedRowAboveEditingBar = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let barTop = editingBar.frame.minY + 2
                return author.frame.maxY <= barTop && authorSwitch.frame.maxY <= barTop
            },
            object: author
        )
        let focusSettled = XCTWaiter.wait(for: [focusedRowAboveEditingBar], timeout: 3)
        let focusGeometry = XCTAttachment(string: """
        Reopened metadata focus after keyboard presentation:
        app: \(app.frame)
        window: \(app.windows.firstMatch.frame)
        scroll: \(scrollView.frame)
        keyboard: \(app.keyboards.firstMatch.frame)
        author: \(author.frame)
        author switch: \(authorSwitch.frame)
        editing bar: \(editingBar.frame)
        settled: \(focusSettled)
        """)
        focusGeometry.name = "Reopened metadata focus geometry"
        focusGeometry.lifetime = .keepAlways
        add(focusGeometry)
        saveScreenshot("Reopened metadata focus after keyboard settles")
        XCTAssertEqual(focusSettled, .completed,
                       "The focused metadata row must settle above the editing bar")
        XCTAssertLessThanOrEqual(author.frame.maxY, editingBar.frame.minY + 2)
        XCTAssertLessThanOrEqual(authorSwitch.frame.maxY, editingBar.frame.minY + 2)
        done.tap()
        let dismissedAgain = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 0"), object: app.keyboards
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissedAgain], timeout: 5), .completed)
        XCTAssertFalse(done.exists)
        let metadataHeader = app.staticTexts["photos.metadata-header"].firstMatch
        assertReachable(metadataHeader)
        metadataHeader.tap()
        assertReachable(author)
        XCTAssertTrue(author.isEnabled,
                      "Tapping the static metadata title must not hide or disable its editor")
        XCTAssertEqual(author.value as? String, revisedAuthor,
                       "Metadata input must survive a title tap without processing media")
        for field in ["email", "website", "copyright"] {
            assertReachable(app.textFields["metadata.\(field)"].firstMatch)
        }
        saveScreenshot("English selected metadata remains visible after title tap")
        assertReachable(element("photos.output-mode"))
        assertReachable(element("photos.process-action"))
        assertSourceProcessingOrderWhenVisible()
        saveScreenshot("English selected configuration and process action")
        XCTAssertFalse(element("photos.result-summary").exists,
                       "Selecting media is not a completed processing result")
        saveScreenshot("English selected results remain absent")
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testReadOnlyLibraryClearPreservesPreviousExportInBothLanguages() {
        for chinese in [true, false] {
            let lang = chinese ? "zh" : "en"
            launch(state: "ReadOnlyExport", chinese: chinese, standalone: true, lifetimePurchase: true)
            let clear = app.buttons["photos.clear-location-action"].firstMatch
            let help = app.buttons["photos.selection-help"].firstMatch
            XCTAssertTrue(clear.waitForExistence(timeout: 5))
            XCTAssertFalse(clear.isEnabled)
            XCTAssertTrue(outputSelectionMatches("photos.output-menu", label: chinese ? "导出副本" : "Export Copy"))
            assertReachable(help)
            saveScreenshot("readonly-selection-" + lang)
            help.tap()
            let body = app.staticTexts["help.message"].firstMatch
            XCTAssertTrue(body.waitForExistence(timeout: 5))
            XCTAssertTrue(body.label.contains(chinese ? "重新选择图库原件" : "Select the original again"))
            saveScreenshot("readonly-help-" + lang)
            app.buttons["help.dismiss"].firstMatch.tap()
            XCTAssertTrue(element("photos.result-summary").exists)

            launch(state: "MixedReadOnlyExport", chinese: chinese, standalone: true, lifetimePurchase: true)
            assertReachable(clear)
            clear.tap()
            let location = app.buttons["photos.confirm-clear-location"].firstMatch
            XCTAssertTrue(location.waitForExistence(timeout: 5))
            let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@",
                chinese ? "无法确认图库原件版本的项目会跳过" : "without a verified original in Photos will be skipped")).firstMatch
            XCTAssertTrue(message.exists)
            saveScreenshot("readonly-mixed-confirmation-" + lang)
            location.tap()
            let cleared = element("photos.location-removal-results")
            let showCleared = cleared.buttons.firstMatch
            XCTAssertTrue(showCleared.waitForExistence(timeout: 20))
            showCleared.tap()
            let rows = cleared.staticTexts.allElementsBoundByIndex.map(\.label)
            XCTAssertTrue(rows.contains(chinese ? "已处理 1 项，未处理 1 项" : "Processed 1 item; could not process 1 item"),
                          rows.joined(separator: " | "))
            let undo = app.buttons["photos.undo-action"].firstMatch
            XCTAssertTrue(undo.isEnabled, "Clearing GPS in the writable file must create an undo record")
            saveScreenshot("readonly-mixed-result-" + lang)
            let details = app.buttons["photo-results-detail-toggle"].firstMatch
            assertReachable(details)
            details.tap()
            let previousFile = app.staticTexts["Coast.png"].firstMatch
            assertReachable(previousFile, interactive: false)
            let export = app.buttons.matching(identifier: chinese ? "导出副本" : "Export Copy").allElementsBoundByIndex
                .filter { $0.frame.minY > previousFile.frame.minY }.last
            XCTAssertTrue(export?.isEnabled == true, "The previous export must still provide its file action")
            assertReachable(undo)
            undo.tap()
            app.alerts.buttons["photos.confirm-undo"].firstMatch.tap()
            let restored = app.staticTexts[chinese ? "已撤回 1 个项目。" : "Changes undone: 1."].firstMatch
            XCTAssertTrue(restored.waitForExistence(timeout: 15))
            assertReachable(previousFile, interactive: false)
            let retainedExport = app.buttons.matching(identifier: chinese ? "导出副本" : "Export Copy")
                .allElementsBoundByIndex.last { $0.frame.minY > previousFile.frame.minY }
            XCTAssertTrue(retainedExport?.isEnabled == true, "Undoing the other file's clear must retain this export action")
            app.terminate()
        }
    }

    func testClearReplacementExplanationAndCancelInBothLanguages() {
        for chinese in [true, false] {
            app.launchEnvironment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"] = UUID().uuidString
            launch(state: "ClearReplacementPreview", chinese: chinese, standalone: true, lifetimePurchase: true)
            let preview = app.buttons["photos.replacement-notice.preview"].firstMatch
            assertReachable(preview)
            preview.tap()
            let title = app.staticTexts["photos.replacement-notice.title"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 8))
            XCTAssertEqual(title.label, chinese ? "清除信息前需替换图库原件" : "Replacing Originals to Clear Information")
            let warning = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@",
                chinese ? "人物标注、回忆归属和编辑历史" : "People tags, Memory associations, and edit history")).firstMatch
            XCTAssertTrue(warning.exists)
            XCTAssertTrue(app.staticTexts[chinese ? "此设置只隐藏应用内说明。删除确认由系统管理。"
                : "This hides the app explanation. Photos controls deletion confirmations."].exists)
            saveScreenshot("clear-replacement-notice-" + (chinese ? "zh" : "en"))
            app.buttons["photos.replacement-notice.cancel"].tap()
            XCTAssertTrue(app.staticTexts["Notice cancelled"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testClearActionsRespectRAWSourceAndExplainOriginalChanges() {
        for chinese in [true, false] {
            let language = chinese ? "zh" : "en"
            launch(state: "FileRAW", chinese: chinese, standalone: true, lifetimePurchase: true)
            let clear = app.buttons["photos.clear-location-action"].firstMatch
            XCTAssertTrue(clear.waitForExistence(timeout: 5))
            XCTAssertFalse(clear.isEnabled)
            let help = app.buttons["photos.selection-help"].firstMatch
            assertReachable(help)
            saveScreenshot("file-raw-clear-disabled-" + language)
            help.tap()
            let body = app.staticTexts["help.message"].firstMatch
            XCTAssertTrue(body.waitForExistence(timeout: 5))
            XCTAssertTrue(body.label.contains(chinese ? "不支持清除信息" : "cannot be cleared"))
            XCTAssertTrue(body.label.contains("XMP"))
            saveScreenshot("file-raw-clear-help-" + language)
            app.buttons["help.dismiss"].firstMatch.tap()

            launch(state: "MixedRAWFiles", chinese: chinese, standalone: true, lifetimePurchase: true)
            XCTAssertTrue(outputSelectionMatches("photos.output-menu.photo", label: chinese ? "导出副本" : "Export Copy"))
            assertReachable(clear)
            clear.tap()
            let location = app.buttons["photos.confirm-clear-location"].firstMatch
            XCTAssertTrue(location.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["photos.confirm-clear-written-information"].firstMatch.exists)
            XCTAssertTrue(app.buttons["photos.confirm-clear-all-information"].firstMatch.exists)
            let notice = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", chinese ? "直接修改可清除的原件" : "changes the originals")).firstMatch
            XCTAssertTrue(notice.exists)
            XCTAssertTrue(notice.label.contains(chinese ? "撤回" : "Undo"))
            XCTAssertTrue(notice.label.contains(chinese ? "跳过" : "skipped"))
            saveScreenshot("clear-originals-confirmation-" + language)
            app.terminate()

            launch(state: "LibraryRAW", chinese: chinese, standalone: true, lifetimePurchase: true)
            assertReachable(clear)
            clear.tap()
            XCTAssertTrue(location.waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["photos.confirm-clear-written-information"].firstMatch.exists)
            XCTAssertFalse(app.buttons["photos.confirm-clear-all-information"].firstMatch.exists)
            saveScreenshot("library-raw-clear-menu-" + language)
            app.terminate()
        }
    }

    func testUnavailablePhotoHelpExplainsLibraryLocationOnlyInBothLanguages() {
        for chinese in [true, false] {
            launch(state: "UnavailablePhoto", chinese: chinese, standalone: true, lifetimePurchase: true)
            XCTAssertFalse(element("photos.output-menu").exists)
            assertOutputHelpButtons(in: ["photo"], singleGroup: true, locationOnlyGroups: ["photo"])
        }
    }

    func testMixedFileRAWKeepsJPEGOutputIndependent() {
        verifyMixedFileOutput(chinese: false, standalone: false)
    }

    func testStandaloneChineseMixedRAWKeepsJPEGOutputIndependent() {
        verifyMixedFileOutput(chinese: true, standalone: true)
    }

    private func verifyMixedFileOutput(chinese: Bool, standalone: Bool) {
        launch(state: "MixedRAWFiles", chinese: chinese, standalone: standalone)
        assertOutputHelpButtons(in: ["photo", "rawPhoto"], fileOnlyRAW: true)
        let rawGroup = element("photos.output-group.rawPhoto")
        assertReachable(rawGroup, interactive: false)
        XCTAssertTrue(rawGroup.descendants(matching: .staticText).allElementsBoundByIndex
            .map(\.label).joined(separator: " ").contains("XMP"))
        XCTAssertFalse(app.buttons["photos.output-menu.rawPhoto"].exists,
                       "File-based RAW must not offer overwriting the original")
        let copy = chinese ? "导出副本" : "Export Copy"
        let update = chinese ? "更新原文件" : "Update Originals"
        let photoMenu = element("photos.output-menu.photo")
        assertReachable(photoMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.photo", label: copy))
        changeOutputMenu("photos.output-menu.photo", to: update)
        assertReachable(rawGroup, interactive: false)
        XCTAssertTrue(rawGroup.descendants(matching: .staticText).allElementsBoundByIndex
            .map(\.label).joined(separator: " ").contains("XMP"),
                      "Changing JPEG output must preserve RAW sidecar output")
        let process = element("photos.process-action")
        assertReachable(process)
        XCTAssertTrue(process.label.contains(chinese ? "匹配并处理" : "Match & Process"))
        XCTAssertFalse(element("photos.result-summary").exists)
        saveScreenshot("Mixed file JPEG update and RAW sidecar")
        changeOutputMenu("photos.output-menu.photo", to: copy)
        assertReachable(process)
        XCTAssertTrue(process.label.contains(chinese ? "匹配并导出" : "Match & Export"))
        XCTAssertFalse(element("photos.result-summary").exists)
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("Mixed files return to independent exports")
    }

    func testMixedLibraryRAWAndJPEGOutputChoicesAreIndependent() {
        launch(state: "MixedRAWLibrary")
        assertOutputHelpButtons(in: ["photo", "rawPhoto"])
        let photoMenu = element("photos.output-menu.photo")
        let rawMenu = element("photos.output-menu.rawPhoto")
        assertReachable(photoMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.photo", label: "Export Copy"))
        assertReachable(rawMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.rawPhoto", label: "Export XMP"))
        changeOutputMenu("photos.output-menu.photo", to: "Update Photos")
        assertReachable(rawMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.rawPhoto", label: "Export XMP"))
        changeOutputMenu("photos.output-menu.rawPhoto", to: "Update Library Location")
        assertReachable(photoMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.photo", label: "Update Photos"))
        changeOutputMenu("photos.output-menu.photo", to: "Export Copy")
        assertReachable(rawMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.rawPhoto", label: "Update Library Location"),
                       "Changing JPEG output must not reset the selected RAW output")
        let process = element("photos.process-action")
        assertReachable(process)
        XCTAssertTrue(process.label.contains("Match & Process"))
        XCTAssertFalse(element("photos.result-summary").exists)
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("Mixed library JPEG export and RAW location update")
    }

    func testUnavailableVideoHelpDoesNotDuplicateInlineOrLockPhotoOutputChoice() {
        for chinese in [false, true] {
            verifyUnavailableVideoNotice(chinese: chinese)
            verifyVideoOnlyOutputHasNoRedundantValue(chinese: chinese)
        }
    }

    func testLibraryVideosOfferDeferredCopyExport() {
        for chinese in [false, true] {
            for mixed in [false, true] {
                launch(state: mixed ? "DeferredMixed" : "DeferredVideo", chinese: chinese,
                       standalone: !chinese)
                assertOutputHelpButtons(in: mixed ? ["photo", "video"] : ["video"],
                                        singleGroup: !mixed)
                let identifier = mixed ? "photos.output-menu.video" : "photos.output-menu"
                changeOutputMenu(identifier, to: chinese ? "导出副本" : "Export Copy")
                let destination = app.buttons["photos.export-destination"].firstMatch
                assertReachable(destination)
                destination.tap()
                let files = app.buttons["photos.export-to-folder"].firstMatch
                XCTAssertTrue(files.waitForExistence(timeout: 3))
                XCTAssertTrue(files.isEnabled, "Library videos must offer Files as an export destination")
                XCTAssertTrue(app.buttons["photos.export-to-library"].firstMatch.isEnabled)
                app.buttons["photos.export-to-library"].firstMatch.tap()
                let action = app.buttons["photos.process-action"].firstMatch
                assertReachable(action)
                XCTAssertTrue(action.label.contains(chinese ? "匹配并导出" : "Match & Export"))
                XCTAssertFalse(element("photos.video-load-progress").exists,
                               "Selecting an output mode must not download a large video")
                saveScreenshot("\(chinese ? "Chinese" : "English") deferred video \(mixed ? "mixed" : "single") copy export")
            }
        }
    }

    private func verifyVideoOnlyOutputHasNoRedundantValue(chinese: Bool) {
        launch(state: "Video", chinese: chinese, standalone: !chinese)
        assertOutputHelpButtons(in: ["video"], singleGroup: true, locationOnlyGroups: ["video"])
        let group = element("photos.output-group.video")
        assertReachable(group, interactive: false)
        XCTAssertFalse(group.descendants(matching: .staticText).allElementsBoundByIndex
            .map(\.label).joined(separator: " ").contains(chinese ? "更新图库位置" : "Update Library Location"))
        let help = app.buttons["photos.output-help"].firstMatch
        let undo = app.buttons["photos.undo-action"].firstMatch
        XCTAssertLessThanOrEqual(group.frame.height, max(help.frame.height, undo.frame.height) + 2,
                                 "Removing the redundant value must also remove its row height")
        XCTAssertFalse(element("photos.output-menu").exists)
        let process = app.buttons["photos.process-action"].firstMatch
        assertReachable(process)
        XCTAssertTrue(process.label.contains(chinese ? "匹配并更新" : "Match & Update"))
        saveScreenshot("\(chinese ? "Chinese" : "English") video-only output without redundant value")
    }

    private func verifyUnavailableVideoNotice(chinese: Bool) {
        launch(state: "LongOutput", chinese: chinese, standalone: !chinese)
        let selectedHelp = app.buttons["photos.selection-help"].firstMatch
        assertReachable(selectedHelp)
        assertOutputHelpButtons(in: ["photo", "video"], expectedMidX: selectedHelp.frame.midX, locationOnlyGroups: ["video"])
        let videoGroup = element("photos.output-group.video")
        assertReachable(videoGroup, interactive: false)
        XCTAssertFalse(videoGroup.descendants(matching: .staticText).allElementsBoundByIndex
            .map(\.label).joined(separator: " ").contains(chinese ? "更新图库位置" : "Update Library Location"))
        XCTAssertFalse(element("photos.output-mode").descendants(matching: .staticText)
            .allElementsBoundByIndex.map(\.label).joined(separator: " ")
            .contains(chinese ? "要导出视频" : "To export a video"),
            "The explanation belongs in the help popover, without repeating small text inline")
        let photoMenu = element("photos.output-menu.photo")
        assertReachable(photoMenu)
        XCTAssertTrue(outputSelectionMatches("photos.output-menu.photo", label: chinese ? "导出副本" : "Export Copy"))
        changeOutputMenu("photos.output-menu.photo", to: chinese ? "更新照片" : "Update Photos")
        changeOutputMenu("photos.output-menu.photo", to: chinese ? "导出副本" : "Export Copy")
        assertReachable(videoGroup, interactive: false)
        XCTAssertFalse(videoGroup.descendants(matching: .staticText).allElementsBoundByIndex
            .map(\.label).joined(separator: " ").contains(chinese ? "更新图库位置" : "Update Library Location"))
        XCTAssertFalse(element("photos.result-summary").exists)
        XCTAssertEqual(app.alerts.count, 0)
        saveScreenshot("\(chinese ? "Chinese" : "English") video help without duplicate inline text")
    }

    private func assertOutputHelpButtons(
        in groups: [String], singleGroup: Bool = false, expectedMidX: CGFloat? = nil,
        fileOnlyRAW: Bool = false, locationOnlyGroups: Set<String> = []
    ) {
        for group in groups {
            let groupIdentifier = singleGroup ? "photos.output-mode" : "photos.output-group.\(group)"
            assertReachable(element(groupIdentifier), interactive: false)
            let identifier = singleGroup ? "photos.output-help" : "photos.output-help.\(group)"
            let matches = app.buttons.matching(identifier: identifier)
            XCTAssertEqual(matches.count, 1,
                           "Each output group must expose one independently accessible help button")
            let help = matches.firstMatch
            assertReachable(help)
            if let expectedMidX {
                XCTAssertEqual(help.frame.midX, expectedMidX, accuracy: 1,
                               "Selected, Photo Output, and Video Output help icons must align")
            }
            help.tap()
            let popover = app.descendants(matching: .any).matching(identifier: "help.popover").firstMatch
            XCTAssertTrue(popover.waitForExistence(timeout: 5))
            let title = popover.staticTexts["help.title"].firstMatch
            let message = popover.staticTexts["help.message"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            XCTAssertEqual(title.label, isChinese ? "输出方式" : "Output")
            XCTAssertTrue(title.isHittable, "Long help text must not cover the popover title")
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            let expectedMessages: [String]
            if locationOnlyGroups.contains(group) {
                expectedMessages = isChinese
                    ? ["只更新照片图库中的位置", "写入信息保持不变"]
                    : ["only the location in Photos", "written metadata stay unchanged"]
                XCTAssertFalse(message.label.contains(isChinese ? "导出" : "Export"))
            } else if group == "rawPhoto" && fileOnlyRAW {
                expectedMessages = isChinese
                    ? ["同名 XMP 旁车文件", "RAW 原文件保持不变"]
                    : ["XMP sidecar with the same base name", "original RAW file stays unchanged"]
                XCTAssertFalse(message.label.contains(isChinese ? "更新" : "Update"))
            } else if group == "rawPhoto" {
                expectedMessages = isChinese
                    ? ["更新图库位置", "写入信息另存为 XMP 文件", "RAW 原片保持不变", "导出 XMP", "XMP 旁车文件"]
                    : ["Update Library Location", "enabled metadata in a separate XMP file",
                       "original RAW file stays unchanged", "Export XMP", "XMP sidecar"]
            } else {
                expectedMessages = isChinese
                    ? ["1.", "2.", "更新原件", "保存匹配地点和开启的写入信息", "另存一份，保留原件"]
                    : ["1.", "2.", "Update Original", "matched location and enabled metadata",
                       "saves a separate copy and keeps the original"]
            }
            for expected in expectedMessages {
                XCTAssertTrue(message.label.contains(expected),
                              "Output help must preserve the processing and media-safety rules: \(expected)")
            }
            saveScreenshot("\(isChinese ? "Chinese" : "English") \(group) output help")
            let dismiss = popover.buttons["help.dismiss"].firstMatch
            XCTAssertTrue(dismiss.isHittable)
            let visiblePopover = popover.frame.intersection(applicationWindowFrame(in: app))
            XCTAssertFalse(visiblePopover.isEmpty, "Output help must have a visible popover")
            let scroll = popover.scrollViews.matching(identifier: "help.scroll").allElementsBoundByIndex.first {
                !$0.frame.isEmpty && !$0.frame.intersection(visiblePopover).isEmpty
            }
            if group != "rawPhoto", let scroll {
                XCTAssertTrue(scroll.isHittable, "Output help must expose its visible viewport")
                let scrollingMessage = scroll.staticTexts["help.message"].firstMatch
                XCTAssertTrue(scrollingMessage.exists)
                let layoutTolerance: CGFloat = 1
                let viewport = scroll.frame.intersection(visiblePopover)
                let originalMessageFrame = scrollingMessage.frame
                let overflows = originalMessageFrame.height > viewport.height + layoutTolerance
                if !overflows {
                    XCTAssertTrue(scrollingMessage.isHittable,
                                  "The complete fitting explanation must be reachable before dragging")
                }
                let originalTitleFrame = title.frame
                let originalDismissFrame = dismiss.frame
                // Use the visible viewport, as in assertHelpPopover, instead of
                // XCTest's swipe target calculation for this popover ScrollView.
                scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                    .press(forDuration: 0.1, thenDragTo: scroll.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)
                    ))
                let draggedMessageFrame = scrollingMessage.frame
                if overflows {
                    XCTAssertLessThan(draggedMessageFrame.minY, originalMessageFrame.minY - layoutTolerance,
                                      "Dragging overflowing output help must move its explanation")
                } else {
                    for messageFrame in [originalMessageFrame, draggedMessageFrame] {
                        XCTAssertGreaterThan(messageFrame.width, 0)
                        XCTAssertGreaterThan(messageFrame.height, 0)
                        XCTAssertTrue(viewport.insetBy(dx: -layoutTolerance, dy: -layoutTolerance).contains(messageFrame),
                                      "Fitting output help must show the complete explanation before and after dragging")
                        XCTAssertGreaterThanOrEqual(messageFrame.minY, originalTitleFrame.maxY - layoutTolerance,
                                                   "The title must not cover the fitting explanation")
                        XCTAssertLessThanOrEqual(messageFrame.maxY, originalDismissFrame.minY + layoutTolerance,
                                                 "The close action must not cover the fitting explanation")
                    }
                    XCTAssertEqual(draggedMessageFrame.minY, originalMessageFrame.minY, accuracy: layoutTolerance,
                                   "Dragging fitting output help must not move its explanation")
                    XCTAssertTrue(scrollingMessage.isHittable,
                                  "The complete fitting explanation must remain reachable after dragging")
                }
                XCTAssertEqual(title.frame.minY, originalTitleFrame.minY, accuracy: 1)
                XCTAssertEqual(dismiss.frame.minY, originalDismissFrame.minY, accuracy: 1)
                XCTAssertTrue(dismiss.isHittable)
                saveScreenshot("\(isChinese ? "Chinese" : "English") \(group) output help scrolled")
            } else if scroll == nil {
                let messageFrame = message.frame
                XCTAssertGreaterThan(messageFrame.width, 0)
                XCTAssertGreaterThan(messageFrame.height, 0)
                XCTAssertTrue(visiblePopover.contains(messageFrame),
                              "Output help without a scrolling viewport must show the complete explanation")
                XCTAssertGreaterThanOrEqual(messageFrame.minY, title.frame.maxY,
                                           "The title must not cover the explanation")
                XCTAssertLessThanOrEqual(messageFrame.maxY, dismiss.frame.minY,
                                         "The close action must not cover the explanation")
                XCTAssertTrue(message.isHittable, "The complete static explanation must remain reachable")
                XCTAssertTrue(dismiss.isHittable)
            }
            dismiss.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: title
            )], timeout: 5), .completed)
            assertReachable(help)
        }
    }

    private func changeOutputMenu(_ identifier: String, to label: String) {
        let control = element(identifier)
        assertReachable(control)
        XCTAssertTrue(control.isEnabled)
        let segmented = app.segmentedControls[identifier].firstMatch
        if segmented.exists {
            segmented.buttons[label].tap()
        } else {
            saveScreenshot("Before opening \(identifier)")
            control.tap()
            let option = app.buttons[label].firstMatch
            let appeared = option.waitForExistence(timeout: 5)
            saveScreenshot("After opening \(identifier)")
            XCTAssertTrue(appeared)
            XCTAssertTrue(option.isHittable)
            option.tap()
        }
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.outputSelectionMatches(identifier, label: label)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    }

    private func outputSelectionMatches(_ identifier: String, label: String) -> Bool {
        let segmented = app.segmentedControls[identifier].firstMatch
        if segmented.exists { return segmented.buttons[label].isSelected }
        return app.buttons[identifier].firstMatch.value as? String == label
    }

    func testOutputPreferenceSurvivesRelaunchAndReselection() {
        app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = UUID().uuidString
        defer { app.launchEnvironment.removeValue(forKey: "SHUTTERMAP_UI_OUTPUT_SESSION") }
        launch(state: "Selected", chinese: true, standalone: true)
        let control = app.segmentedControls["photos.output-menu"]
        assertReachable(control)
        XCTAssertTrue(control.buttons["更新照片"].isSelected)
        XCTAssertFalse(element("photos.export-destination").exists)
        control.buttons["导出副本"].tap()
        XCTAssertTrue(control.buttons["导出副本"].isSelected)
        app.terminate()
        launch(state: "Selected", chinese: true, standalone: true)
        assertReachable(control)
        XCTAssertTrue(control.buttons["导出副本"].isSelected,
                      "Importing photos after relaunch must retain the last output choice")
        XCTAssertTrue(element("photos.export-destination").exists)
        control.buttons["更新照片"].tap()
        app.terminate()
        launch(state: "Selected", chinese: true, standalone: true)
        assertReachable(control)
        XCTAssertTrue(control.buttons["更新照片"].isSelected)
        XCTAssertFalse(element("photos.export-destination").exists)
        saveScreenshot("Remembered Update Photos after relaunch and reselection")
    }

    func testStandaloneNativeOutputSelectionSupportsTapDragAndVerticalScroll() {
        verifyNativeOutputSelection(standalone: true)
    }

    func testWorkspaceNativeOutputSelectionSupportsTapDragAndVerticalScroll() {
        verifyNativeOutputSelection(standalone: false)
    }

    func testStandaloneExportFolderPickerCancelsWithoutProcessing() {
        verifyExportFolderPickerCancellation(standalone: true)
    }

    func testSeededFileMatchClearAndUndoThroughButtons() {
        launch(state: "UndoFiles", chinese: false, standalone: true, lifetimePurchase: true)
        let process = app.buttons["photos.process-action"].firstMatch
        let clear = app.buttons["photos.clear-location-action"].firstMatch
        let undo = app.buttons["photos.undo-action"].firstMatch
        assertReachable(process, interactive: true)
        process.tap()
        assertReachable(undo, interactive: false)
        let enabled = NSPredicate(format: "enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: undo)], timeout: 30), .completed)
        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        assertSummaryMetric("Matched", count: 2)
        assertSummaryMetric("Not matched", count: 0)
        XCTAssertTrue(summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "Processing Complete"
        )).firstMatch.waitForExistence(timeout: 30))
        saveScreenshot("Matched original files can be undone")
        undo.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(undo.isEnabled, "Cancelling undo must preserve the undo record")
        undo.tap()
        app.alerts.buttons["photos.confirm-undo"].firstMatch.tap()
        let disabled = NSPredicate(format: "enabled == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: disabled, object: undo)], timeout: 30), .completed)
        XCTAssertTrue(app.staticTexts["Changes undone: 2."].firstMatch.waitForExistence(timeout: 30),
                      "Both original-file updates must be undone without errors")
        assertReachable(clear, interactive: true)
        clear.tap()
        XCTAssertTrue(app.buttons["photos.confirm-clear-location"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["photos.confirm-clear-location"].firstMatch.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: undo)], timeout: 30), .completed)
        let cleared = element("photos.location-removal-results")
        assertReachable(cleared, interactive: false)
        XCTAssertTrue(cleared.staticTexts["Processed 2 items; could not process 0 items"].firstMatch
            .waitForExistence(timeout: 30))
        saveScreenshot("Cleared original files can be undone")
        undo.tap()
        app.alerts.buttons["photos.confirm-undo"].firstMatch.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: disabled, object: undo)], timeout: 30), .completed)
        XCTAssertTrue(app.staticTexts["Changes undone: 2."].firstMatch.waitForExistence(timeout: 30),
                      "Both cleared files must be restored without errors")
        saveScreenshot("Original files restored after both actions")
    }

    func testSeededFileExportsCanBeUndoneAfterConfirmingCopyDeletion() {
        launch(state: "UndoExports", chinese: false, standalone: true, lifetimePurchase: true)
        let process = app.buttons["photos.process-action"].firstMatch
        let clear = app.buttons["photos.clear-location-action"].firstMatch
        let undo = app.buttons["photos.undo-action"].firstMatch
        let disabled = NSPredicate(format: "enabled == false")
        func waitForSteps(_ count: Int) {
            let expected = NSPredicate(format: "value == %@", "Undo steps available: \(count)")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: expected, object: undo)], timeout: 30), .completed)
        }
        assertReachable(process, interactive: true)
        XCTAssertTrue(process.label.contains("Export"), "This test must exercise copies, not original updates")
        process.tap()
        assertReachable(element("photos.result-summary"), interactive: false)
        assertSummaryMetric("Matched", count: 2)
        assertSummaryMetric("Not matched", count: 0)
        XCTAssertTrue(element("photos.result-summary").descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "Processing Complete"
        )).firstMatch.waitForExistence(timeout: 30))
        expandAndVerifyDetailFiles(chinese: false, screenshotPrefix: "Both file copies exported")
        for name in ["Layout-1.jpg", "Layout-2.jpg"] {
            let delivered = app.staticTexts.matching(NSPredicate(
                format: "label == %@ AND value == %@", name, "Location Matched"
            )).firstMatch
            assertReachable(delivered, interactive: false)
        }
        assertReachable(undo, interactive: false)
        waitForSteps(1)
        assertReachable(clear, interactive: true)
        clear.tap()
        app.buttons["photos.confirm-clear-location"].firstMatch.tap()
        waitForSteps(2)
        undo.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.staticTexts["Restore originals and delete copies created by that step."].exists)
        saveScreenshot("Concise undo confirmation preserves the copy-deletion warning")
        app.alerts.buttons["Cancel"].tap()
        waitForSteps(2)
        undo.tap()
        app.alerts.buttons["photos.confirm-undo"].firstMatch.tap()
        waitForSteps(1)
        XCTAssertTrue(undo.isEnabled, "Earlier exports remain undoable after undoing the direct clear")
        XCTAssertTrue(element("photos.result-summary").exists, "The two existing exports keep their result card")
        saveScreenshot("One previous export step remains available")
        undo.tap()
        app.alerts.buttons["photos.confirm-undo"].firstMatch.tap()
        waitForSteps(0)
        XCTAssertFalse(element("photos.result-summary").exists, "Undoing the exports themselves removes their results")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: disabled, object: undo)], timeout: 30), .completed)
        saveScreenshot("All export steps undone to the opened state")
    }

    func testPhotoDetailButtonsAlignAndConfirmBeforeClearing() {
        for chinese in [true, false] {
            launch(state: "Selected", chinese: chinese, standalone: true, lifetimePurchase: true)
            let process = app.buttons["photos.process-action"].firstMatch
            let clear = app.buttons["photos.clear-location-action"].firstMatch
            let undo = app.buttons["photos.undo-action"].firstMatch
            let help = app.buttons["photos.output-help"].firstMatch
            let summary = element("photos.selection-summary")
            assertReachable(process, interactive: true)
            XCTAssertFalse(undo.isEnabled)
            XCTAssertGreaterThan(process.frame.height, clear.frame.height * 1.45)
            XCTAssertEqual(clear.frame.midY, summary.frame.midY, accuracy: 2)
            XCTAssertGreaterThanOrEqual(clear.frame.minX, summary.frame.maxX + 8)
            XCTAssertEqual(clear.label, chinese ? "清除信息" : "Clear Information",
                           "VoiceOver must identify the information-clearing action")
            XCTAssertEqual(undo.frame.midY, help.frame.midY, accuracy: 1)
            XCTAssertGreaterThanOrEqual(undo.frame.minX, help.frame.maxX - 1)
            XCTAssertEqual(clear.frame.width, undo.frame.width, accuracy: 1)
            XCTAssertEqual(clear.frame.height, undo.frame.height, accuracy: 1)
            clear.tap()
            let locationChoice = app.buttons["photos.confirm-clear-location"].firstMatch
            XCTAssertTrue(locationChoice.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["photos.confirm-clear-written-information"].firstMatch.exists)
            XCTAssertTrue(app.buttons["photos.confirm-clear-all-information"].firstMatch.exists)
            XCTAssertFalse(app.staticTexts["只清除位置，保留照片和其他信息。"].exists)
            saveScreenshot("Three concise information-clearing choices")
            let cancel = app.buttons[chinese ? "取消" : "Cancel"].firstMatch
            if cancel.exists { cancel.tap() }
            else { app.navigationBars.firstMatch.tap() }
            XCTAssertFalse(locationChoice.exists)
            XCTAssertFalse(undo.isEnabled, "Cancelling must not create an undo record")

            changeOutputMenu("photos.output-menu", to: chinese ? "导出副本" : "Export Copy")
            let destination = app.buttons["photos.export-destination"].firstMatch
            assertReachable(destination)
            XCTAssertEqual(clear.frame.maxX, destination.frame.maxX, accuracy: 1)
            saveScreenshot("Aligned compact source-detail buttons \(chinese ? "Chinese" : "English")")
            destination.tap()
            let photos = app.buttons["photos.export-to-library"].firstMatch
            XCTAssertTrue(photos.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["photos.export-to-folder"].firstMatch.exists)
            photos.tap()
            XCTAssertEqual(destination.value as? String, chinese ? "照片" : "Photos")
        }
    }

    func testWorkspaceExportFolderPickerCancelsWithoutProcessing() {
        verifyExportFolderPickerCancellation(standalone: false)
    }

    // Opt-in device fixture: seed two JPEGs in tmp/ShutterMap-LayoutFixture
    // and an empty Documents/ShutterMap-Export-QA folder in the tested app.
    // SHUTTERMAP_EXPORT_ROOT_FIXTURE_FOLDER may instead select the existing,
    // independent On My iPhone/ShutterMap-Manual-Export-QA fixture directory.
    func testStandaloneSeededCopiesExportToChosenFolder() throws {
        try verifySeededCopiesExportToChosenFolder(standalone: true)
    }

    func testWorkspaceSeededCopiesExportToChosenFolder() throws {
        try verifySeededCopiesExportToChosenFolder(standalone: false)
    }

    func testStandaloneSeededCopiesExportToPhotos() throws {
        try verifySeededCopiesExportToPhotos(standalone: true)
    }

    func testWorkspaceSeededCopiesExportToPhotos() throws {
        try verifySeededCopiesExportToPhotos(standalone: false)
    }

    func testPhotosDestinationPermissionDeniedDoesNotReportSavedCopies() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_EXPORT_DENIED_FIXTURE"] == "1")
        launch(state: "Selected", standalone: true, lifetimePurchase: true)
        changeOutputMenu("photos.output-menu", to: "Export Copy")
        let destination = app.buttons["photos.export-destination"].firstMatch
        assertReachable(destination)
        destination.tap()
        app.buttons["photos.export-to-library"].firstMatch.tap()
        app.buttons["photos.process-action"].firstMatch.tap()
        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        XCTAssertTrue(summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "Some Items Incomplete"
        )).firstMatch.waitForExistence(timeout: 30))
        let finished = NSPredicate(format: "enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: finished, object: app.buttons["photos.process-action"].firstMatch
        )], timeout: 30), .completed)
        assertSummaryMetric("Matched", count: 2)
        XCTAssertFalse(app.staticTexts["Copies saved to Photos. Originals are unchanged."].exists)
        expandAndVerifyDetailFiles(chinese: false, screenshotPrefix: "Denied Photos permission")
        for name in ["Layout-1.jpg", "Layout-2.jpg"] {
            let failedFile = app.staticTexts.matching(NSPredicate(
                format: "label == %@ AND value == %@", name, "Location Matched, but Output Failed"
            )).firstMatch
            assertReachable(failedFile, interactive: false)
        }
        let permissionFailures = app.staticTexts.matching(NSPredicate(
            format: "label == %@",
            "Could not save to Photos: ShutterMap does not have permission to add to the photo library."
        ))
        XCTAssertEqual(permissionFailures.count, 2,
                       "Each matched file must report the actual Photos permission failure")
        for index in 0..<2 {
            assertReachable(permissionFailures.element(boundBy: index), interactive: false)
        }
        saveScreenshot("Denied Photos permission reports unsaved copies")
    }

    func testRAWCopyDestinationCannotImportSidecarsToPhotos() {
        launch(state: "MixedRAWFiles", standalone: true, lifetimePurchase: true)
        let destination = app.buttons["photos.export-destination"].firstMatch
        assertReachable(destination)
        XCTAssertEqual(destination.value as? String, "Files")
        destination.tap()
        let photos = app.buttons["photos.export-to-library"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        XCTAssertFalse(photos.isEnabled)
        XCTAssertTrue(app.buttons["photos.export-to-folder"].firstMatch.isEnabled)
        saveScreenshot("RAW sidecars require a folder")
    }

    private func verifySeededCopiesExportToPhotos(standalone: Bool) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_EXPORT_UI_FIXTURE"] == "1")
        launch(state: "UndoFiles", standalone: standalone, lifetimePurchase: true)
        changeOutputMenu("photos.output-menu", to: "Export Copy")
        let destination = app.buttons["photos.export-destination"].firstMatch
        assertReachable(destination)
        XCTAssertEqual(destination.value as? String, "Photos")
        destination.tap()
        saveScreenshot("Inline destination menu offers Photos and Files")
        let photos = app.buttons["photos.export-to-library"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        photos.tap()
        XCTAssertEqual(destination.value as? String, "Photos")
        saveScreenshot("Photos library selected as export destination")
        let process = app.buttons["photos.process-action"].firstMatch
        process.tap()
        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        assertSummaryMetric("Matched", count: 2)
        XCTAssertTrue(summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "Processing Complete"
        )).firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Copies saved to Photos. Originals are unchanged."].firstMatch.exists)
        XCTAssertFalse(app.buttons["Open"].exists, "Photos export must not open a folder picker")
        let undo = app.buttons["photos.undo-action"].firstMatch
        let exportedStep = NSPredicate(format: "value == %@", "Undo steps available: 1")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exportedStep, object: undo)], timeout: 30), .completed)
        saveScreenshot("Matched copies saved to Photos")
        let clear = app.buttons["photos.clear-location-action"].firstMatch
        assertReachable(clear)
        clear.tap()
        let confirm = app.buttons["photos.confirm-clear-location"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let cleared = element("photos.location-removal-results")
        assertReachable(cleared, interactive: false)
        XCTAssertTrue(cleared.staticTexts["Processed 2 items; could not process 0 items"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["photos.share-cleared-copies"].exists,
                       "Clearing the selected source files modifies those files without exporting more copies")
        let clearedStep = NSPredicate(format: "value == %@", "Undo steps available: 2")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: clearedStep, object: undo)], timeout: 30), .completed)
        saveScreenshot("Selected source files cleared after Photos export; both steps remain undoable")
        assertReachable(undo)
        undo.tap()
        let confirmUndo = app.alerts.buttons["photos.confirm-undo"].firstMatch
        XCTAssertTrue(confirmUndo.waitForExistence(timeout: 5))
        confirmUndo.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exportedStep, object: undo)], timeout: 30), .completed)
        XCTAssertTrue(undo.isEnabled, "Undoing source-file clearing must preserve the earlier Photos export step")
        saveScreenshot("Source-file clearing undone; exported Photos copies remain")
    }

    private func verifySeededCopiesExportToChosenFolder(standalone: Bool) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_EXPORT_UI_FIXTURE"] == "1",
                          "Requires JPEGs with GPS in tmp/ShutterMap-UndoUIFixture and a dedicated export folder")
        let rootFixtureFolder = ProcessInfo.processInfo.environment["SHUTTERMAP_EXPORT_ROOT_FIXTURE_FOLDER"]
        if let rootFixtureFolder, rootFixtureFolder != "ShutterMap-Manual-Export-QA" {
            XCTFail("The root export fixture must name the independently verified ShutterMap-Manual-Export-QA directory")
            return
        }
        let folderName = rootFixtureFolder ?? "ShutterMap-Export-QA"
        launch(state: "UndoFiles", standalone: standalone, lifetimePurchase: true)
        changeOutputMenu("photos.output-menu", to: "Export Copy")
        let destination = app.buttons["photos.export-destination"].firstMatch
        assertReachable(destination)
        destination.tap()
        let files = app.buttons["photos.export-to-folder"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        let process = app.buttons["photos.process-action"].firstMatch
        XCTAssertTrue(app.buttons["Open"].firstMatch.waitForExistence(timeout: 10))

        let folder = app.cells.matching(NSPredicate(
            format: "label BEGINSWITH %@", folderName
        )).firstMatch
        let container = app.cells["ShutterMap, Container"].firstMatch
        let chosenFolderRoot = app.otherElements.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
            "DOC.browsingRoot ", "Title: \(folderName)"
        )).firstMatch
        func failFolderNavigation(_ reason: String) {
            saveScreenshot("Native export folder navigation failure")
            let tree = XCTAttachment(string: "\(reason)\n\(app.debugDescription)")
            tree.name = "Native export folder navigation accessibility"
            tree.lifetime = .keepAlways
            add(tree)
            XCTFail(reason)
        }
        func openFolderIcon(_ directory: XCUIElement, named name: String) -> Bool {
            guard directory.waitForExistence(timeout: 5) else {
                failFolderNavigation("The native picker must expose \(name)")
                return false
            }
            // In the actual Icon Mode snapshot, the tall cell's centre lands
            // on its title. Target its visible folder image, then verify the
            // resulting directory instead of repeating the same cell tap.
            let icon = directory.images.firstMatch
            guard icon.waitForExistence(timeout: 5), icon.isHittable,
                  directory.frame.contains(icon.frame),
                  applicationWindowFrame(in: app).contains(icon.frame) else {
                failFolderNavigation("The visible \(name) folder icon must be reachable")
                return false
            }
            icon.tap()
            return true
        }
        if !chosenFolderRoot.exists {
            if rootFixtureFolder != nil {
                // The independent File Provider fixture survives the app-data
                // UUID migrations caused by XCTest installation. Enter it from
                // its real top-level location; never fall back to app Documents.
                let browse = app.buttons["Browse"].firstMatch
                if browse.exists && browse.isHittable { browse.tap() }
                let local = app.cells["DOC.sidebar.item.On My iPhone"].firstMatch
                guard local.waitForExistence(timeout: 5), local.isHittable else {
                    failFolderNavigation("The native picker must expose the On My iPhone location")
                    return
                }
                local.tap()
            } else {
                if !folder.exists && !container.exists {
                    let browse = app.buttons["Browse"].firstMatch
                    if browse.exists && browse.isHittable { browse.tap() }
                    let local = app.cells.matching(NSPredicate(
                        format: "identifier BEGINSWITH %@", "DOC.sidebar.item.On My "
                    )).firstMatch
                    if local.exists && local.isHittable { local.tap() }
                }
                if !folder.waitForExistence(timeout: 5) {
                    guard openFolderIcon(container, named: "ShutterMap container") else { return }
                }
            }
            guard openFolderIcon(folder, named: folderName) else { return }
        }
        guard chosenFolderRoot.waitForExistence(timeout: 5) else {
            failFolderNavigation("Open must commit the actual \(folderName) directory")
            return
        }
        saveScreenshot("Choose the dedicated export folder")
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.isEnabled)
        open.tap()

        XCTAssertTrue(open.waitForNonExistence(timeout: 10),
                      "The native picker must finish before the app's destination is read")
        let committedDestination = NSPredicate(format: "value == %@", "Files")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: committedDestination, object: destination
        )], timeout: 10), .completed,
                       "Selecting a writable folder must commit the Files destination")
        XCTAssertEqual(element("photos.export-directory-name").label, folderName)
        XCTAssertFalse(element("photos.result-summary").exists,
                       "Choosing a destination must not start matching")
        assertReachable(process)
        process.tap()

        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        assertSummaryMetric("Matched", count: 2)
        XCTAssertTrue(summary.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "Processing Complete"
        )).firstMatch.waitForExistence(timeout: 30))
        let undo = app.buttons["photos.undo-action"].firstMatch
        let exportedStep = NSPredicate(format: "value == %@", "Undo steps available: 1")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exportedStep, object: undo)], timeout: 30), .completed)
        saveScreenshot("Copies exported directly to chosen folder")
        let clear = app.buttons["photos.clear-location-action"].firstMatch
        assertReachable(clear)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", folderName
        )).firstMatch.exists)
        clear.tap()
        let confirm = app.buttons["photos.confirm-clear-location"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let cleared = element("photos.location-removal-results")
        assertReachable(cleared, interactive: false)
        let complete = cleared.staticTexts["Processed 2 items; could not process 0 items"].firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["Cancel"].exists,
                       "Clearing the selected source files must not open another export folder prompt")
        XCTAssertFalse(app.buttons["photos.share-cleared-copies"].exists,
                       "Source-file clearing modifies the originals without exporting more copies")
        let clearedStep = NSPredicate(format: "value == %@", "Undo steps available: 2")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: clearedStep, object: undo)], timeout: 30), .completed)
        saveScreenshot("Selected source files cleared after folder export; both steps remain undoable")
        assertReachable(undo)
        undo.tap()
        let confirmUndo = app.alerts.buttons["photos.confirm-undo"].firstMatch
        XCTAssertTrue(confirmUndo.waitForExistence(timeout: 5))
        confirmUndo.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exportedStep, object: undo)], timeout: 30), .completed)
        XCTAssertTrue(undo.isEnabled, "Undoing source-file clearing must preserve the earlier folder export step")
        saveScreenshot("Source-file clearing undone; exported folder copies remain")
    }

    func testSeededNativePhotoPickerSelectionAndCancellation() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_EXPORT_UI_FIXTURE"] == "1",
                          "Requires a synthetic image in the simulator Photos library")
        launch(state: "Selected", standalone: true, lifetimePurchase: true)
        let photos = app.buttons["Photos"].firstMatch
        assertReachable(photos)
        saveScreenshot("Neutral Photos and Files source buttons")
        photos.tap()
        let pickerNavigation = app.navigationBars["Photos"].firstMatch
        let cancel = pickerNavigation.buttons["Cancel"].firstMatch
        // iOS 27 exposes the checkmark as Done; earlier pickers use Add.
        let confirmation = pickerNavigation.buttons.matching(NSPredicate(
            format: "label IN %@", ["Add", "Done"]
        )).firstMatch
        let syntheticPhoto = app.images.matching(NSPredicate(
            format: "label CONTAINS %@",
            "SYNTHETIC ShutterMap UI fixture 1; generated pixels; no personal media"
        )).firstMatch
        func failPickerSelection(_ reason: String) {
            saveScreenshot("Native Photos picker selection failure")
            let confirmationState = confirmation.exists
                ? "label=\(confirmation.label), enabled=\(confirmation.isEnabled), hittable=\(confirmation.isHittable), frame=\(confirmation.frame)"
                : "missing"
            let photoState = syntheticPhoto.exists
                ? "hittable=\(syntheticPhoto.isHittable), frame=\(syntheticPhoto.frame)"
                : "missing"
            let tree = XCTAttachment(string: """
                \(reason)
                Window: \(applicationWindowFrame(in: app))
                Synthetic photo: \(photoState)
                Picker confirmation: \(confirmationState)
                \(app.debugDescription)
                """)
            tree.name = "Native Photos picker selection accessibility"
            tree.lifetime = .keepAlways
            add(tree)
            XCTFail(reason)
        }
        guard cancel.waitForExistence(timeout: 10) else {
            failPickerSelection("The native Photos picker must expose its Cancel button")
            return
        }
        guard !confirmation.exists || !confirmation.isEnabled else {
            failPickerSelection("Picker confirmation must be absent or disabled before selecting an asset")
            return
        }
        // The real picker exposes the seeded image by its synthetic description.
        // Its first row is not at the old device-relative waterfall tile tap.
        guard syntheticPhoto.waitForExistence(timeout: 5), syntheticPhoto.isHittable else {
            failPickerSelection("The native Photos grid must expose the seeded synthetic photo")
            return
        }
        syntheticPhoto.tap()
        let selected = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                confirmation.exists && confirmation.isHittable && confirmation.isEnabled
            }, object: nil
        )], timeout: 5)
        guard selected == .completed else {
            failPickerSelection("Selecting the synthetic photo must enable Add or Done before cancellation")
            return
        }
        saveScreenshot("System Photos picker with synthetic photo selected and confirmation enabled")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("photos.selection-summary").label, "Selected, 2 photos",
                       "Cancelling the picker must preserve the existing app selection")
        let undo = app.buttons["photos.undo-action"].firstMatch
        XCTAssertEqual(undo.value as? String, "Undo steps available: 0")
        XCTAssertFalse(undo.isEnabled, "Cancelling the picker must not create an undo record")
        XCTAssertFalse(element("photos.result-summary").exists,
                       "Cancelling the picker must not start matching")
        XCTAssertFalse(element("photos.location-removal-results").exists,
                       "Cancelling the picker must not clear the original selection")
    }

    private func verifyExportFolderPickerCancellation(standalone: Bool) {
        launch(state: "Selected", standalone: standalone, lifetimePurchase: true)
        let destination = app.buttons["photos.export-destination"].firstMatch
        XCTAssertFalse(destination.exists, "Updating Photos does not require an export folder")
        changeOutputMenu("photos.output-menu", to: "Export Copy")
        assertReachable(destination)
        XCTAssertEqual(destination.label, "Choose Export Location")
        XCTAssertEqual(destination.value as? String, "Photos")
        XCTAssertFalse(app.buttons["Choose…"].exists,
                       "The current destination replaces the separate Choose button")
        saveScreenshot("Default Photos destination is directly tappable")

        let process = app.buttons["photos.process-action"].firstMatch
        let clear = app.buttons["photos.clear-location-action"].firstMatch
        for _ in 0..<2 {
            assertReachable(destination)
            destination.tap()
            let folder = app.buttons["photos.export-to-folder"].firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["photos.export-to-library"].firstMatch.isEnabled)
            saveScreenshot("Current destination opens Photos and Files menu")
            folder.tap()
            // iOS 27 presents a Close glyph at the browser root instead of
            // the older Cancel title. Both controls cancel this picker.
            let cancel = app.buttons.matching(NSPredicate(
                format: "label IN %@", ["Cancel", "Close"]
            )).firstMatch
            let open = app.buttons["Open"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 10))
            let pickerTree = XCTAttachment(string: app.debugDescription)
            pickerTree.name = "Native folder picker before cancellation"
            pickerTree.lifetime = .keepAlways
            add(pickerTree)
            // Files remembers a nested destination. On compact iPhone the
            // Cancel control is shown at the browser root, so navigate back
            // without selecting a directory before cancelling.
            for _ in 0..<5 {
                // The history button becomes Cancel after the browser root
                // transition. Wait for that change before querying Back again.
                if cancel.waitForExistence(timeout: 2) { break }
                let nativeBack = app.descendants(matching: .any)
                    .matching(identifier: "DOC.navBarButton.backInHistory").firstMatch
                let legacyBack = app.buttons.matching(NSPredicate(
                    format: "identifier == %@ OR label == %@", "BackButton", "Back"
                )).firstMatch
                let back = nativeBack.exists ? nativeBack : legacyBack
                guard back.exists else { break }
                back.tap()
            }
            XCTAssertTrue(cancel.waitForExistence(timeout: 10),
                          "Choosing Files must open the native folder picker")
            saveScreenshot("Native export folder picker")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Native export folder picker accessibility"
            tree.lifetime = .keepAlways
            add(tree)
            cancel.tap()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
            XCTAssertEqual(destination.value as? String, "Photos",
                           "Cancelling Files must preserve the Photos destination")
            XCTAssertFalse(element("photos.result-summary").exists,
                           "Cancelling folder selection must not start matching")
            XCTAssertFalse(element("photos.location-removal-results").exists,
                           "Cancelling folder selection must not clear photo locations")
            XCTAssertTrue(process.isEnabled)
            XCTAssertTrue(clear.isEnabled)
        }
        changeOutputMenu("photos.output-menu", to: "Update Photos")
        XCTAssertFalse(destination.exists)
        saveScreenshot("Update Photos hides the export location")
        changeOutputMenu("photos.output-menu", to: "Export Copy")
        assertReachable(destination)
        XCTAssertEqual(destination.value as? String, "Photos")
        saveScreenshot("Returning to Export Copy preserves the destination")
    }

    func testStandaloneOutputTransitionAfterCompletedResults() {
        verifyOutputTransitionAfterCompletedResults(standalone: true)
    }

    func testStandaloneDarkLargeTextOutputDestinationRemainsReachable() {
        launch(state: "Selected", chinese: true, dark: true, accessibilitySize: true, standalone: true)
        changeOutputMenu("photos.output-menu", to: "导出副本")
        assertReachable(element("photos.export-destination"))
        assertOutputDestinationLayout(isExpanded: true)
        assertReachable(element("photos.process-action"))
        saveScreenshot("Large text dark export destination and action")
        changeOutputMenu("photos.output-menu", to: "更新照片")
        assertOutputDestinationLayout(isExpanded: false)
        assertReachable(element("photos.metadata-header"), interactive: false)
    }

    func testWorkspaceOutputTransitionAfterCompletedResults() {
        verifyOutputTransitionAfterCompletedResults(standalone: false)
    }

    private func verifyOutputTransitionAfterCompletedResults(standalone: Bool) {
        launch(state: "Completed", chinese: true, standalone: standalone)
        assertReachable(element("photos.result-summary"), interactive: false)
        let control = app.segmentedControls["photos.output-menu"]
        assertReachable(control)
        let summary = element("photos.selection-summary").label
        for _ in 0..<3 {
            control.buttons["导出副本"].tap()
            assertOutputDestinationLayout(isExpanded: true)
            XCTAssertFalse(element("photos.result-summary").exists,
                           "Switching mode must remove the old result card")
            XCTAssertEqual(element("photos.selection-summary").label, summary)
            control.buttons["更新照片"].tap()
            assertOutputDestinationLayout(isExpanded: false)
        }
        saveScreenshot("Output transition after completed results")
    }

    private func assertOutputDestinationLayout(
        isExpanded: Bool, file: StaticString = #filePath, line: UInt = #line
    ) {
        let destination = element("photos.export-destination")
        if isExpanded {
            XCTAssertTrue(destination.exists, file: file, line: line)
            let row = element("photos.export-destination-row")
            let control = element("photos.output-menu")
            let process = element("photos.process-action")
            XCTAssertLessThanOrEqual(control.frame.maxY, row.frame.minY + 1, file: file, line: line)
            XCTAssertLessThanOrEqual(row.frame.maxY, process.frame.minY + 1, file: file, line: line)
            XCTAssertEqual(destination.value as? String, "照片", file: file, line: line)
        } else {
            XCTAssertFalse(destination.exists,
                           "The collapsed destination must leave the accessibility tree", file: file, line: line)
        }
        XCTAssertEqual(app.buttons.matching(identifier: "photos.process-action").count, 1,
                       "Mode changes must keep one primary action", file: file, line: line)
    }

    private func verifyNativeOutputSelection(standalone: Bool) {
        launch(state: "Selected", chinese: true, standalone: standalone)
        let control = element("photos.output-menu")
        assertReachable(control)
        let copy = app.segmentedControls["photos.output-menu"].buttons["导出副本"].firstMatch
        let update = app.segmentedControls["photos.output-menu"].buttons["更新照片"].firstMatch
        XCTAssertTrue(copy.exists && update.exists)
        XCTAssertLessThan(update.frame.midX, copy.frame.midX,
                          "Update Photos must be on the left, Export Copy on the right")
        XCTAssertTrue(update.isSelected)
        copy.tap()
        XCTAssertTrue(copy.isSelected)
        XCTAssertFalse(update.isSelected)
        assertOutputDestinationLayout(isExpanded: true)
        saveScreenshot("Native output copy selected")
        update.tap()
        XCTAssertTrue(update.isSelected)
        XCTAssertFalse(copy.isSelected)
        assertOutputDestinationLayout(isExpanded: false)
        saveScreenshot("Native output update selected")

        copy.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: 1)).tap()
        XCTAssertTrue(copy.isSelected, "The native thumb edge must remain tappable")
        update.tap()
        XCTAssertTrue(update.isSelected)

        update.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: copy.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
            ))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"), object: copy
        )], timeout: 5), .completed)
        XCTAssertFalse(update.isSelected)
        assertOutputDestinationLayout(isExpanded: true)
        XCTAssertFalse(element("photos.result-summary").exists,
                       "Changing output must not process the selected media")
        saveScreenshot("Native output dragged to copy")

        let originalY = control.frame.minY
        let copyright = app.textFields["metadata.copyright"].firstMatch
        let copyrightSwitch = app.switches["写入版权"].firstMatch
        var contentFitsViewport = false
        if standalone {
            let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
            let cards = element("photos.workspace-cards")
            contentFitsViewport = [cards, copyright, copyrightSwitch].allSatisfy { candidate in
                guard candidate.exists else { return false }
                let frame = candidate.frame
                return frame.width > 0 && frame.height > 0 && viewport.contains(frame)
            }
        }
        let start = copy.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -180)))
        XCTAssertTrue(copy.isSelected, "A vertical page scroll must not change output")
        // The system segmented control owns a drag that begins on a segment.
        // Scroll from the card's spacing instead; the iPad fixture fits on one
        // screen, while the iPhone page must reveal its remaining fields.
        let pageStart = control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -16))
        pageStart.press(forDuration: 0.1,
                        thenDragTo: pageStart.withOffset(CGVector(dx: 0, dy: -180)))
        XCTAssertTrue(copy.isSelected)
        if standalone {
            if contentFitsViewport {
                assertReachable(copyright)
                assertReachable(copyrightSwitch)
                XCTAssertTrue(copy.isSelected)
            } else {
                XCTAssertLessThan(control.frame.minY, originalY - 30,
                                  "Scrolling the card must reveal the remaining fields")
            }
        }
        saveScreenshot("Page scroll keeps native output selection")
    }

    func testChineseDarkAccessibilityPartialFailureAndDetailsRemainReachable() {
        launch(state: "Partial", chinese: true, dark: true, accessibilitySize: true)
        assertReachable(element("photos.selection-summary"), interactive: false)
        assertAlwaysVisibleConfiguration()
        assertReachable(element("photos.output-mode"))
        assertReachable(element("photos.process-action"))
        saveScreenshot("Chinese dark AX5 partial configuration")
        assertReachable(element("photos.result-summary"), interactive: false)
        assertSummaryMetric("匹配成功", count: 2)
        assertSummaryMetric("匹配失败", count: 0)
        saveScreenshot("Chinese dark AX5 partial results with failure")
        expandAndVerifyDetailFiles(chinese: true, screenshotPrefix: "Chinese dark AX5 partial")
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testEnglishPreflightFailuresRemainVisibleWithoutProcessAction() {
        launch(state: "Preflight")
        XCTAssertFalse(element("photos.process-action").exists)
        assertAlwaysVisibleConfiguration()
        saveScreenshot("English preflight configuration")
        assertReachable(element("photos.result-summary"), interactive: false)
        assertSummaryMetric("Not matched", count: 2)
        saveScreenshot("English preflight results")
        expandAndVerifyDetailFiles(chinese: false, screenshotPrefix: "English preflight")
        XCTAssertFalse(element("photos.process-action").exists,
                       "Two excluded load failures must not enable a zero-selection processing action")
        XCTAssertEqual(app.alerts.count, 0)
    }

    private func verifyCompletedSummary(standalone: Bool) {
        launch(state: "Completed", chinese: true, standalone: standalone)
        assertReachable(element("photos.selection-summary"), interactive: false)
        assertAlwaysVisibleConfiguration()
        assertReachable(element("photos.output-mode"))
        assertReachable(element("photos.process-action"))
        saveScreenshot("Chinese completed \(standalone ? "standalone" : "workspace") configuration")
        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        XCTAssertLessThan(summary.frame.height, 280,
                          "The normal-size result summary must remain compact, not a grid of tall count tiles")
        assertSummaryMetric("匹配成功", count: 2)
        assertSummaryMetric("匹配失败", count: 0)
        let details = app.buttons["photo-results-detail-toggle"].firstMatch
        assertReachable(details)
        let detailsGap = details.frame.minY - summary.frame.maxY
        XCTAssertGreaterThanOrEqual(detailsGap, 0,
                                    "Details must not overlap the last result count")
        XCTAssertLessThanOrEqual(detailsGap, 12,
                                 "Summary and details must not be separated by extra Form row padding")
        XCTAssertGreaterThanOrEqual(details.frame.height, 44,
                                    "Compact spacing must retain the details tap target")
        saveScreenshot("Chinese completed \(standalone ? "standalone" : "workspace") results")
        expandAndVerifyDetailFiles(chinese: true, screenshotPrefix: "Chinese completed")
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testRetryFailedPreservesSuccessfulResultAndBatchCount() {
        launch(state: "Partial", chinese: true, standalone: true, lifetimePurchase: true)
        let retry = app.buttons["photos.retry-failed"].firstMatch
        assertReachable(retry)
        XCTAssertTrue(retry.label.contains("1"))
        retry.tap()
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: retry)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 15), .completed)
        let summary = element("photos.result-summary")
        assertReachable(summary, interactive: false)
        assertSummaryMetric("匹配成功", count: 1)
        assertSummaryMetric("匹配失败", count: 1)
        XCTAssertTrue(retry.label.contains("1"), "Only the unresolved row should remain retryable")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "部分未完成"
        )).firstMatch.exists, "An unresolved batch must not claim processing is complete")
        saveScreenshot("Retry only failed retains successful row and two item batch")
    }

    private func launch(
        state: String,
        chinese: Bool = false,
        dark: Bool = false,
        accessibilitySize: Bool = false,
        standalone: Bool = false,
        lifetimePurchase: Bool = false,
        rightToLeft: Bool = false
    ) {
        isChinese = chinese
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestWorkspacePhotos", "-uiTestPhotoLayout\(state)",
            "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
            "-AppleLocale", chinese ? "zh_CN" : "en_US",
            "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO"
        ]
        if dark { app.launchArguments.append("-uiTestWorkspaceDarkAppearance") }
        if accessibilitySize { app.launchArguments.append("-uiTestCalendarAccessibilitySize") }
        if standalone { app.launchArguments.append("-uiTestStandalonePhotos") }
        if lifetimePurchase { app.launchArguments.append("-uiTestSettingsLifetime") }
        if rightToLeft {
            app.launchArguments += ["-AppleTextDirection", "YES",
                                    "-NSForceRightToLeftWritingDirection", "YES"]
        }
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()
        XCTAssertTrue(scrollView.waitForExistence(timeout: 10))
        XCTAssertFalse(element("tracks.page-scroll").exists,
                       "Photo layout tests must not silently use the calendar-only fixture")
        if !standalone {
            XCTAssertTrue(app.buttons[chinese ? "照片" : "Photos"].firstMatch.waitForExistence(timeout: 5))
        }
        saveScreenshot("\(state) \(chinese ? "Chinese" : "English") \(dark ? "dark" : "light") top")
    }

    private func assertAlwaysVisibleConfiguration() {
        let header = app.staticTexts["photos.metadata-header"].firstMatch
        assertReachable(header)
        XCTAssertFalse(app.buttons["photos.metadata-toggle"].exists,
                       "Metadata must remain visible without a disclosure button")
        XCTAssertEqual(header.label, isChinese ? "写入信息" : "Metadata",
                       "The metadata header must show only its title, without a field-name subtitle")
        XCTAssertFalse(["Expanded", "Collapsed", "已展开", "已折叠"]
            .contains(header.value as? String ?? ""))
        assertReachable(app.buttons[isChinese ? "了解写入信息" : "About Metadata"].firstMatch)
        assertReachable(app.textFields["metadata.author"].firstMatch)
        assertSourceProcessingOrderWhenVisible()
    }

    private func assertSourceProcessingOrderWhenVisible() {
        let processButtons = app.buttons.matching(identifier: "photos.process-action")
        if processButtons.count > 0 {
            XCTAssertEqual(processButtons.count, 1,
                           "Matching must have one primary action")
        }
        let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
        let usesPairedCards = element("photos.processing-card").exists
        let orderedIdentifiers = (usesPairedCards ? [
            "photos.track-source-card", "photos.source-header", "photos.selection-summary",
            "photos.metadata-header", "photos.output-mode", "photos.process-action", "photos.result-summary"
        ] : [
            "photos.source-header", "photos.selection-summary", "photos.output-mode",
            "photos.process-action", "photos.result-summary", "photos.track-source-card", "photos.metadata-header"
        ]).filter { $0 != "photos.result-summary" || element($0).exists }
        // Lazy Form/workspace rows can retain zero or stale offscreen frames.
        // Compare only two rows whose actual frames both overlap this viewport;
        // reachability is checked separately while scrolling to every control.
        for (earlierID, laterID) in zip(orderedIdentifiers, orderedIdentifiers.dropFirst()) {
            let earlier = element(earlierID)
            let later = element(laterID)
            guard earlier.exists, later.exists,
                  earlier.frame.width > 0, earlier.frame.height > 0,
                  later.frame.width > 0, later.frame.height > 0,
                  viewport.intersects(earlier.frame), viewport.intersects(later.frame),
                  earlier.frame.minX < later.frame.maxX,
                  later.frame.minX < earlier.frame.maxX else {
                continue
            }
            XCTAssertLessThan(earlier.frame.minY, later.frame.minY,
                              "Visible controls must follow their workspace reading order: \(earlierID) → \(laterID)")
        }
    }

    private func assertSummaryMetric(_ title: String, count: Int) {
        let metric = element("photos.result-summary").descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        assertReachable(metric, interactive: false)
        // Match the semantic title and number independently; do not couple the
        // test to punctuation or a compound accessibility label's word order.
        let text = [metric.label, metric.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(text.contains(title))
        XCTAssertNotNil(text.range(of: "(?<![0-9])\(count)(?![0-9])", options: .regularExpression),
                        "Wrong count for \(title): \(text)")
    }

    private func expandAndVerifyDetailFiles(chinese: Bool, screenshotPrefix: String) {
        let toggle = app.buttons["photo-results-detail-toggle"].firstMatch
        assertReachable(toggle)
        XCTAssertEqual(toggle.value as? String, chinese ? "已折叠" : "Collapsed")
        toggle.tap()
        let expanded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", chinese ? "已展开" : "Expanded"),
            object: toggle
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 5), .completed)
        for name in ["Layout-1.jpg", "Layout-2.jpg"] {
            let file = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@", name
            )).firstMatch
            assertReachable(file, interactive: false)
            saveScreenshot("\(screenshotPrefix) detail \(name)")
        }
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private var scrollView: XCUIElement {
        if app.launchArguments.contains("-uiTestWorkspaceSettings") {
            return app.launchArguments.contains("-uiTestStandaloneSettings")
                ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        }
        if app.launchArguments.contains("-uiTestStandalonePhotos") {
            return app.scrollViews["photos.standalone-scroll"].firstMatch
        }
        // A focused field adds a keyboard accessory ScrollView ahead of the
        // page in the accessibility tree. Bind to our content, not UI order.
        return app.scrollViews.containing(.any, identifier: "workspace.page-content").firstMatch
    }

    private func assertReachable(
        _ element: XCUIElement,
        interactive: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0..<16 {
            let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
            if element.exists && viewport.intersects(element.frame)
                && (!interactive || element.isHittable) { break }
            let scrollUp = !element.exists || element.frame.midY > viewport.midY
            scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: scrollUp ? 0.80 : 0.30))
                .press(forDuration: 0.1, thenDragTo: scrollView.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.94, dy: scrollUp ? 0.30 : 0.80)
                ))
        }
        guard element.exists else {
            saveScreenshot("Missing photo layout element")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Missing photo layout accessibility tree"
            tree.lifetime = .keepAlways
            add(tree)
            XCTFail("Missing photo layout element: \(element)", file: file, line: line)
            return
        }
        let viewport = scrollView.frame.intersection(applicationWindowFrame(in: app))
        if element.frame.minX < viewport.minX - 2 || element.frame.maxX > viewport.maxX + 2 {
            attachFrameDiagnostics(in: app, scrollView: scrollView, target: element,
                                   name: "Photo horizontal boundary")
        }
        XCTAssertGreaterThan(element.frame.width, 0, file: file, line: line)
        XCTAssertGreaterThan(element.frame.height, 0, file: file, line: line)
        XCTAssertTrue(viewport.intersects(element.frame), file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.minX, viewport.minX - 2, file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxX, viewport.maxX + 2, file: file, line: line)
        if interactive { XCTAssertTrue(element.isHittable, file: file, line: line) }
        assertSourceProcessingOrderWhenVisible()
    }

    private func saveScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Exercises the real iPad workspace branch rather than the standalone iPhone
/// fixture. The original CalendarGestureUITests remain unchanged below.
final class CalendarWorkspaceGestureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "Calendar workspace tests cover iPad; iPhone uses the standalone tracks page."
        )
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        launchWorkspace()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testWorkspaceHistoryRowSelectionUpdatesCalendarAndMapInLightAppearance() {
        assertWorkspaceHistoryRowSelectionRoundTrip(appearance: "Light")
    }

    func testWorkspaceCalendarSelectionSlidesAndCancelsOutside() {
        let day1 = calendarDay(containing: "September 1, 2026")
        XCTAssertTrue(day1.waitForExistence(timeout: 3))
        day1.tap()
        XCTAssertTrue(waitForSelection(day1))
        XCTAssertTrue(waitForMapDay("September 1, 2026"))
        saveScreenshot("First row date highlight has room for its glass rim")
        let day30 = calendarDay(containing: "September 30, 2026")
        let day29 = calendarDay(containing: "September 29, 2026")
        XCTAssertTrue(day30.waitForExistence(timeout: 3))
        XCTAssertTrue(day29.isHittable)
        day30.tap()
        XCTAssertTrue(waitForSelection(day30))
        let originalCalendar = calendarCard.frame
        let originalHistory = historyCard.frame
        day30.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.15, thenDragTo: day29.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(waitForMapDay("September 29, 2026"))
        XCTAssertTrue(waitForSelection(day29))
        XCTAssertFalse(day30.isSelected)
        assertFrame(calendarCard.frame, matches: originalCalendar)
        assertFrame(historyCard.frame, matches: originalHistory)
        saveScreenshot("Calendar slider selected September 29")

        let start = day29.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let outside = start.withOffset(CGVector(dx: calendarCard.frame.width, dy: 0))
        start.press(forDuration: 0.15, thenDragTo: outside,
            withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(waitForMapDay("September 29, 2026"))
        XCTAssertTrue(day29.isSelected)
        XCTAssertEqual(monthLabel.label, "September 2026")
        assertFrame(calendarCard.frame, matches: originalCalendar)
        saveScreenshot("Calendar slider cancelled outside the calendar")

        day30.tap()
        XCTAssertTrue(waitForMapDay("September 30, 2026"))
        XCTAssertTrue(day30.isSelected, "A cancelled scrub must not suppress the next date tap")
    }

    func testWorkspaceRoundedMapKeepsControlsReachableAfterPan() {
        let map = app.maps.firstMatch
        let summary = app.descendants(matching: .any)["tracks.map-summary"].firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(map.frame.width, 100)
        XCTAssertGreaterThan(map.frame.height, 100)
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: map.coordinate(
                withNormalizedOffset: CGVector(dx: 0.65, dy: 0.55)
            ))
        XCTAssertTrue(summary.exists)
        XCTAssertGreaterThan(summary.frame.width, 0)
        XCTAssertFalse(summary.frame.intersection(map.frame).intersection(app.frame).isEmpty)
        XCTAssertTrue(waitForMapDay("September 30, 2026"))
        let mapInfo = summary.buttons["About Map Coordinates"].firstMatch
        XCTAssertTrue(mapInfo.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(mapInfo.frame.width, 0)
        XCTAssertGreaterThan(mapInfo.frame.height, 0)
        XCTAssertTrue(app.frame.contains(mapInfo.frame))
        if mapInfo.isHittable {
            mapInfo.tap()
        } else {
            // Map overlays can expose a visible button without an AX hit point.
            // A real tap must still open its help before this test can pass.
            mapInfo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.staticTexts["Map Coordinates"].firstMatch.waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Workspace rounded map after pan"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testWorkspaceHistoryRowSelectionUpdatesCalendarAndMapInDarkAppearance() {
        app.terminate()
        launchWorkspace(extraArguments: ["-uiTestWorkspaceDarkAppearance"])
        assertWorkspaceHistoryRowSelectionRoundTrip(appearance: "Dark")
    }

    private func assertWorkspaceHistoryRowSelectionRoundTrip(appearance: String) {
        assertSeparateCardGeometry()
        let originalCalendarFrame = calendarCard.frame
        let originalHistoryFrame = historyCard.frame
        let september29 = calendarDay(containing: "September 29, 2026")
        let september30 = calendarDay(containing: "September 30, 2026")
        let row29 = historyDay(containing: "September 29, 2026")
        let row30 = historyDay(containing: "September 30, 2026")

        XCTAssertTrue(waitForMapDay("September 30, 2026"))
        XCTAssertTrue(waitForSelection(september30))
        XCTAssertFalse(september29.isSelected)
        XCTAssertTrue(row30.waitForExistence(timeout: 3))
        XCTAssertTrue(row30.isHittable)
        saveScreenshot("Workspace history \(appearance) initial September 30 selection")

        XCTAssertTrue(row29.waitForExistence(timeout: 3))
        XCTAssertTrue(row29.isHittable, "A non-first native history row must remain selectable")
        row29.tap()
        XCTAssertTrue(waitForMapDay("September 29, 2026"))
        XCTAssertTrue(waitForSelection(september29))
        XCTAssertFalse(september30.isSelected)
        XCTAssertEqual(monthLabel.label, "September 2026")
        assertFrame(calendarCard.frame, matches: originalCalendarFrame)
        assertFrame(historyCard.frame, matches: originalHistoryFrame)
        saveScreenshot("Workspace history \(appearance) selected September 29")

        XCTAssertTrue(row30.isHittable)
        row30.tap()
        XCTAssertTrue(waitForMapDay("September 30, 2026"))
        XCTAssertTrue(waitForSelection(september30))
        XCTAssertFalse(september29.isSelected)
        XCTAssertEqual(monthLabel.label, "September 2026")
        assertFrame(calendarCard.frame, matches: originalCalendarFrame)
        assertFrame(historyCard.frame, matches: originalHistoryFrame)
        saveScreenshot("Workspace history \(appearance) restored September 30 selection")
    }

    func testWorkspaceMonthBrowsingPreservesSelectedDayAndMap() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let august31 = calendarDay(containing: "August 31, 2026")
        XCTAssertTrue(august31.waitForExistence(timeout: 3))
        XCTAssertTrue(august31.isHittable)
        august31.tap()
        XCTAssertTrue(waitForMapDay("August 31, 2026"))
        XCTAssertTrue(waitForSelection(august31))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(firstDayRow.waitForExistence(timeout: 3))
        XCTAssertTrue(firstDayRow.label.contains("September"))
        XCTAssertTrue(waitForMapDay("August 31, 2026"))
        XCTAssertFalse(calendarDay(containing: "August 31, 2026").exists)
        XCTAssertFalse(calendarDay(containing: "September 30, 2026").isSelected)

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        XCTAssertTrue(waitForSelection(calendarDay(containing: "August 31, 2026")))
        XCTAssertTrue(waitForMapDay("August 31, 2026"))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        XCTAssertTrue(waitForMonth("September 2026"))
        let september1 = calendarDay(containing: "September 1, 2026")
        XCTAssertTrue(september1.waitForExistence(timeout: 3))
        XCTAssertTrue(september1.isHittable)
        september1.tap()
        XCTAssertTrue(waitForMapDay("September 1, 2026"))
    }

    func testWorkspaceFingerScrollChangesOnlyTheCalendarMonth() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalFrame = calendarRegion.frame
        let originalCardFrame = calendarCard.frame
        let originalHistoryFrame = historyCard.frame
        let originalMapDay = selectedMapDay.label

        // Cross the full six-week viewport below the month/weekday heading
        // rather than stopping at the deliberately continuous seam.
        dragCalendar(from: 0.90, to: 0.08)

        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(calendarRegion.frame.minY, originalFrame.minY, accuracy: 10)
        XCTAssertEqual(calendarRegion.frame.minX, originalFrame.minX, accuracy: 3)
        XCTAssertEqual(calendarRegion.frame.height, originalFrame.height, accuracy: 3)
        assertFrame(calendarCard.frame, matches: originalCardFrame)
        assertFrame(historyCard.frame, matches: originalHistoryFrame)
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        XCTAssertTrue(firstDayRow.label.contains("September"))
        assertSingleCalendarChrome()
    }

    func testWorkspaceSlowDragKeepsContinuousBoundaryVisible() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalFrame = calendarRegion.frame
        let originalMapDay = selectedMapDay.label
        saveScreenshot("Workspace August aligned")

        calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            .press(
                forDuration: 0.2,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)
                ),
                withVelocity: .slow,
                thenHoldForDuration: 0.3
            )

        // The calendar has a synthetic accessibility representation, so its
        // date frames cannot prove visual continuity. Retain real screenshots
        // for boundary/chrome inspection instead of asserting those frames.
        saveScreenshot("Workspace slow partial August September boundary")
        XCTAssertEqual(calendarRegion.frame.minY, originalFrame.minY, accuracy: 10)
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        assertSingleCalendarChrome()

        for _ in 0..<2 where monthLabel.label != "September 2026" {
            dragCalendar(from: 0.78, to: 0.08)
        }
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(calendarRegion.frame.minY, originalFrame.minY, accuracy: 10)
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        saveScreenshot("Workspace September after continuous drag")
    }

    func testWorkspaceCalendarSettlesOnWholeRows() {
        app.terminate()
        launchWorkspace(extraArguments: ["-uiTestCalendarRowSnap"])
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))

        let originalCalendarFrame = calendarCard.frame
        let originalHistoryFrame = historyCard.frame
        let originalMapDay = selectedMapDay.label

        func assertSettledRows() {
            var stableSince: TimeInterval?
            var stableOffset: Double?
            let aligned = NSPredicate { [self] _, _ in
                guard let metrics = CalendarRenderedRowMetrics(calendarRegion.value),
                      metrics.showsWholeDateAndCountRows else {
                    stableSince = nil
                    stableOffset = nil
                    return false
                }
                let now = ProcessInfo.processInfo.systemUptime
                if let stableSince, let stableOffset,
                   abs(metrics.offset - stableOffset) < 0.1 {
                    return now - stableSince >= 0.25
                }
                stableSince = now
                stableOffset = metrics.offset
                return false
            }
            XCTAssertEqual(
                XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                    predicate: aligned, object: calendarRegion
                )], timeout: 4),
                .completed,
                "Actual date and GPX count cells must fit at both viewport edges; metrics: \(calendarRegion.value ?? "missing")"
            )
            assertFrame(calendarCard.frame, matches: originalCalendarFrame)
            assertFrame(historyCard.frame, matches: originalHistoryFrame)
            XCTAssertEqual(selectedMapDay.label, originalMapDay)
        }

        func slowDrag(_ distance: CGFloat) {
            let start: CGFloat = distance > 0 ? 0.80 : 0.56
            calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start))
                .press(
                    forDuration: 0.1,
                    thenDragTo: calendarRegion.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: start - distance)
                    ),
                    withVelocity: .slow,
                    thenHoldForDuration: 0.2
                )
            assertSettledRows()
        }

        assertSettledRows()
        // Intentionally release between the date and count lines, including
        // a direction reversal rather than only full-row or full-month swipes.
        let smallDistances: [CGFloat] = [0.07, 0.11, -0.09]
        for distance in smallDistances {
            slowDrag(distance)
        }
        saveScreenshot("Workspace whole rows after small bidirectional drags")

        for attempt in 0..<4 where monthLabel.label != "September 2026" {
            slowDrag(0.24)
            saveScreenshot("Workspace aligned month boundary step \(attempt + 1)")
        }
        XCTAssertTrue(waitForMonth("September 2026"))
        assertSettledRows()
        slowDrag(-0.13)
        assertSingleCalendarChrome()
        saveScreenshot("Workspace whole rows after reversing across month boundary")
    }

    func testWorkspaceEnglishChromeFitsAndUsesOneHeader() {
        XCTAssertEqual(monthLabel.label, "September 2026")
        assertMobileCalendarHasNoPagingButtons(in: app)
        assertHeaderFits()
        assertSingleCalendarChrome()
        assertSeparateCardGeometry()
        assertTrackHeadersKeepGPXActionsOut()
        saveScreenshot("Workspace English portrait")
    }

    func testWorkspaceChineseLandscapeUsesCleanAlignedHeadersAndInsetMap() {
        app.terminate()
        XCUIDevice.shared.orientation = .landscapeLeft
        launchWorkspace(language: "zh-Hans", locale: "zh_CN", month: "2026年9月",
                        extraArguments: ["-uiTestCalendarChineseDateRows"])
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        saveScreenshot("Workspace Chinese landscape before clean layout assertions")
        assertCleanSideBySideWorkspace(chinese: true, expectedPointCount: 13)
        saveScreenshot("Workspace Chinese landscape clean headers and aligned inset map")
    }

    func testWorkspaceEnglishPortraitUsesCleanAlignedHeadersAndInsetMap() {
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        saveScreenshot("Workspace English portrait before clean layout assertions")
        assertCleanSideBySideWorkspace(chinese: false, expectedPointCount: 1)
        saveScreenshot("Workspace English portrait clean headers and aligned inset map")
    }

    private func assertCleanSideBySideWorkspace(
        chinese: Bool,
        expectedPointCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let fixture = app.descendants(matching: .any)["tracks.workspace-fixture"].firstMatch
        let sidebarHeader = app.descendants(matching: .any)["tracks.workspace-sidebar-header"].firstMatch
        let mapHeader = app.descendants(matching: .any)["tracks.workspace-map-header"].firstMatch
        let title = app.staticTexts["tracks.workspace-title"].firstMatch
        let map = app.maps.firstMatch
        let mapSummary = app.descendants(matching: .any)["tracks.map-summary"].firstMatch
        for element in [fixture, sidebarHeader, mapHeader, title, map, mapSummary] {
            XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        }
        assertSeparateCardGeometry(file: file, line: line)
        XCTAssertEqual(title.label, chinese ? "轨迹" : "Tracks", file: file, line: line)
        XCTAssertTrue(sidebarHeader.staticTexts["tracks.workspace-title"].exists,
                      file: file, line: line)
        XCTAssertTrue(mapHeader.staticTexts["tracks.workspace-selected-day"].exists,
                      file: file, line: line)

        // Only the section/date heading and its action belong in either bar.
        // Day totals and location/time subtitles remain in content, not chrome.
        for (header, allowedTitles) in [
            (sidebarHeader, [title.label]),
            (mapHeader, [selectedMapDay.label])
        ] {
            let extraText = header.staticTexts.allElementsBoundByIndex.map(\.label)
                .filter { !$0.isEmpty && !allowedTitles.contains($0) }
            XCTAssertTrue(extraText.isEmpty, "Unexpected header subtitle: \(extraText)",
                          file: file, line: line)
        }

        // This helper is deliberately restricted to normal-size side-by-side
        // layouts. AX and constrained windows retain their natural stacked
        // headers and are covered by the existing reachability tests.
        // The date retains its existing minimum scale. Both title centers
        // must still align in this isolated calendar workspace fixture.
        XCTAssertEqual(title.frame.midY, selectedMapDay.frame.midY, accuracy: 1,
                       "The two visible headings must share a vertical center", file: file, line: line)
        if chinese {
            XCTAssertEqual(title.frame.height, selectedMapDay.frame.height, accuracy: 1,
                           "The Chinese headings must keep the same visible text size", file: file, line: line)
        } else {
            XCTAssertGreaterThanOrEqual(selectedMapDay.frame.height + 1, title.frame.height * 0.8,
                                        "The English date must stay within its existing minimum scale", file: file, line: line)
            XCTAssertLessThanOrEqual(selectedMapDay.frame.height, title.frame.height + 1,
                                     "The English date must not exceed the section title's text size", file: file, line: line)
        }

        // Use the rendered Map and styled cards, not transparent-header or
        // synthetic calendar-date frames, to verify the actual content insets.
        XCTAssertEqual(calendarCard.frame.minX - fixture.frame.minX, 16, accuracy: 1,
                       file: file, line: line)
        XCTAssertEqual(map.frame.minX - calendarCard.frame.maxX, 16, accuracy: 1,
                       "Side-by-side cards share one 16-point gap",
                       file: file, line: line)
        XCTAssertEqual(fixture.frame.maxX - map.frame.maxX, 16, accuracy: 1,
                       file: file, line: line)
        XCTAssertEqual(map.frame.minY, calendarCard.frame.minY, accuracy: 1,
                       file: file, line: line)
        // Compare the actual styled containers without fixture safe-area bounds.
        XCTAssertEqual(map.frame.maxY, historyCard.frame.maxY, accuracy: 1,
                       "The map and date card must share the same bottom edge",
                       file: file, line: line)
        XCTAssertGreaterThan(map.frame.width, 100, file: file, line: line)
        XCTAssertGreaterThan(map.frame.height, 100, file: file, line: line)

        let rowSummary = firstDayRow.label
        let mapSummaryText = ([mapSummary.label]
            + mapSummary.descendants(matching: .any).allElementsBoundByIndex.map(\.label))
            .joined(separator: " ")
        for summary in [rowSummary, mapSummaryText] {
            XCTAssertNotNil(summary.range(
                of: #"(?<!\d)\#(expectedPointCount)\s*(?:个地点|Locations?)"#,
                options: [.regularExpression, .caseInsensitive]
            ), "Location counts must remain available in history and the map summary",
            file: file, line: line)
            XCTAssertNotNil(summary.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression),
                            "Missing recording time: \(summary)", file: file, line: line)
            let timeRange = summary.range(
                of: #"\d{1,2}:\d{2}.*[–—-].*\d{1,2}:\d{2}"#,
                options: .regularExpression
            )
            XCTAssertEqual(timeRange != nil, expectedPointCount > 1,
                           "A day with \(expectedPointCount) recorded locations: \(summary)",
                           file: file, line: line)
        }
        XCTAssertTrue(mapSummary.isHittable, file: file, line: line)
        XCTAssertFalse(app.buttons["workspace.sync"].exists,
                       "The isolated calendar fixture has no root-owned Sync action", file: file, line: line)
        for title in [chinese ? "导入 GPX" : "Import GPX",
                      chinese ? "分享 GPX" : "Share GPX",
                      chinese ? "导出 GPX" : "Export GPX"] {
            XCTAssertFalse(app.buttons[title].exists,
                           "Tracks must expose Sync alone", file: file, line: line)
        }
    }

    func testWorkspaceCalendarAndHistoryAreSeparateAlignedCards() {
        assertSeparateCardGeometry()
        let originalCalendarFrame = calendarCard.frame
        let originalHistoryFrame = historyCard.frame
        let originalMapDay = selectedMapDay.label

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        assertSeparateCardGeometry()
        assertFrame(calendarCard.frame, matches: originalCalendarFrame)
        assertFrame(historyCard.frame, matches: originalHistoryFrame)
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        assertLastAugustRowFitsInsideCalendarCard()
        saveScreenshot("Workspace separate six-week calendar and history cards")
    }

    func testWorkspaceHistoryScrollDoesNotMoveCalendarOrChangeSelection() {
        assertSeparateCardGeometry()
        let originalCalendarFrame = calendarCard.frame
        let originalHistoryFrame = historyCard.frame
        let originalMonth = monthLabel.label
        let originalMapDay = selectedMapDay.label
        let originalIdentifier = firstDayRow.identifier
        XCTAssertFalse(originalIdentifier.isEmpty)
        // A firstMatch query can resolve to a different date after scrolling.
        let originalRow = app.descendants(matching: .any)
            .matching(identifier: originalIdentifier).firstMatch
        XCTAssertTrue(originalRow.isHittable)
        let originalRowMinY = originalRow.frame.minY

        historyCard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            .press(
                forDuration: 0.1,
                thenDragTo: historyCard.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)
                )
            )

        let moved = NSPredicate { object, _ in
            guard let row = object as? XCUIElement else { return false }
            return !row.exists || !row.isHittable || row.frame.minY < originalRowMinY - 30
        }
        XCTAssertEqual(XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: moved, object: originalRow)],
            timeout: 4
        ), .completed, "Dragging history must actually scroll its date rows")
        assertFrame(calendarCard.frame, matches: originalCalendarFrame)
        assertFrame(historyCard.frame, matches: originalHistoryFrame)
        XCTAssertEqual(monthLabel.label, originalMonth)
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        XCTAssertTrue(monthLabel.isHittable)
        assertSingleCalendarChrome()
        saveScreenshot("Workspace history scrolled independently of calendar")
    }

    func testWorkspaceAccessibilityLayoutKeepsBothCardsAndLastWeekReachable() {
        app.terminate()
        launchWorkspace(extraArguments: ["-uiTestCalendarAccessibilitySize"])
        assertSeparateCardGeometry()
        assertHeaderFits()
        XCTAssertTrue(monthLabel.isHittable)
        assertMobileCalendarHasNoPagingButtons(in: app)
        let sidebarHeader = app.descendants(matching: .any)["tracks.workspace-sidebar-header"].firstMatch
        XCTAssertFalse(sidebarHeader.buttons["workspace.sync"].exists,
                       "Sync ownership is exercised in the real persistent workspace tests")
        XCTAssertFalse(app.buttons["Import GPX"].exists)
        XCTAssertFalse(app.buttons["Share GPX"].exists)
        XCTAssertFalse(app.buttons["Export GPX"].exists)
        let calendarFrameBeforeMonthSwipe = calendarCard.frame
        let historyFrameBeforeMonthSwipe = historyCard.frame
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        assertFrame(calendarCard.frame, matches: calendarFrameBeforeMonthSwipe)
        assertFrame(historyCard.frame, matches: historyFrameBeforeMonthSwipe)
        assertSeparateCardGeometry()
        assertLastAugustRowFitsInsideCalendarCard()
        assertHistoryHasReachableRow()
        saveScreenshot("Workspace accessibility XXXL separate cards")

        let mapHeader = app.descendants(matching: .any)["tracks.workspace-map-header"]
        XCTAssertTrue(mapHeader.waitForExistence(timeout: 3))
        XCTAssertGreaterThanOrEqual(mapHeader.frame.minY, historyCard.frame.maxY - 1,
                                   "The naturally sized map header must not overlap the date card")
        XCTAssertFalse(mapHeader.buttons["Import GPX"].exists)
        XCTAssertFalse(mapHeader.buttons["Share GPX"].exists,
                       "The stacked map header must not repeat the top-row actions")
        XCTAssertFalse(mapHeader.buttons["workspace.sync"].exists,
                       "The stacked map header must not repeat Sync")
        let workspaceScroll = app.scrollViews.containing(
            .any, identifier: "tracks.workspace-map-header"
        ).firstMatch
        XCTAssertTrue(workspaceScroll.waitForExistence(timeout: 3))
        let originalMonth = monthLabel.label
        let originalSelection = selectedMapDay.label
        for _ in 0..<6 {
            let viewport = workspaceScroll.frame.intersection(app.frame)
            if viewport.contains(mapHeader.frame) { break }
            // The 12-point outer gutter is outside both nested calendar/history
            // scrollers; dragging here must move the complete workspace page.
            workspaceScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.82))
                .press(forDuration: 0.1, thenDragTo: workspaceScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.005, dy: 0.3)
                ))
        }
        let viewport = workspaceScroll.frame.intersection(app.frame)
        XCTAssertTrue(viewport.contains(mapHeader.frame), "The full map header must be reachable")
        XCTAssertGreaterThanOrEqual(mapHeader.frame.minY, historyCard.frame.maxY - 1)
        XCTAssertEqual(monthLabel.label, originalMonth)
        XCTAssertEqual(selectedMapDay.label, originalSelection)
        saveScreenshot("Workspace accessibility XXXL date-only map header fully visible")

        let mapSummary = app.descendants(matching: .any)["tracks.map-summary"]
        let pointControls = app.descendants(matching: .any)["tracks.map-point-controls"]
        XCTAssertTrue(mapSummary.waitForExistence(timeout: 3))
        XCTAssertTrue(pointControls.waitForExistence(timeout: 3))
        XCTAssertLessThanOrEqual(mapSummary.frame.maxY + 4, pointControls.frame.minY,
                                 "Enlarged map overlays must not cover one another")
        for _ in 0..<4 {
            let mapViewport = workspaceScroll.frame.intersection(app.frame)
            if mapViewport.contains(mapSummary.frame) && mapViewport.contains(pointControls.frame) { break }
            // Start on the map's title padding, not on the interactive Map,
            // whose pan gesture correctly belongs to the map itself.
            mapHeader.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: workspaceScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.005, dy: 0.05)
                ))
        }
        let mapViewport = workspaceScroll.frame.intersection(app.frame)
        XCTAssertTrue(mapViewport.contains(mapSummary.frame))
        XCTAssertTrue(mapViewport.contains(pointControls.frame))
        saveScreenshot("Workspace accessibility XXXL map overlays separated")
    }

    func testWorkspaceNarrowLayoutKeepsBothCardsAndLastWeekReachable() {
        app.terminate()
        launchWorkspace(extraArguments: ["-uiTestCalendarWorkspaceNarrow"])
        XCTAssertLessThanOrEqual(calendarCard.frame.width, 540,
                                 "This test must exercise the constrained iPad workspace")
        assertSeparateCardGeometry()
        assertHeaderFits()
        assertTrackHeadersKeepGPXActionsOut()
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        assertSeparateCardGeometry()
        assertLastAugustRowFitsInsideCalendarCard()
        assertHistoryHasReachableRow()
        let selectedDay = selectedMapDay.label
        let calendarFrame = calendarCard.frame
        let historyFrame = historyCard.frame
        for attempt in 0..<2 {
            dragCalendar(from: 0.78, to: 0.18)
            if attempt == 0 {
                saveScreenshot("Workspace narrow iPad first continuous drag")
            }
            let reachedSeptember = waitForMonth("September 2026")
            assertFrame(calendarCard.frame, matches: calendarFrame)
            assertFrame(historyCard.frame, matches: historyFrame)
            XCTAssertEqual(selectedMapDay.label, selectedDay)
            if reachedSeptember { break }
        }
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(selectedMapDay.label, selectedDay)
        assertSeparateCardGeometry()
        saveScreenshot("Workspace narrow iPad separate cards")
    }

    func testWorkspaceNarrowLandscapeKeepsBothCardsAndLastWeekReachable() {
        app.terminate()
        XCUIDevice.shared.orientation = .landscapeLeft
        launchWorkspace(extraArguments: ["-uiTestCalendarWorkspaceNarrow"])
        XCTAssertGreaterThan(app.frame.width, app.frame.height,
                             "The narrow workspace must also have a short landscape viewport")
        XCTAssertLessThanOrEqual(calendarCard.frame.width, 540)
        saveDiagnosticState("Workspace narrow landscape before layout assertions")
        assertSeparateCardGeometry()
        assertHeaderFits()
        assertTrackHeadersKeepGPXActionsOut()
        XCTAssertTrue(monthLabel.isHittable)
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        assertSeparateCardGeometry()
        assertLastAugustRowFitsInsideCalendarCard()
        assertHistoryHasReachableRow()
        let selectedDay = selectedMapDay.label
        let calendarFrame = calendarCard.frame
        let historyFrame = historyCard.frame
        for attempt in 0..<2 {
            dragCalendar(from: 0.78, to: 0.18)
            if attempt == 0 {
                saveScreenshot("Workspace narrow landscape first continuous drag")
            }
            let reachedSeptember = waitForMonth("September 2026")
            assertFrame(calendarCard.frame, matches: calendarFrame)
            assertFrame(historyCard.frame, matches: historyFrame)
            XCTAssertEqual(selectedMapDay.label, selectedDay)
            if reachedSeptember { break }
        }
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(selectedMapDay.label, selectedDay)
        assertSeparateCardGeometry()
        saveScreenshot("Workspace narrow landscape separate cards")
    }

    func testWorkspaceChineseChromeFitsAndUsesOneHeader() {
        app.terminate()
        launchWorkspace(language: "zh-Hans", locale: "zh_CN", month: "2026年9月")
        assertMobileCalendarHasNoPagingButtons(in: app)
        assertHeaderFits()
        assertSingleCalendarChrome()
        assertSeparateCardGeometry()
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("2026年8月"))
        saveScreenshot("Workspace Simplified Chinese August")
    }

    func testWorkspaceLandscapeKeepsCalendarSelectionAndRowsReachable() {
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(firstDayRow.waitForExistence(timeout: 3))
        assertHeaderFits()
        assertSingleCalendarChrome()
        assertSeparateCardGeometry()
        assertTrackHeadersKeepGPXActionsOut()
        let originalMapDay = selectedMapDay.label
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        XCTAssertEqual(selectedMapDay.label, originalMapDay)
        XCTAssertTrue(firstDayRow.label.contains("August"))
        XCTAssertTrue(monthLabel.isHittable)
        assertMobileCalendarHasNoPagingButtons(in: app)
        assertLastAugustRowFitsInsideCalendarCard()
        assertHistoryHasReachableRow()
        saveScreenshot("Workspace English landscape August")
    }

    private func launchWorkspace(
        language: String = "en",
        locale: String = "en_US",
        month: String = "September 2026",
        extraArguments: [String] = []
    ) {
        app.launchArguments = [
            "-uiTestCalendarGesture",
            "-uiTestCalendarWorkspace",
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale
        ] + extraArguments
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()
        assertLaunchElement(
            app.descendants(matching: .any)["tracks.workspace-fixture"],
            named: "workspace fixture"
        )
        assertLaunchElement(calendarCard, named: "calendar card")
        assertLaunchElement(historyCard, named: "history card")
        assertLaunchElement(selectedMapDay, named: "selected map day")
        let hasExpectedMonth = waitForMonth(month)
        if !hasExpectedMonth { saveDiagnosticState("Workspace setup unexpected month") }
        XCTAssertTrue(hasExpectedMonth)
        XCTAssertFalse(
            app.descendants(matching: .any)["tracks.page-scroll"].exists,
            "Workspace tests must not accidentally launch the standalone iPhone list"
        )
    }

    private var calendarRegion: XCUIElement {
        // SwiftUI exposes the calendar representation and its styled wrapper
        // as one accessibility node; its outer card identifier is authoritative.
        calendarCard
    }

    private var calendarCard: XCUIElement {
        app.descendants(matching: .any)["tracks.calendar-card"]
    }

    private var historyCard: XCUIElement {
        app.descendants(matching: .any)["tracks.history-card"]
    }

    private var monthLabel: XCUIElement {
        app.staticTexts["track-calendar-month"]
    }

    private var selectedMapDay: XCUIElement {
        app.staticTexts["tracks.workspace-selected-day"]
    }

    private var firstDayRow: XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "tracks.workspace-day-row-")
        ).firstMatch
    }

    private func historyDay(containing dateText: String) -> XCUIElement {
        historyCard.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS[c] %@",
            "tracks.workspace-day-row-", dateText
        )).firstMatch
    }

    private func calendarDay(containing dateText: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS[c] %@",
            "track-calendar-day-", dateText
        )).firstMatch
    }

    private func dragCalendar(from start: CGFloat, to end: CGFloat) {
        calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start))
            .press(
                forDuration: 0.1,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: end)
                )
            )
    }

    private func waitForMonth(_ month: String) -> Bool {
        var stableSince: TimeInterval?
        let element = monthLabel
        // Passing an XCUIElement as the expectation object makes XCTest dump
        // its full tree after a false sample, consuming the stability deadline.
        let predicate = NSPredicate { _, _ in
            guard element.exists, element.label == month else {
                stableSince = nil
                return false
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let stableSince {
                return now - stableSince >= 0.6
            }
            stableSince = now
            return false
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: 5
        ) == .completed
    }

    private func waitForMapDay(_ dateText: String) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return element.exists && element.label.contains(dateText)
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: selectedMapDay)],
            timeout: 3
        ) == .completed
    }

    private func waitForSelection(_ element: XCUIElement) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return element.exists && element.isSelected
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
            timeout: 3
        ) == .completed
    }

    private func assertHeaderFits(file: StaticString = #filePath, line: UInt = #line) {
        let titleFrame = monthLabel.frame
        let cardBounds = calendarCard.frame.insetBy(dx: -1, dy: -1)
        XCTAssertGreaterThan(titleFrame.width, 0, file: file, line: line)
        XCTAssertTrue(cardBounds.contains(titleFrame),
                      "The complete month title must stay inside the calendar card",
                      file: file, line: line)
        assertMobileCalendarHasNoPagingButtons(in: app, file: file, line: line)
    }

    private func assertSeparateCardGeometry(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(calendarCard.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertTrue(historyCard.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertEqual(app.descendants(matching: .any)
            .matching(identifier: "tracks.calendar-card").count, 1, file: file, line: line)
        XCTAssertEqual(app.descendants(matching: .any)
            .matching(identifier: "tracks.history-card").count, 1, file: file, line: line)
        // Measure the styled containers, not a date label's text frame. SwiftUI
        // may merge the calendar's representation into its outer card node.
        let calendarFrame = calendarCard.frame
        let historyFrame = historyCard.frame
        XCTAssertGreaterThan(calendarFrame.width, 0, file: file, line: line)
        XCTAssertGreaterThan(historyFrame.height, 44, file: file, line: line)
        XCTAssertEqual(calendarFrame.minX, historyFrame.minX, accuracy: 1,
                       file: file, line: line)
        XCTAssertEqual(calendarFrame.maxX, historyFrame.maxX, accuracy: 1,
                       file: file, line: line)
        XCTAssertEqual(historyFrame.minY - calendarFrame.maxY, 16, accuracy: 1,
                       "Independent grouped cards must use the shared section gap",
                       file: file, line: line)
        XCTAssertFalse(calendarFrame.intersects(historyFrame), file: file, line: line)
        XCTAssertTrue(calendarCard.descendants(matching: .any)
            .matching(identifier: "track-calendar-month").firstMatch.exists,
                      file: file, line: line)
        XCTAssertFalse(historyCard.descendants(matching: .any)
            .matching(identifier: "track-calendar-month").firstMatch.exists,
                       file: file, line: line)
        XCTAssertFalse(calendarCard.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "tracks.workspace-day-row-"
        )).firstMatch.exists, file: file, line: line)
        assertHistoryHasReachableRow(file: file, line: line)
    }

    private func assertHistoryHasReachableRow(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let row = firstDayRow
        XCTAssertTrue(row.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertTrue(row.isHittable, "The history card must retain a usable date row",
                      file: file, line: line)
        XCTAssertGreaterThanOrEqual(row.frame.minY, historyCard.frame.minY - 1,
                                    file: file, line: line)
        XCTAssertLessThanOrEqual(row.frame.maxY, historyCard.frame.maxY + 1,
                                 "The first row must fit within the date card",
                                 file: file, line: line)
        XCTAssertFalse(app.descendants(matching: .any)["tracks.sync-status"].exists,
                       "The workspace must not show a bottom sync status", file: file, line: line)
        XCTAssertFalse(historyCard.descendants(matching: .any)["tracks.sync-status"].exists,
                       "The date card must not contain a bottom sync status", file: file, line: line)
    }

    private func assertLastAugustRowFitsInsideCalendarCard(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let lastDay = calendarDay(containing: "August 31, 2026")
        XCTAssertTrue(lastDay.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertTrue(lastDay.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(lastDay.frame.height, 44 - 1e-6, file: file, line: line)
        XCTAssertGreaterThanOrEqual(lastDay.frame.minY, calendarCard.frame.minY,
                                    file: file, line: line)
        XCTAssertLessThanOrEqual(lastDay.frame.maxY, calendarCard.frame.maxY + 1,
                                 "The sixth calendar week must fit inside its own card",
                                 file: file, line: line)
    }

    private func assertTrackHeadersKeepGPXActionsOut(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let sidebarHeader = app.descendants(matching: .any)["tracks.workspace-sidebar-header"].firstMatch
        let mapHeader = app.descendants(matching: .any)["tracks.workspace-map-header"].firstMatch
        XCTAssertTrue(sidebarHeader.exists, file: file, line: line)
        XCTAssertTrue(mapHeader.exists, file: file, line: line)
        XCTAssertFalse(app.buttons["workspace.sync"].exists,
                       "The isolated calendar fixture does not reserve a root-owned Sync action",
                       file: file, line: line)
        for title in ["Import GPX", "Share GPX", "Export GPX"] {
            XCTAssertFalse(app.buttons[title].exists,
                           "GPX file actions belong on Match", file: file, line: line)
        }
    }

    private func assertFrame(
        _ actual: CGRect,
        matches expected: CGRect,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 2, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 2, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 2, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 2, file: file, line: line)
    }

    private func assertSingleCalendarChrome(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(app.descendants(matching: .any)
            .matching(identifier: "track-calendar-month").count,
                       1, file: file, line: line)
        assertMobileCalendarHasNoPagingButtons(in: app, file: file, line: line)
    }

    private func saveScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertLaunchElement(
        _ element: XCUIElement,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let exists = element.waitForExistence(timeout: 8)
        if !exists { saveDiagnosticState("Workspace setup missing \(name)") }
        XCTAssertTrue(exists, "Missing \(name)", file: file, line: line)
    }

    private func saveDiagnosticState(_ name: String) {
        saveScreenshot(name)
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = "\(name) accessibility tree"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Reproduces the Chinese two-month history and multi-digit point counts from
/// the reported layout. Each presentation is launched once for the full path.
final class CalendarChineseDateRowUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testChineseStandaloneCalendarKeepsDatesAboveCounts() {
        verifyChineseDateRows(workspace: false)
    }

    func testChineseWorkspaceCalendarKeepsDatesAboveCounts() {
        verifyChineseDateRows(workspace: true)
    }

    private func verifyChineseDateRows(workspace: Bool) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestCalendarChineseDateRows",
            "-uiTestCalendarRowSnap", "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        if workspace { app.launchArguments.append("-uiTestCalendarWorkspace") }
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()

        let calendarRegion = app.descendants(matching: .any).matching(identifier:
            workspace ? "tracks.calendar-card" : "track-calendar-region"
        ).firstMatch
        let monthLabel = app.staticTexts["track-calendar-month"].firstMatch
        let prefix = workspace ? "Chinese workspace" : "Chinese standalone"
        XCTAssertTrue(calendarRegion.waitForExistence(timeout: 15))
        XCTAssertTrue(monthLabel.waitForExistence(timeout: 5))
        assertMobileCalendarHasNoPagingButtons(in: app)
        let originalTop = calendarRegion.frame.minY
        let selectedMapDay = app.staticTexts["tracks.workspace-selected-day"].firstMatch
        let originalMapDay = workspace ? selectedMapDay.label : ""

        func screenshot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "\(prefix) \(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        func assertMonth(_ title: String) {
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", title), object: monthLabel
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 5), .completed)
        }

        func assertWholeRows(_ stage: String) {
            // Materialize the cold accessibility value before starting the
            // stability window; one cold snapshot can consume that whole window.
            let firstValue = calendarRegion.value
            let firstMetrics = CalendarRenderedRowMetrics(firstValue)
            let firstReadAt = ProcessInfo.processInfo.systemUptime
            var stableSince: TimeInterval? = firstMetrics?.showsWholeDateAndCountRows == true
                ? firstReadAt : nil
            var stableOffset: Double? = firstMetrics?.showsWholeDateAndCountRows == true
                ? firstMetrics?.offset : nil
            var samples: [String] = ["\(firstReadAt): first \(firstValue ?? "missing"), wholeRows=\(firstMetrics?.showsWholeDateAndCountRows ?? false)"]
            if stableSince != nil { Thread.sleep(forTimeInterval: 0.3) }
            let settled = NSPredicate { _, _ in
                let value = calendarRegion.value
                let now = ProcessInfo.processInfo.systemUptime
                let metrics = CalendarRenderedRowMetrics(value)
                samples.append("\(now): \(value ?? "missing"), wholeRows=\(metrics?.showsWholeDateAndCountRows ?? false)")
                guard let metrics, metrics.showsWholeDateAndCountRows else {
                    stableSince = nil
                    stableOffset = nil
                    return false
                }
                if let stableSince, let stableOffset,
                   abs(metrics.offset - stableOffset) < 0.1 {
                    return now - stableSince >= 0.25
                }
                stableSince = now
                stableOffset = metrics.offset
                return false
            }
            // A cold accessibility hierarchy can take several seconds per
            // snapshot. Allow two samples while preserving the stability test.
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: settled, object: calendarRegion
            )], timeout: 12)
            if result != .completed {
                let attachment = XCTAttachment(string: samples.joined(separator: "\n"))
                attachment.name = "\(prefix) \(stage) geometry samples"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            screenshot(stage)
            XCTAssertEqual(result, .completed,
                "Every visible count must retain its complete date above it; \(stage): \(calendarRegion.value ?? "missing")")
            XCTAssertEqual(calendarRegion.frame.minY, originalTop, accuracy: 10,
                "Calendar gestures must not shift the outer page")
            if workspace { XCTAssertEqual(selectedMapDay.label, originalMapDay) }
        }

        func slowDrag(_ distance: CGFloat, stage: String) {
            let start: CGFloat = distance > 0 ? 0.80 : 0.56
            calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start))
                .press(forDuration: 0.1, thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: start - distance)
                ), withVelocity: .slow, thenHoldForDuration: 0.2)
            assertWholeRows(stage)
        }

        assertMonth("2026年9月")
        assertWholeRows("cold launch September")
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        assertMonth("2026年9月")
        assertWholeRows("newer gesture stays at the last available month")
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        assertMonth("2026年8月")
        assertWholeRows("first August alignment")
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        assertMonth("2026年8月")
        assertWholeRows("older gesture stays at the first available month")

        for (index, distance) in [CGFloat(0.07), 0.11, -0.09].enumerated() {
            slowDrag(distance, stage: "short bidirectional drag \(index + 1)")
        }
        // Crossing this boundary can span eight 48-point rows. A short native
        // drag may advance only one whole row; allow two additional attempts.
        for attempt in 0..<10 where monthLabel.label != "2026年9月" {
            slowDrag(0.24, stage: "August September boundary \(attempt + 1)")
        }
        assertMonth("2026年9月")
        slowDrag(-0.13, stage: "reverse across month boundary")
    }
}

final class CalendarGestureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = [
            "-uiTestCalendarGesture",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launch()
        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(calendarRegion.waitForExistence(timeout: 8))
        XCTAssertTrue(pageScroll.waitForExistence(timeout: 8))
        assertUniqueCalendarAccessibilityTree()
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testCalendarContentAlignsWithNativeDateRows() {
        let row = firstDayRow
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        XCTAssertEqual(
            calendarRegion.frame.minX,
            row.frame.minX,
            accuracy: 24,
            "The calendar must not add a second card inset inside the native list section"
        )
        XCTAssertEqual(
            calendarRegion.frame.maxX,
            row.frame.maxX,
            accuracy: 24,
            "Calendar and date content should share the native section width"
        )
        XCTAssertGreaterThan(calendarRegion.frame.minY, pageScroll.frame.minY)
        let sectionGap = row.frame.minY - calendarRegion.frame.maxY
        XCTAssertGreaterThanOrEqual(sectionGap, 0)
        XCTAssertLessThanOrEqual(
            sectionGap,
            28,
            "Calendar and date cards should use the app's compact section spacing"
        )
    }

    func testCalendarHorizontalSliderOpensOnlyTheFinalDate() {
        let day30 = calendarDay(containing: "September 30, 2026")
        let day29 = calendarDay(containing: "September 29, 2026")
        XCTAssertTrue(day30.waitForExistence(timeout: 3))
        XCTAssertTrue(day29.isHittable)
        day30.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.15, thenDragTo: day29.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                withVelocity: .slow, thenHoldForDuration: 0.4)
        assertTrackDetailSyncOnly()
        XCTAssertTrue(app.navigationBars["Sep 29, 2026"].exists)
        XCTAssertFalse(app.navigationBars["Sep 30, 2026"].exists)
    }

    func testFirstRowDateHighlightRemainsSelectedAfterReturningFromDetail() {
        let day1 = calendarDay(containing: "September 1, 2026")
        XCTAssertTrue(day1.waitForExistence(timeout: 3))
        XCTAssertTrue(day1.isHittable)
        day1.tap()
        assertTrackDetailSyncOnly()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(waitForSelection(day1))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "First row blue date highlight with vertical clearance"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCalendarDragChangesMonthWithoutMovingPage() {
        XCTAssertEqual(monthLabel.label, "September 2026")

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalCalendarMinY = calendarRegion.frame.minY

        // Row snapping may settle on the last weeks of August after the first
        // drag. Keep scrolling continuously; do not require month-sized paging.
        for _ in 0..<2 where monthLabel.label != "September 2026" {
            calendarRegion
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(
                    forDuration: 0.1,
                    thenDragTo: calendarRegion.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)
                    )
                )
        }

        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(firstDayRow.waitForExistence(timeout: 3))
        XCTAssertTrue(firstDayRow.label.contains("September"))
        assertUniqueCalendarAccessibilityTree()
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10,
            "Changing months inside the calendar must not move the page"
        )
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)
    }

    func testCalendarFlickMovesContinuouslyWithInertiaThenAlignsRows() throws {
        try verifyNaturalCalendarFlick(velocity: 600, towardOlderDates: true)
    }

    func testFastCalendarFlickDeceleratesGraduallyTowardOlderDates() throws {
        try verifyNaturalCalendarFlick(velocity: 1_500, towardOlderDates: true)
    }

    func testFastCalendarFlickDeceleratesGraduallyTowardNewerDates() throws {
        try verifyNaturalCalendarFlick(velocity: 1_500, towardOlderDates: false)
    }

    private func verifyNaturalCalendarFlick(velocity: Double, towardOlderDates: Bool) throws {
        app.terminate()
        app.launchArguments += ["-uiTestCalendarRowSnap", "-uiTestCalendarLongHistory", "-uiTestCalendarMotionTrace"]
        app.launch()
        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        // Leave enough history on BOTH sides so a list boundary cannot turn
        // an abrupt stop into a false-positive inertia result.
        for _ in 0..<6 { swipeCalendarMonthTitle(monthLabel, towardOlderDates: true) }
        XCTAssertTrue(waitForMonth("March 2026"))
        let ready = NSPredicate { [self] _, _ in
            guard let metrics = CalendarRenderedRowMetrics(calendarRegion.value), metrics.values.count >= 8 else { return false }
            return metrics.values[7] > 2_000 && metrics.offset > 1_000
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: ready, object: calendarRegion)], timeout: 8), .completed, "Ready metrics: \(calendarRegion.value ?? "missing")")
        let before = try XCTUnwrap(CalendarRenderedRowMetrics(calendarRegion.value))
        let originalTop = calendarRegion.frame.minY
        calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardOlderDates ? 0.35 : 0.80))
            .press(forDuration: 0.1, thenDragTo: calendarRegion.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: towardOlderDates ? 0.80 : 0.35)),
                withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: 0)
        let aligned = NSPredicate { [self] _, _ in
            guard let metrics = CalendarRenderedRowMetrics(calendarRegion.value), metrics.values.count >= 11 else { return false }
            return metrics.showsWholeDateAndCountRows
                && metrics.values[5] > before.values[5]
                && metrics.values[6] - before.values[6] > metrics.values[2]
                && abs(metrics.offset - before.offset) > 2 * metrics.values[2]
                && metrics.values[8] > 0.8
                && metrics.values[9] < 45
                && metrics.values[10] > 100
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: aligned, object: calendarRegion)], timeout: 6), .completed,
            "A flick must coast naturally for at least 0.8s, slow below 45pt/s before stopping, then align; metrics: \(calendarRegion.value ?? "missing")")
        XCTAssertEqual(calendarRegion.frame.minY, originalTop, accuracy: 10)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)
    }

    func testCalendarSettlesOnWholeRowsAcrossMonthBoundary() {
        verifyCalendarRowSnapping(largeText: false)
    }

    func testLargeTextCalendarSettlesOnWholeRows() {
        verifyCalendarRowSnapping(largeText: true)
    }

    private func verifyCalendarRowSnapping(largeText: Bool) {
        app.terminate()
        app.launchArguments.append("-uiTestCalendarRowSnap")
        if largeText {
            app.launchArguments.append("-uiTestCalendarAccessibilitySize")
        }
        app.launch()
        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let initialTop = calendarRegion.frame.minY

        // Stop deliberately inside date and count lines, in both directions;
        // enough accumulated travel also passes the August/September boundary.
        for distance: CGFloat in [0.07, 0.11, -0.09, 0.24, 0.24, 0.24, -0.13] {
            let startY: CGFloat = distance > 0 ? 0.78 : 0.47
            calendarRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
                .press(forDuration: 0.1, thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: startY - distance)
                ), withVelocity: .slow, thenHoldForDuration: 0.2)
            let aligned = NSPredicate { [self] _, _ in
                CalendarRenderedRowMetrics(calendarRegion.value)?
                    .showsWholeDateAndCountRows == true
            }
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: aligned, object: calendarRegion
            )], timeout: 3)
            XCTAssertEqual(result, .completed,
                "Both viewport edges must settle between complete rows; metrics: \(calendarRegion.value ?? "missing")")
            XCTAssertEqual(calendarRegion.frame.minY, initialTop, accuracy: 10)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = largeText ? "Large-text whole calendar rows" : "Whole rows at month boundary"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        assertUniqueCalendarAccessibilityTree()
    }

    func testCalendarHeaderDragAlsoChangesOnlyTheCalendarMonth() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalCalendarMinY = calendarRegion.frame.minY

        monthLabel
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 0.1,
                thenDragTo: monthLabel.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
                ).withOffset(CGVector(dx: 0, dy: -80))
            )

        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10,
            "Dragging from the fixed calendar chrome must not move the outer page"
        )
    }

    func testCalendarWeekdayHeaderSwipeDoesNotMoveThePage() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalCalendarMinY = calendarRegion.frame.minY
        let weekday = app.staticTexts["Thursday"].firstMatch
        XCTAssertTrue(weekday.waitForExistence(timeout: 3))
        let start = weekday.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1,
                    thenDragTo: start.withOffset(CGVector(dx: 0, dy: -80)))
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertEqual(calendarRegion.frame.minY, originalCalendarMinY, accuracy: 10)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)
    }

    func testMonthBoundaryUsesOneContinuousCalendarChrome() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let originalCalendarMinY = calendarRegion.frame.minY

        let alignedScreenshot = XCTAttachment(
            screenshot: XCUIScreen.main.screenshot()
        )
        alignedScreenshot.name = "Calendar August aligned"
        alignedScreenshot.lifetime = .keepAlways
        add(alignedScreenshot)

        calendarRegion
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            .press(
                forDuration: 0.2,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)
                ),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )

        Thread.sleep(forTimeInterval: 0.35)
        let boundaryScreenshot = XCTAttachment(
            screenshot: XCUIScreen.main.screenshot()
        )
        boundaryScreenshot.name = "Calendar August to September boundary"
        boundaryScreenshot.lifetime = .keepAlways
        add(boundaryScreenshot)

        assertUniqueCalendarAccessibilityTree()
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10,
            "Inspecting a month boundary must keep the calendar card in place"
        )

        for _ in 0..<2 where monthLabel.label != "September 2026" {
            calendarRegion
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
                .press(
                    forDuration: 0.1,
                    thenDragTo: calendarRegion.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)
                    )
                )
        }

        XCTAssertTrue(
            waitForMonth("September 2026"),
            "The visible boundary must continue into the next month"
        )
        let settledScreenshot = XCTAttachment(
            screenshot: XCUIScreen.main.screenshot()
        )
        settledScreenshot.name = "Calendar September settled"
        settledScreenshot.lifetime = .keepAlways
        add(settledScreenshot)
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10,
            "Crossing the boundary must still keep the calendar card in place"
        )
    }

    func testDayRowDragMovesCalendarWithTheWholePage() {
        let firstRow = firstDayRow
        XCTAssertTrue(firstRow.waitForExistence(timeout: 3))
        XCTAssertTrue(firstRow.isHittable)
        let originalCalendarMinY = calendarRegion.frame.minY
        let originalRowMidY = firstRow.frame.midY

        firstRow
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(
                forDuration: 0.1,
                thenDragTo: pageScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24)
                )
            )

        XCTAssertTrue(
            waitForElement(
                calendarRegion,
                toMoveAbove: originalCalendarMinY - 40
            )
        )
        XCTAssertTrue(
            !calendarRegion.exists
                || calendarRegion.frame.minY < originalCalendarMinY - 40
        )
        XCTAssertTrue(!firstRow.isHittable || firstRow.frame.midY < originalRowMidY - 40)
        XCTAssertTrue(firstDayRow.label.contains("September"))
    }

    func testReverseMonthBoundaryStaysContinuous() {
        XCTAssertTrue(waitForMonth("September 2026"))
        let originalCalendarMinY = calendarRegion.frame.minY

        calendarRegion
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
            .press(
                forDuration: 0.2,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46)
                ),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )

        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Calendar September to August boundary"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertEqual(calendarRegion.frame.minY, originalCalendarMinY, accuracy: 10)

        calendarRegion
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
            .press(
                forDuration: 0.2,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.60)
                ),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        XCTAssertTrue(waitForMonth("August 2026"))
        let settledScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        settledScreenshot.name = "Calendar August reverse settled"
        settledScreenshot.lifetime = .keepAlways
        add(settledScreenshot)
        XCTAssertEqual(calendarRegion.frame.minY, originalCalendarMinY, accuracy: 10)
    }

    func testShortCalendarDragReturnsWithoutMovingPage() {
        let originalCalendarMinY = calendarRegion.frame.minY
        let start = calendarRegion.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)
        )
        start.press(
            forDuration: 0.45,
            thenDragTo: start.withOffset(CGVector(dx: 0, dy: -20))
        )

        XCTAssertEqual(monthLabel.label, "September 2026")
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10,
            "A short calendar drag must settle back without moving the page"
        )
    }

    func testBoundaryBounceReleasesWholePageScroll() {
        XCTAssertEqual(monthLabel.label, "September 2026")
        let originalCalendarMinY = calendarRegion.frame.minY

        calendarRegion
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
            .press(
                forDuration: 0.1,
                thenDragTo: calendarRegion.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)
                )
            )

        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(
            waitForCalendarToReturn(to: originalCalendarMinY),
            "Calendar moved from \(originalCalendarMinY) to "
                + "\(calendarRegion.frame.minY) after an inner boundary bounce"
        )
        let row = firstDayRow
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        XCTAssertTrue(row.isHittable)

        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(
                forDuration: 0.1,
                thenDragTo: pageScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24)
                )
            )

        XCTAssertTrue(
            waitForElement(
                calendarRegion,
                toMoveAbove: originalCalendarMinY - 40
            ),
            "The page must unlock after a calendar boundary bounce"
        )
    }

    func testChangingMonthRefreshesRowsWithoutRecreatingThePage() {
        let originalCalendarMinY = calendarRegion.frame.minY
        XCTAssertTrue(firstDayRow.waitForExistence(timeout: 3))
        XCTAssertTrue(firstDayRow.label.contains("September"))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let augustRow = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS[c] %@",
                "tracks.day-row-",
                "August"
            )
        ).firstMatch
        XCTAssertTrue(augustRow.waitForExistence(timeout: 3))
        XCTAssertEqual(
            calendarRegion.frame.minY,
            originalCalendarMinY,
            accuracy: 10
        )
    }

    func testCalendarMonthGesturesStillWorkAfterInteractiveTransition() {
        assertMobileCalendarHasNoPagingButtons(in: app)
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        XCTAssertTrue(waitForMonth("September 2026"))
        assertUniqueCalendarAccessibilityTree()
    }

    func testRapidCalendarHeaderGesturesHonorTheLatestIntent() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)

        XCTAssertTrue(
            waitForMonth("July 2026"),
            "Back-to-back month gestures must not discard the latest requested month"
        )
        assertUniqueCalendarAccessibilityTree()
    }

    func testChangingMonthPreservesTheExplicitlySelectedDate() {
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))

        let august31 = calendarDay(containing: "August 31, 2026")
        XCTAssertTrue(august31.waitForExistence(timeout: 3))
        XCTAssertTrue(august31.isHittable)
        august31.tap()
        assertTrackDetailSyncOnly()

        let backButton = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(backButton.waitForExistence(timeout: 3))
        backButton.tap()
        XCTAssertTrue(waitForMonth("August 2026"))
        XCTAssertTrue(waitForSelection(august31))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: false)
        XCTAssertTrue(waitForMonth("September 2026"))
        XCTAssertTrue(firstDayRow.waitForExistence(timeout: 3))
        XCTAssertTrue(firstDayRow.label.contains("September"))
        XCTAssertFalse(
            august31.exists,
            "The September page must not repeat August 31"
        )

        let september30 = calendarDay(containing: "September 30, 2026")
        XCTAssertTrue(september30.waitForExistence(timeout: 3))
        XCTAssertFalse(september30.isSelected)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        let restoredAugust31 = calendarDay(containing: "August 31, 2026")
        XCTAssertTrue(restoredAugust31.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForSelection(restoredAugust31))
    }

    func testContinuousMonthPagesDoNotExposeAdjacentMonthDates() {
        XCTAssertEqual(monthLabel.label, "September 2026")
        XCTAssertFalse(calendarDay(containing: "August 31, 2026").exists)
        XCTAssertTrue(calendarDay(containing: "September 1, 2026").exists)

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))
        XCTAssertTrue(calendarDay(containing: "August 31, 2026").exists)
        XCTAssertFalse(calendarDay(containing: "September 1, 2026").exists)
    }

    func testCalendarDayStillOpensTrackDetail() {
        let trackedDay = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@ AND enabled == true",
                "track-calendar-day-"
            )
        ).firstMatch
        XCTAssertTrue(trackedDay.waitForExistence(timeout: 3))
        XCTAssertTrue(trackedDay.isHittable)
        trackedDay.tap()
        assertTrackDetailSyncOnly()
        let map = app.maps.firstMatch
        let summary = app.descendants(matching: .any)["tracks.map-summary"].firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(map.frame.width, 100)
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: map.coordinate(
                withNormalizedOffset: CGVector(dx: 0.65, dy: 0.55)
            ))
        XCTAssertTrue(summary.exists)
        XCTAssertGreaterThan(summary.frame.width, 0)
        XCTAssertFalse(summary.frame.intersection(map.frame).intersection(app.frame).isEmpty)
        XCTAssertTrue(app.buttons["workspace.sync"].isHittable)
        let mapInfo = summary.buttons["About Map Coordinates"].firstMatch
        XCTAssertTrue(mapInfo.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(mapInfo.frame.width, 0)
        XCTAssertGreaterThan(mapInfo.frame.height, 0)
        XCTAssertTrue(app.frame.contains(mapInfo.frame))
        if mapInfo.isHittable {
            mapInfo.tap()
        } else {
            // Verify the visible control with a real tap when AX omits its hit point.
            mapInfo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.staticTexts["Map Coordinates"].firstMatch.waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "iPhone rounded map after pan"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertTrackDetailSyncOnly(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.descendants(matching: .any)["tracks.map-summary"].firstMatch
            .waitForExistence(timeout: 8), file: file, line: line)
        let sync = app.buttons["workspace.sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertEqual(app.buttons.matching(identifier: "workspace.sync").count, 1,
                       file: file, line: line)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists, file: file, line: line)
        for title in ["Import GPX", "Share GPX", "Export GPX"] {
            XCTAssertFalse(app.buttons[title].exists, file: file, line: line)
        }
    }

    func testSimplifiedChineseCalendarChromeIsLocalizedAndFits() {
        app.terminate()
        app.launchArguments = [
            "-uiTestCalendarGesture",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()

        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForMonth("2026年9月"))
        assertMobileCalendarHasNoPagingButtons(in: app)
        XCTAssertGreaterThanOrEqual(monthLabel.frame.minX, calendarRegion.frame.minX)
        XCTAssertLessThanOrEqual(monthLabel.frame.maxX, calendarRegion.frame.maxX)

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("2026年8月"))
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Calendar Simplified Chinese aligned"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testLandscapeUsesTheSamePageScrollAndKeepsRowsReachable() {
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(monthLabel.waitForExistence(timeout: 3))
        XCTAssertTrue(pageScroll.waitForExistence(timeout: 3))

        guard let visibleDayRow = scrollPageUntilDayRowIsReachable() else {
            XCTFail("A date row must become reachable in landscape")
            return
        }
        XCTAssertTrue(visibleDayRow.isHittable)
        XCTAssertTrue(visibleDayRow.label.contains("September"))
        let originalRowMinY = visibleDayRow.frame.minY
        let originalCalendarMinY = calendarRegion.exists
            ? calendarRegion.frame.minY
            : nil

        visibleDayRow
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(
                forDuration: 0.1,
                thenDragTo: pageScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)
                )
            )

        XCTAssertTrue(
            waitForElement(
                visibleDayRow,
                toMoveAbove: originalRowMinY - 20
            ),
            "Dragging a date row must scroll the whole page"
        )
        if let originalCalendarMinY {
            XCTAssertTrue(
                !calendarRegion.exists
                    || calendarRegion.frame.minY < originalCalendarMinY - 20
            )
        }
    }

    func testAccessibilityXXXLPortraitKeepsMonthTitleInsideCalendar() {
        app.terminate()
        app.launchArguments.append("-uiTestCalendarAccessibilitySize")
        app.launch()

        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(calendarRegion.waitForExistence(timeout: 8))
        assertMobileCalendarHasNoPagingButtons(in: app)
        XCTAssertEqual(monthLabel.label, "September 2026")
        XCTAssertGreaterThanOrEqual(monthLabel.frame.minX, calendarRegion.frame.minX)
        XCTAssertLessThanOrEqual(monthLabel.frame.maxX, calendarRegion.frame.maxX)
        let originalCalendarTop = calendarRegion.frame.minY
        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"),
                      "Large text must retain a reachable vertical month gesture")
        XCTAssertEqual(calendarRegion.frame.minY, originalCalendarTop, accuracy: 10)

        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Calendar Accessibility XXXL aligned"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testAccessibilityXXXLInLandscapeKeepsCalendarAndRowsReachable() {
        app.terminate()
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments.append("-uiTestCalendarAccessibilitySize")
        app.launch()

        XCTAssertTrue(monthLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(calendarRegion.waitForExistence(timeout: 8))
        XCTAssertTrue(pageScroll.waitForExistence(timeout: 8))

        swipeCalendarMonthTitle(monthLabel, towardOlderDates: true)
        XCTAssertTrue(waitForMonth("August 2026"))

        let august31 = calendarDay(containing: "August 31, 2026")
        XCTAssertTrue(august31.waitForExistence(timeout: 3))
        XCTAssertGreaterThanOrEqual(
            august31.frame.height,
            44,
            "Calendar dates must keep a non-overlapping 44-point touch target"
        )
        XCTAssertGreaterThanOrEqual(august31.frame.minX, calendarRegion.frame.minX)
        XCTAssertLessThanOrEqual(august31.frame.maxX, calendarRegion.frame.maxX)

        guard let visibleDayRow = scrollPageUntilDayRowIsReachable() else {
            XCTFail("A date row must remain reachable at accessibility sizes")
            return
        }
        XCTAssertTrue(visibleDayRow.isHittable)
    }

    private var calendarRegion: XCUIElement {
        app.descendants(matching: .any)["track-calendar-region"]
    }

    private var monthLabel: XCUIElement {
        app.staticTexts["track-calendar-month"]
    }

    private var pageScroll: XCUIElement {
        app.descendants(matching: .any)["tracks.page-scroll"]
    }

    private var firstDayRow: XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "tracks.day-row-")
        ).firstMatch
    }

    private func calendarDay(containing dateText: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@ AND label CONTAINS[c] %@",
                "track-calendar-day-",
                dateText
            )
        ).firstMatch
    }

    private func waitForSelection(_ element: XCUIElement) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return element.exists && element.isSelected
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: predicate,
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 3) == .completed
    }

    private func waitForMonth(_ month: String) -> Bool {
        var stableSince: TimeInterval?
        let element = monthLabel
        // Keep the 0.6-second stability check without XCTest's eager tree dump.
        let predicate = NSPredicate { _, _ in
            guard element.exists, element.label == month else {
                stableSince = nil
                return false
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let stableSince {
                return now - stableSince >= 0.6
            }
            stableSince = now
            return false
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: predicate,
            object: nil
        )
        return XCTWaiter.wait(for: [expectation], timeout: 10) == .completed
    }

    private func waitForElement(
        _ element: XCUIElement,
        toMoveAbove maximumMinY: CGFloat
    ) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return !element.exists || element.frame.minY < maximumMinY
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: predicate,
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 3) == .completed
    }

    private func waitForCalendarToReturn(to expectedMinY: CGFloat) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement,
                  element.exists else { return false }
            return abs(element.frame.minY - expectedMinY) <= 10
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: predicate,
            object: calendarRegion
        )
        return XCTWaiter.wait(for: [expectation], timeout: 3) == .completed
    }

    private func scrollPageUntilDayRowIsReachable(
        maximumAttempts: Int = 3
    ) -> XCUIElement? {
        for _ in 0..<maximumAttempts {
            if let row = firstHittableDayRow() {
                return row
            }
            pageScroll.coordinate(
                withNormalizedOffset: CGVector(dx: 0.985, dy: 0.78)
            ).press(
                forDuration: 0.1,
                thenDragTo: pageScroll.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.985, dy: 0.30)
                )
            )
        }
        return firstHittableDayRow()
    }

    private func firstHittableDayRow() -> XCUIElement? {
        let query = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "tracks.day-row-")
        )
        let pageFrame = pageScroll.frame
        for index in 0..<query.count {
            let row = query.element(boundBy: index)
            guard row.exists, row.isHittable else { continue }

            // XCUITest can report a row as hittable when only a narrow strip
            // is visible at the bottom of a landscape window. The landscape
            // regression drags from 75% of the row height, so require that
            // exact start point to be on screen before returning the row.
            let dragStartY = row.frame.minY + row.frame.height * 0.75
            if pageFrame.contains(CGPoint(x: row.frame.midX, y: dragStartY)) {
                return row
            }
        }
        return nil
    }

    private func assertUniqueCalendarAccessibilityTree(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            app.staticTexts.matching(identifier: "track-calendar-month").count,
            1,
            file: file,
            line: line
        )
        XCTAssertEqual(
            app.descendants(matching: .any)
                .matching(identifier: "track-calendar-region").count,
            1,
            file: file,
            line: line
        )
        assertMobileCalendarHasNoPagingButtons(in: app, file: file, line: line)
    }
}

/// An iPad fixture exercises the real phone TabView at regular and 390-point
/// compact widths in one process. This is adaptive-layout coverage, not a
/// simulator or hardware claim about a future foldable iPhone.
final class AdaptivePhoneLayoutUITests: XCTestCase {
    private func assertVisibleTrackDate(day: Int, chinese: Bool) throws {
        let expected = chinese ? "2026年9月\(day)日" : "Sep \(day), 2026"
        let bar = app.navigationBars.firstMatch
        let title = bar.staticTexts.matching(identifier: expected)
        XCTAssertTrue(title.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(title.count, 1, "VoiceOver should encounter one navigation title for the date")
        // A native title's accessibility label stays complete even when its
        // visible text ends in an ellipsis. Check the rendered bar as well.
        let image = try XCTUnwrap(bar.screenshot().image.cgImage)
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .accurate
        recognition.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([recognition])
        let titles = (recognition.results ?? []).compactMap {
            $0.topCandidates(1).first?.string.filter { !$0.isWhitespace }
        }
        XCTAssertTrue(titles.contains(expected.filter { !$0.isWhitespace }), "Visible navigation text: \(titles)")
    }

    func testSingleAndMultiplePointControlsInBothLanguages() throws {
        for multiple in [false, true] {
            for chinese in [true, false] {
                app.launchArguments = [
                    "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
                    "-ShutterMapUITestSection", "tracks", "-skipProductIntroduction",
                    "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
                    "-AppleLocale", chinese ? "zh_CN" : "en_US",
                    "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO"
                ]
                if multiple { app.launchArguments.append("-uiTestCalendarChineseDateRows") }
                app.launchEnvironment["TZ"] = "Asia/Shanghai"
                app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = UUID().uuidString
                app.launch()

                let controls = element("tracks.map-point-controls")
                if !controls.waitForExistence(timeout: 3) {
                    let day = app.buttons.matching(NSPredicate(
                        format: "identifier BEGINSWITH %@", "tracks.day-row-"
                    )).firstMatch
                    XCTAssertTrue(day.waitForExistence(timeout: 8))
                    XCTAssertEqual(day.label.contains("–"), multiple, day.label)
                    day.tap()
                    try assertVisibleTrackDate(day: multiple ? 6 : 30, chinese: chinese)
                }
                XCTAssertTrue(controls.waitForExistence(timeout: 10))
                let times = element("tracks.map-summary").staticTexts.allElementsBoundByIndex
                    .map(\.label).filter { $0.contains(":") }
                XCTAssertEqual(times.count, 1, "\(times)")
                XCTAssertEqual(times.first?.contains("–"), multiple)

                let chooser = app.buttons[chinese ? "选择地点序号" : "Select Point Number"].firstMatch
                let previous = app.buttons[chinese ? "上一个记录点" : "Previous Point"].firstMatch
                let next = app.buttons[chinese ? "下一个记录点" : "Next Point"].firstMatch
                let close = app.buttons[chinese ? "关闭地点详情" : "Close Point Details"].firstMatch
                if multiple {
                    XCTAssertTrue(chooser.exists)
                    let latest = try XCTUnwrap(chooser.value as? String)
                    XCTAssertTrue(previous.isEnabled)
                    XCTAssertFalse(next.isEnabled)
                    previous.tap()
                    waitUntil("Previous selects the preceding point") { chooser.value as? String != latest }
                    let preceding = try XCTUnwrap(chooser.value as? String)
                    next.tap()
                    waitUntil("Next returns to the last point") { chooser.value as? String == latest }
                    let count = try XCTUnwrap(latest.split(whereSeparator: { !$0.isNumber }).last.flatMap { Int($0) })
                    chooser.tap()
                    let wheel = app.pickerWheels.firstMatch
                    XCTAssertTrue(wheel.waitForExistence(timeout: 5))
                    wheel.adjust(toPickerWheelValue: "\(count - 1)/\(count)")
                    app.buttons[chinese ? "完成" : "Done"].firstMatch.tap()
                    waitUntil("Selecting by number updates the current point") {
                        chooser.value as? String == preceding
                    }
                    let map = app.maps.firstMatch
                    map.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45))
                        .press(forDuration: 0.1, thenDragTo: map.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55)))
                    XCTAssertEqual(chooser.value as? String, preceding)
                } else {
                    let status = app.staticTexts["tracks.single-point-number"].firstMatch
                    XCTAssertTrue(status.exists)
                    XCTAssertFalse(chooser.exists)
                    XCTAssertFalse(previous.exists)
                    XCTAssertFalse(next.exists)
                    status.tap()
                    XCTAssertFalse(app.pickerWheels.firstMatch.exists)
                    let shot = XCTAttachment(screenshot: app.screenshot())
                    shot.name = "tracks-single-point-" + (chinese ? "zh" : "en")
                    shot.lifetime = .keepAlways
                    add(shot)
                }
                close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                waitUntil("Close hides point details") { !controls.exists }
                app.terminate()
            }
        }
    }

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        XCUIDevice.shared.orientation = .portrait
    }

    func testDefaultMapClosedDetailsSurviveSidebarCollapse() throws {
        try requireWidthFixture()
        launch(section: "tracks", adaptive: true, landscape: true)
        let map = app.maps.firstMatch
        let summary = element("tracks.map-summary")
        let pointControls = element("tracks.map-point-controls")
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertTrue(pointControls.exists)
        let pointSummary = summary.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertFalse(pointSummary.isEmpty)
        let closeDetails = app.buttons["Close Point Details"].firstMatch
        XCTAssertTrue(closeDetails.waitForExistence(timeout: 5))
        if closeDetails.isHittable {
            closeDetails.tap()
        } else {
            let frame = closeDetails.frame
            guard frame.width > 0, frame.height > 0, app.frame.contains(frame) else {
                XCTFail("The default map close button must have a visible, non-empty frame")
                return
            }
            closeDetails.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        waitUntil("Closing default map details commits before hiding the detail column") {
            !pointControls.exists
        }

        // Without opening a calendar day, compact navigation keeps its
        // default sidebar. This hides and later reveals the existing map.
        toggleWidth()
        let day = calendarDay("September 1, 2026")
        waitUntil("The compact default phone layout shows its calendar sidebar") {
            day.exists && day.isHittable && !map.exists
        }
        assertSyncCount(1)
        toggleWidth()
        waitUntil("Expanding the sidebar prepares the same default map again") {
            map.exists && summary.exists
        }
        XCTAssertEqual(summary.staticTexts.allElementsBoundByIndex.map(\.label), pointSummary)
        XCTAssertFalse(pointControls.exists,
                       "Reappearing after sidebar collapse must retain closed point details")
        assertSyncCount(1)
    }

    func testExpandedPhoneWorkspaceRendersSelectedMonthBeforeCalendarDrag() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        launch(section: "tracks", adaptive: false,
               extraArguments: ["-uiTestCalendarRowSnap"])
        try XCTSkipUnless(element("tracks.workspace-title").waitForExistence(timeout: 5),
                          "Requires a native expanded phone workspace")
        let region = element("tracks.calendar-card")
        XCTAssertTrue(region.waitForExistence(timeout: 5))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let september = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 1)))
        let october = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 10, day: 1)))
        waitUntil("The rendered cells, beyond the accessibility month, align on September") {
            guard let metrics = CalendarRenderedRowMetrics(region.value),
                  metrics.values.count >= 13 else { return false }
            return metrics.showsWholeDateAndCountRows
                && metrics.values[11] >= september.timeIntervalSince1970
                && metrics.values[12] < october.timeIntervalSince1970
        }
        let initial = try XCTUnwrap(CalendarRenderedRowMetrics(region.value))
        let day = calendarDay("September 29, 2026")
        XCTAssertTrue(day.isHittable)
        day.tap()
        waitUntil("The expanded calendar retains the selected date") { day.isSelected }
        region.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            .press(forDuration: 0.1, thenDragTo: region.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)),
                withVelocity: .slow, thenHoldForDuration: 0)
        waitUntil("Native calendar dragging settles on new whole rows without being reset") {
            guard let metrics = CalendarRenderedRowMetrics(region.value) else { return false }
            return metrics.showsWholeDateAndCountRows
                && abs(metrics.offset - initial.offset) > initial.values[2] / 2
        }
        XCTAssertTrue(element("tracks.workspace-selected-day").label.contains("September 29, 2026"))
        XCTAssertTrue(element("tracks.map-summary").label.contains("September 29, 2026"))
        assertSyncCount(1)
    }

    func testNativePhoneRootShowsSettingsAfterRepeatedColdLaunches() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        // Exercise the real device probe, including systems that never send a
        // hinge callback. The adaptive width fixture intentionally bypasses it.
        for _ in 0..<3 {
            launch(section: "settings", adaptive: false)
            XCTAssertTrue(element("settings.matchRange").waitForExistence(timeout: 5))
            XCTAssertTrue(element("settings.storageMode").exists)
            app.terminate()
        }
    }

    func testOrdinaryIPhoneCalendarDetailAndBackKeepSelectionAndOneSyncAction() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        launch(section: "tracks", adaptive: false)
        let day = calendarDay("September 1, 2026")
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        XCTAssertTrue(day.isHittable)
        assertSyncCount(1)
        day.tap()
        XCTAssertTrue(element("tracks.map-summary").waitForExistence(timeout: 8))
        XCTAssertTrue(app.maps.firstMatch.exists)
        assertSyncCount(1)
        XCTAssertFalse(app.buttons["tracks.detail-share"].exists)
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(element("track-calendar-region").waitForExistence(timeout: 5))
        waitUntil("Returning from detail retains the explicit calendar date") { day.isSelected }
        assertSyncCount(1)
        assertMobileCalendarHasNoPagingButtons(in: app)
    }

    func testPhonePathKeepsSelectedDayAndExportAcrossCompactRegularAndRotation() throws {
        try requireWidthFixture()
        launch(section: "tracks", adaptive: true, landscape: true)
        let day = calendarDay("September 29, 2026")
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        XCTAssertTrue(day.isHittable)
        day.tap()
        let map = app.maps.firstMatch
        let summary = element("tracks.map-summary")
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        waitUntil("The wide phone layout keeps its selected calendar visible") {
            day.isSelected && day.isHittable
        }
        let wideMapWidth = map.frame.width
        let pointSummary = summary.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertFalse(pointSummary.isEmpty)
        assertSyncCount(1)
        let pointControls = element("tracks.map-point-controls")
        XCTAssertTrue(pointControls.exists)
        let closeDetails = app.buttons["Close Point Details"].firstMatch
        XCTAssertTrue(closeDetails.waitForExistence(timeout: 5))
        attachFrameDiagnostics(in: app, scrollView: map, target: closeDetails,
                               name: "Adaptive map close before tap")
        if closeDetails.isHittable {
            closeDetails.tap()
        } else {
            // MapKit can expose the visible button frame without an AX hit
            // point. Restrict the fallback to its actual on-screen center.
            let frame = closeDetails.frame
            guard frame.width > 0, frame.height > 0, app.frame.contains(frame) else {
                XCTFail("The map details close button must have a visible, non-empty frame")
                return
            }
            closeDetails.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        if pointControls.exists && closeDetails.exists {
            attachFrameDiagnostics(in: app, scrollView: map, target: closeDetails,
                                   name: "Adaptive map close after tap")
        }
        waitUntil("Closing point details commits before changing width") { !pointControls.exists }

        toggleWidth()
        waitUntil("The same phone view collapses to a narrower detail column") {
            map.exists && map.frame.width < wideMapWidth - 40
        }
        XCTAssertFalse(pointControls.exists,
                       "Folding must preserve a user's closed map point details")
        XCTAssertEqual(summary.staticTexts.allElementsBoundByIndex.map(\.label), pointSummary)
        assertSyncCount(1)
        rotate(to: .portrait)
        XCTAssertTrue(map.exists)
        XCTAssertFalse(pointControls.exists)
        XCTAssertEqual(summary.staticTexts.allElementsBoundByIndex.map(\.label), pointSummary)

        toggleWidth()
        waitUntil("Reopening the wide view retains the selected day") {
            day.exists && day.isSelected && day.isHittable
        }
        XCTAssertFalse(pointControls.exists)
        XCTAssertEqual(summary.staticTexts.allElementsBoundByIndex.map(\.label), pointSummary)
        assertSyncCount(1)
        selectTab("Match")
        assertSyncCount(0)
        let exporter = app.buttons["photos.export-gpx"].firstMatch
        assertReachable(exporter, in: app.scrollViews["photos.standalone-scroll"].firstMatch)
        XCTAssertTrue(exporter.isEnabled)
        XCTAssertTrue((exporter.value as? String ?? "").contains("September 29, 2026"))
        exporter.tap()
        let filename = app.textFields.matching(NSPredicate(
            format: "value CONTAINS %@", "ShutterMap-Sep 29, 2026"
        )).firstMatch
        XCTAssertTrue(filename.waitForExistence(timeout: 10),
                      "GPX export must still use the selected day after width changes")
        dismissGPXExportSheet(in: app, filename: filename, exporter: exporter)
        selectTab("Tracks")
        waitUntil("Cancelling export preserves the same track selection") { day.isSelected }
        assertSyncCount(1)
    }

    func testPhotoResultsAndExpandedDetailsSurviveWidthChangesAndRotation() throws {
        try requireWidthFixture()
        launch(section: "photos", adaptive: true, landscape: true,
               extraArguments: ["-uiTestWorkspacePhotos", "-uiTestPhotoLayoutCompleted"])
        let scroll = app.scrollViews["photos.standalone-scroll"].firstMatch
        let details = app.buttons["photo-results-detail-toggle"].firstMatch
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Collapsed")
        details.tap()
        waitUntil("Opening completed results changes real view state") {
            details.value as? String == "Expanded"
        }
        assertPhotoResultCounts(in: scroll)
        assertSyncCount(0)

        toggleWidth()
        rotate(to: .portrait)
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Expanded",
                       "Folding must retain mutable result state rather than reseeding its fixture")
        assertPhotoResultCounts(in: scroll)
        for name in ["Layout-1.jpg", "Layout-2.jpg"] {
            let file = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@", name
            )).firstMatch
            assertReachable(file, in: scroll, interactive: false)
        }
        assertSyncCount(0)
        toggleWidth()
        rotate(to: .landscapeLeft)
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Expanded")
        assertPhotoResultCounts(in: scroll)
        selectTab("Tracks")
        assertSyncCount(1)
        selectTab("Match")
        assertSyncCount(0)
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Expanded")
    }

    func testOrdinaryPhoneCompletedPhotoResultsAndMetadataRemainReachable() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        launch(section: "photos", adaptive: false,
               extraArguments: ["-uiTestWorkspacePhotos", "-uiTestPhotoLayoutCompleted"])
        selectTab("Match")
        let scroll = app.scrollViews["photos.standalone-scroll"].firstMatch
        let details = app.buttons["photo-results-detail-toggle"].firstMatch
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Collapsed")
        details.tap()
        waitUntil("Opening completed results changes real view state") {
            details.value as? String == "Expanded"
        }
        assertPhotoResultCounts(in: scroll)
        assertSyncCount(0)

        for name in ["Layout-1.jpg", "Layout-2.jpg"] {
            let file = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@", name
            )).firstMatch
            assertReachable(file, in: scroll, interactive: false)
            XCTAssertTrue(file.exists)
        }
        for identifier in ["metadata.author", "metadata.email", "metadata.website", "metadata.copyright"] {
            let field = app.textFields[identifier].firstMatch
            assertReachable(field, in: scroll)
            XCTAssertTrue(field.exists)
            XCTAssertTrue(field.isEnabled)
            XCTAssertTrue(field.isHittable)
        }

        // Return from the metadata end to the existing disclosure before
        // switching tabs; a LazyVStack may unload rows far above the viewport.
        for _ in 0..<10 {
            if details.exists && details.isHittable { break }
            scroll.swipeDown()
        }
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Expanded")
        selectTab("Tracks")
        assertSyncCount(1)
        selectTab("Match")
        assertSyncCount(0)
        assertReachable(details, in: scroll)
        XCTAssertEqual(details.value as? String, "Expanded",
                       "Returning to Match must retain the user-expanded completed results")
        assertPhotoResultCounts(in: scroll)
    }

    func testSettingsSelectionAndCameraTimeNavigationSurviveWidthChangesAndRotation() throws {
        try requireWidthFixture()
        launch(section: "settings", adaptive: true, landscape: true)
        let range = app.buttons["settings.matchRange"].firstMatch
        XCTAssertTrue(range.waitForExistence(timeout: 8))
        XCTAssertTrue(range.isHittable)
        let selectedRange = range.value as? String == "±3 Hours" ? "±4 Hours" : "±3 Hours"
        range.tap()
        let option = app.buttons[selectedRange].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        XCTAssertTrue(option.isHittable)
        option.tap()
        waitUntil("The settings choice commits before changing width") {
            range.value as? String == selectedRange
        }
        let cameraTime = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Camera Time"
        )).firstMatch
        XCTAssertTrue(cameraTime.isHittable)
        cameraTime.tap()
        XCTAssertTrue(app.navigationBars["Camera Time"].waitForExistence(timeout: 5))
        assertSyncCount(0)
        toggleWidth()
        rotate(to: .portrait)
        XCTAssertTrue(app.navigationBars["Camera Time"].exists,
                      "Width changes must preserve the current settings navigation path")
        toggleWidth()
        rotate(to: .landscapeLeft)
        XCTAssertTrue(app.navigationBars["Camera Time"].exists)
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(range.waitForExistence(timeout: 5))
        XCTAssertEqual(range.value as? String, selectedRange)
        assertSyncCount(0)
        XCTAssertEqual(app.alerts.count, 0)
    }

    private func requireWidthFixture() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad,
                          "The regular/compact phone-path fixture requires an iPad canvas")
    }

    private func launch(section: String, adaptive: Bool, landscape: Bool = false,
                        extraArguments: [String] = []) {
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
            "-ShutterMapUITestSection", section, "-skipProductIntroduction",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-locationRecordingEnabled", "NO", "-automaticGPXExportEnabled", "NO"
        ]
        if adaptive { app.launchArguments.append("-uiTestAdaptivePhone") }
        app.launchArguments += extraArguments
        app.launchEnvironment["TZ"] = "Asia/Shanghai"
        app.launchEnvironment["SHUTTERMAP_UI_OUTPUT_SESSION"] = UUID().uuidString
        app.launch()
        let titles = UIDevice.current.userInterfaceIdiom == .pad
            ? ["Tracks", "Match", "Settings"] : ["Location", "Tracks", "Match", "Settings"]
        for title in titles {
            XCTAssertTrue(app.buttons[title].firstMatch.waitForExistence(timeout: 10),
                          "Both widths must retain the native phone TabView's \(title) tab")
        }
        if adaptive {
            XCTAssertTrue(app.buttons["adaptive-phone.toggle-size"].waitForExistence(timeout: 5))
        }
        if landscape { rotate(to: .landscapeLeft) }
    }

    private func rotate(to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let landscape = orientation.isLandscape
        waitUntil("The test canvas applies the requested orientation") {
            landscape ? self.app.frame.width > self.app.frame.height
                : self.app.frame.height > self.app.frame.width
        }
    }

    private func toggleWidth() {
        let toggle = app.buttons["adaptive-phone.toggle-size"].firstMatch
        XCTAssertTrue(toggle.isHittable)
        toggle.tap()
    }

    private func selectTab(_ title: String) {
        let tab = app.buttons[title].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        XCTAssertTrue(tab.isHittable)
        tab.tap()
        waitUntil("The phone tab remains selected") { tab.isSelected }
    }

    private func calendarDay(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "track-calendar-day-", title
        )).firstMatch
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func assertSyncCount(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("Sync appears only on Tracks", file: file, line: line) {
            self.app.buttons.matching(identifier: "workspace.sync").count == count
        }
    }

    private func assertPhotoResultCounts(in scroll: XCUIElement) {
        let summary = element("photos.result-summary")
        assertReachable(summary, in: scroll, interactive: false)
        for (title, count) in [("Matched", 2), ("Not matched", 0)] {
            let metric = summary.descendants(matching: .any).matching(NSPredicate(
                format: "label BEGINSWITH %@", title
            )).firstMatch
            XCTAssertTrue(metric.exists)
            let text = [metric.label, metric.value as? String ?? ""].joined(separator: " ")
            XCTAssertNotNil(text.range(of: "(?<![0-9])\(count)(?![0-9])", options: .regularExpression))
        }
    }

    private func assertReachable(_ target: XCUIElement, in scroll: XCUIElement,
                                 interactive: Bool = true,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scroll.waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<10 {
            if target.exists, scroll.frame.intersects(target.frame),
               !interactive || target.isHittable { return }
            if target.exists, target.frame.midY < scroll.frame.minY {
                scroll.swipeDown()
            } else {
                scroll.swipeUp()
            }
        }
        XCTFail("The existing page must keep \(target.identifier) reachable", file: file, line: line)
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 8,
                           file: StaticString = #filePath, line: UInt = #line,
                           condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in condition() }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       message, file: file, line: line)
    }
}

final class DuoDisplayNavigationUITests: XCTestCase {
    func testHiddenRemoteDeletionReturnsFoldedDuoToCalendar() throws {
        try verifyHiddenRemoteDeletion(beforeFolding: false)
    }

    func testHiddenRemoteDeletionBeforeFoldingReturnsDuoToCalendar() throws {
        try verifyHiddenRemoteDeletion(beforeFolding: true)
    }

    func testHiddenDeletionOfAllDaysReturnsFoldedDuoToEmptyList() throws {
        try verifyHiddenRemoteDeletion(beforeFolding: false, deletesAll: true)
    }

    func testHiddenDeletionOfAllDaysBeforeFoldingReturnsDuoToEmptyList() throws {
        try verifyHiddenRemoteDeletion(beforeFolding: true, deletesAll: true)
    }

    private func verifyHiddenRemoteDeletion(beforeFolding: Bool, deletesAll: Bool = false) throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4"
                          && environment["SHUTTERMAP_TEST_DUO_FOLD"] == "1",
                          "Requires the Duo simulator and a host driving its native hinge.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime",
            "-uiTestIPadWorkspace", "-uiTestWorkspaceSyncNormal",
            "-uiTestGPXCleanup", "-uiTestCalendarChineseDateRows", "-skipProductIntroduction",
            "-ShutterMapUITestSection", "tracks", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        if deletesAll { app.launchArguments.append("-uiTestDeleteAllFixtureDays") }
        let id = UUID()
        let session = "shuttermap.ui.duo." + id.uuidString
        app.launchEnvironment["SHUTTERMAP_DUO_DELETION_SESSION"] = id.uuidString
        let ready = expectation(description: "Isolated cloud store and deletion observer are ready")
        var readyToken: Int32 = 0
        XCTAssertEqual(notify_register_dispatch(session + ".ready", &readyToken, .main) { _ in
            ready.fulfill()
        }, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(readyToken) }
        app.launch()
        defer { app.terminate() }
        wait(for: [ready], timeout: 20)
        let dates = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "track-calendar-day-"))
        func date(_ label: String) -> XCUIElement {
            dates.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        }
        func map(_ label: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: "tracks.map-summary")
                .matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        }
        let first = "August 1, 2026"
        let second = "August 2, 2026"
        XCTAssertTrue(date(first).waitForExistence(timeout: 15))
        date(first).tap()
        XCTAssertTrue(map(first).waitForExistence(timeout: 8))
        XCTAssertFalse(date(first).isHittable, "Start by opening the actual compact map detail.")
        XCTContext.runActivity(named: "Open the Duo after selecting its compact map") { _ in
            let calendar = app.descendants(matching: .any)["tracks.calendar-card"].firstMatch
            XCTAssertTrue(calendar.waitForExistence(timeout: 90))
            XCTAssertTrue(date(first).isSelected)
            XCTAssertTrue(map(first).exists)
        }
        let settings = app.buttons["Settings"].firstMatch
        settings.tap()
        XCTAssertTrue(settings.isSelected)
        func deleteDays() {
            let deleted = expectation(description: "TrackStore committed the requested remote deletions")
            var token: Int32 = 0
            XCTAssertEqual(notify_register_dispatch(session + ".deleted", &token, .main) { _ in
                deleted.fulfill()
            }, UInt32(NOTIFY_STATUS_OK))
            defer { notify_cancel(token) }
            XCTAssertEqual(notify_post(session + ".delete"), UInt32(NOTIFY_STATUS_OK))
            wait(for: [deleted], timeout: 10)
            XCTAssertTrue(settings.isSelected)
        }
        if beforeFolding { deleteDays() }
        XCTContext.runActivity(named: "Close the Duo while Settings is selected") { _ in
            let folded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                applicationWindowFrame(in: app).width < 700
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [folded], timeout: 90), .completed)
        }
        if !beforeFolding { deleteDays() }
        app.buttons["Tracks"].firstMatch.tap()
        if deletesAll {
            let empty = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "No Tracks Yet")).firstMatch
            XCTAssertTrue(empty.waitForExistence(timeout: 8))
            let back = app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@", ["Back", "Tracks", "Show Sidebar"])).firstMatch
            XCTAssertFalse(back.exists && back.isHittable, "The empty sidebar has no detail-to-list back action.")
            XCTAssertFalse(app.maps.firstMatch.exists)
            return
        }
        XCTAssertTrue(date(second).waitForExistence(timeout: 8), "Return to the compact calendar after the map's day is removed.")
        XCTAssertTrue(date(second).isHittable)
        date(second).tap()
        XCTAssertTrue(map(second).waitForExistence(timeout: 8))
    }

    func testFourTabsOnTheActiveDuoDisplay() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires the iPhone Duo simulator and its native display.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-uiTestCalendarGesture", "-uiTestRootTabs", "-uiTestSettingsLifetime", "-uiTestGPXCleanup",
            "-uiTestCalendarChineseDateRows",
            "-skipProductIntroduction", "-ShutterMapUITestSection", "today",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        // Device Hub sets the hardware pose and orientation for this pass.
        app.launch()
        defer { app.terminate() }
        // The wide Duo presents its tabs on the trailing edge as individual buttons.
        let location = app.buttons["Location"].firstMatch
        XCTAssertTrue(location.waitForExistence(timeout: 15))
        XCTAssertTrue(location.isSelected)
        for (title, content) in [("Tracks", ["tracks.page-scroll", "tracks.calendar-card"]),
                                 ("Match", ["photos.source-header"]), ("Settings", ["settings.matchRange"]),
                                 ("Location", ["dashboard.lowPower-toggle"])] {
            let tab = app.buttons[title].firstMatch
            XCTAssertTrue(tab.isHittable, title)
            tab.tap()
            XCTAssertTrue(tab.isSelected, title)
            if title == "Tracks" { verifyDateSelection(in: app) }
            let page = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", content)).firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 6), title)
            let size = applicationWindowFrame(in: app).size
            // The cover stays the simulator's main screen while the inner display is active.
            let windowAspect = min(size.width, size.height) / max(size.width, size.height)
            let capture = XCUIScreen.screens.map { $0.screenshot() }.min { lhs, rhs in
                func aspectDifference(_ shot: XCUIScreenshot) -> CGFloat {
                    let pixels = shot.image.size
                    return abs(min(pixels.width, pixels.height) / max(pixels.width, pixels.height) - windowAspect)
                }
                return aspectDifference(lhs) < aspectDifference(rhs)
            } ?? XCUIScreen.main.screenshot()
            let screenshot = XCTAttachment(screenshot: capture)
            screenshot.name = "Duo \(Int(size.width))x\(Int(size.height)) \(title)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    private func verifyDateSelection(in app: XCUIApplication) {
        let calendarDays = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "track-calendar-day-"))
        func showCalendar() {
            if calendarDays.firstMatch.exists { return }
            let navigation = app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@", ["Back", "Tracks", "Show Sidebar"]))
            if navigation.firstMatch.exists && navigation.firstMatch.isHittable {
                navigation.firstMatch.tap()
            } else {
                let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.002, dy: 0.42))
                let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.42))
                edge.press(forDuration: 0.1, thenDragTo: middle)
            }
            XCTAssertTrue(calendarDays.firstMatch.waitForExistence(timeout: 4), "The Tracks calendar must be reachable from the map.")
        }
        showCalendar()
        for date in ["August 1, 2026", "August 2, 2026"] {
            let day = calendarDays.matching(NSPredicate(format: "label CONTAINS %@", date)).firstMatch
            if date == "August 1, 2026" {
                XCTAssertTrue(day.isHittable, date)
                day.tap()
            } else {
                let row = app.descendants(matching: .any).matching(NSPredicate(
                    format: "(identifier BEGINSWITH %@ OR identifier BEGINSWITH %@) AND label CONTAINS %@",
                    "tracks.day-row-", "tracks.workspace-day-row-", date
                )).firstMatch
                let list = app.descendants(matching: .any).matching(identifier: "tracks.page-scroll").firstMatch
                for _ in 0..<3 where !row.isHittable && list.exists {
                    let edge = list.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.78))
                    let above = list.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.30))
                    edge.press(forDuration: 0.1, thenDragTo: above)
                }
                XCTAssertTrue(row.isHittable, date)
                row.tap()
            }
            XCTAssertTrue(app.maps.firstMatch.waitForExistence(timeout: 6))
            let summary = app.descendants(matching: .any).matching(identifier: "tracks.map-summary")
                .matching(NSPredicate(format: "label CONTAINS %@", date)).firstMatch
            XCTAssertTrue(summary.waitForExistence(timeout: 6), date)
            if date == "August 1, 2026",
               ProcessInfo.processInfo.environment["SHUTTERMAP_TEST_DUO_FOLD"] == "1" {
                XCTContext.runActivity(named: "Fold the real Duo with August 1 selected") { _ in
                    let before = applicationWindowFrame(in: app).size
                    let folded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                        let now = applicationWindowFrame(in: app).size
                        return min(now.width, now.height) < min(before.width, before.height) - 100
                    }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [folded], timeout: 90), .completed)
                    XCTAssertTrue(app.buttons["Tracks"].firstMatch.isSelected)
                    if !summary.exists {
                        XCTAssertTrue(day.isSelected, "The folded calendar must retain the previously selected date.")
                        day.tap()
                    }
                    XCTAssertTrue(summary.waitForExistence(timeout: 6), date)
                }
            }
            showCalendar()
        }
    }
}
