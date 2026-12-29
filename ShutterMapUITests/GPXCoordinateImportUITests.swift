import XCTest

final class GPXCoordinateImportUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    private func launch(chinese: Bool, largeText: Bool = false) {
        app.launchArguments = ["-uiTestGPXCoordinateImport", "-locationStorageMode", "localOnly",
                               "-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
                               "-AppleLocale", chinese ? "zh_CN" : "en_US"]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        XCTAssertTrue(app.buttons["coordinate.fixture.open-gcj"].waitForExistence(timeout: 10))
    }

    private func select(_ source: String) {
        let choice = app.descendants(matching: .any)["gpx.coordinateSource.\(source)"].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        XCTAssertTrue(choice.isHittable)
        choice.tap()
        expectation(for: NSPredicate { _, _ in choice.isSelected }, evaluatedWith: choice)
        waitForExpectations(timeout: 5)
    }

    private func confirm() {
        let button = app.buttons["gpx.coordinateImport.confirm"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertTrue(button.isHittable)
        button.tap()
    }

    func testChinesePickerConvertsOnlyExplicitGCJSource() {
        launch(chinese: true)
        app.buttons["coordinate.fixture.open-gcj"].tap()
        select("gcj02")
        attachScreenshot("Chinese coordinate source picker")
        confirm()
        let result = app.staticTexts["coordinate.fixture.result"]
        let confirmButton = app.buttons["gpx.coordinateImport.confirm"]
        guard confirmButton.waitForNonExistence(timeout: 15) else {
            attachScreenshot("Chinese coordinate import sheet did not dismiss")
            XCTFail("The source sheet must close before observing import completion; state=\(result.label)")
            return
        }
        var observedState = "<not observed>"
        let terminal = NSPredicate { _, _ in
            // Read the fixture once per poll; errors are terminal outcomes too.
            observedState = result.label
            return observedState.hasPrefix("imported:") || observedState.hasPrefix("error:")
                || observedState == "verification-failed" || observedState == "cancelled"
        }
        let completion = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: terminal, object: result
        )], timeout: 20)
        guard completion == .completed else {
            attachScreenshot("Chinese coordinate import completion timeout")
            XCTFail("The import must reach a terminal state; last state=\(observedState)")
            return
        }
        guard observedState.hasPrefix("imported:"),
              observedState.hasSuffix(":gcj02:original-preserved") else {
            attachScreenshot("Chinese coordinate import failed")
            XCTFail("Expected an explicit GCJ-02 import preserving the original; state=\(observedState)")
            return
        }
        let coordinate = app.staticTexts["coordinate.fixture.value"].label
        if coordinate != "39.915000000,116.404000000" {
            attachScreenshot("Chinese coordinate import coordinate mismatch")
        }
        XCTAssertEqual(coordinate, "39.915000000,116.404000000")
    }

    func testEnglishCancelPreservesStoreAndNextFileDefaultsToWGS84() {
        launch(chinese: false)
        let before = app.staticTexts["coordinate.fixture.count"].label
        app.buttons["coordinate.fixture.open-gcj"].tap()
        select("bd09")
        app.buttons["gpx.coordinateImport.cancel"].tap()
        let result = app.staticTexts["coordinate.fixture.result"]
        expectation(for: NSPredicate(format: "label == 'cancelled'"), evaluatedWith: result)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(app.staticTexts["coordinate.fixture.count"].label, before)
        app.buttons["coordinate.fixture.open-wgs"].tap()
        XCTAssertTrue(app.buttons["gpx.coordinateImport.confirm"].waitForExistence(timeout: 5))
        attachScreenshot("English coordinate source picker defaults for a new file")
        confirm()
        expectation(for: NSPredicate(format: "label CONTAINS %@", ":wgs84:original-preserved"), evaluatedWith: result)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(app.staticTexts["coordinate.fixture.value"].label, "39.915000000,116.404000000")
    }

    func testLargeTextKeepsSourceChoicesAndPinnedImportActionsReachable() {
        launch(chinese: true, largeText: true)
        app.buttons["coordinate.fixture.open-gcj"].tap()
        let confirmButton = app.buttons["gpx.coordinateImport.confirm"]
        let cancelButton = app.buttons["gpx.coordinateImport.cancel"]
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 5))
        for button in [confirmButton, cancelButton] {
            XCTAssertTrue(button.isHittable)
            if !applicationWindowFrame(in: app).contains(button.frame) {
                attachFrameDiagnostics(in: app, scrollView: app.scrollViews.firstMatch,
                                       target: button, name: "GPX import action boundary")
            }
            XCTAssertTrue(applicationWindowFrame(in: app).contains(button.frame))
        }
        let lastChoice = app.buttons["gpx.coordinateSource.bd09"]
        for _ in 0..<6 {
            if lastChoice.exists && lastChoice.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        select("bd09")
        XCTAssertTrue(confirmButton.isHittable)
        XCTAssertTrue(cancelButton.isHittable)
        attachScreenshot("Large text coordinate picker keeps actions visible")
        cancelButton.tap()
        XCTAssertTrue(app.buttons["coordinate.fixture.open-gcj"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["coordinate.fixture.result"].label, "cancelled")
    }

    private func attachScreenshot(_ name: String) {
        // Wait for the fitted sheet's selection/size transition before visual QA.
        Thread.sleep(forTimeInterval: 0.5)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
