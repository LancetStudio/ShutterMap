import XCTest
@testable import ShutterMap

final class MapAppearanceRegressionTests: XCTestCase {
    private func rootViewSource() throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/RootView.swift"
        ), encoding: .utf8)
    }

    private func section(_ source: String, from start: String, to end: String) throws -> String {
        let lower = try XCTUnwrap(source.range(of: start))
        let upper = try XCTUnwrap(source.range(of: end,
                                             range: lower.upperBound..<source.endIndex))
        return String(source[lower.lowerBound..<upper.lowerBound])
    }

    func testTodayMapResetsCameraAndSelectionOnDayChangeOnly() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/DashboardView.swift"
        ), encoding: .utf8)
        let panel = try section(source, from: "private var workspaceTodayTrack: some View {",
                                to: "private let navigationTitle")
        let todayMap = try section(panel, from: "if let track {", to: "} else {")
        let expression = todayMap.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertTrue(expression.hasSuffix("DayTrackMapView(track:track).id(track.id)"))
        XCTAssertTrue(panel.contains("let track = store.dayTrack(containing: workspaceTrackDate)"))
        XCTAssertTrue(panel.contains("track?.points.count ?? 0"))
        XCTAssertTrue(panel.contains(".NSCalendarDayChanged"))
        XCTAssertTrue(panel.contains(".NSSystemTimeZoneDidChange"))
        XCTAssertTrue(panel.contains(".onChange(of: scenePhase, initial: true)"))
    }

    @MainActor
    func testTodayMapLooksUpPreloadedTracksAcrossLocalMidnightWithoutAnotherLocation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TodayTrackRegression.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        defaults.set(LocationStorageMode.localOnly.rawValue, forKey: LocationStorageMode.defaultsKey)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9)))
        let earlier = midnight.addingTimeInterval(-60)
        let store = TrackStore(storageDirectory: directory, defaults: defaults, deferInitialLocalLoad: false,
                               calendarProvider: { calendar })
        for (index, time) in [earlier, midnight, midnight.addingTimeInterval(60)].enumerated() {
            _ = store.append(LocationPoint(timestamp: time, latitude: Double(index), longitude: 120,
                                           horizontalAccuracy: 3, source: .timedGPS))
        }
        let before = try XCTUnwrap(store.dayTrack(containing: earlier))
        let after = try XCTUnwrap(store.dayTrack(containing: midnight))
        XCTAssertNotEqual(before.id, after.id)
        XCTAssertEqual(before.points.count, 1)
        XCTAssertEqual(after.points.count, 2)
        XCTAssertEqual(store.dayTrack(containing: midnight.addingTimeInterval(3600))?.id, after.id)
    }

    func testMapBodyClipsBothLoadingAndInteractiveContentToSharedCardCorners() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/TracksView.swift"
        ), encoding: .utf8)
        let lower = try XCTUnwrap(source.range(of: "struct DayTrackMapView: View {"))
        let upper = try XCTUnwrap(source.range(of: "private var trackMap: some View {",
                                             range: lower.upperBound..<source.endIndex))
        let body = String(source[lower.lowerBound..<upper.lowerBound])
        XCTAssertTrue(body.contains("if renderPlan.isPrepared {"))
        XCTAssertTrue(body.contains(".clipShape(RoundedRectangle("))
        XCTAssertTrue(body.contains("cornerRadius: ShutterMapDesign.workspaceCardCornerRadius"))
        XCTAssertTrue(body.contains("style: .continuous"))
        XCTAssertFalse(body.contains(".accessibilityIdentifier("),
                       "A Group identifier propagates and hides existing map summary and point-control identifiers")
        let taskStart = try XCTUnwrap(body.range(of: ".task(id:"))
        let taskEnd = try XCTUnwrap(body.range(
            of: ") {", range: taskStart.upperBound..<body.endIndex
        ))
        let taskIdentity = String(body[taskStart.upperBound..<taskEnd.lowerBound])
        XCTAssertEqual(taskIdentity, " renderInputID")
        let inputIdentity = try section(body, from: "private var renderInputID: String {",
                                        to: "var body: some View {")
        for dependency in ["track.renderID", "settings.mapDisplayCorrectionEnabled",
                           "MapDisplayCoordinatePolicy.schemaRevision"] {
            XCTAssertTrue(inputIdentity.contains(dependency),
                          "The map must refresh when track data or its display policy changes: \(dependency)")
        }
        XCTAssertFalse(body.contains(".drawingGroup("),
                       "Rounded corners must not rasterize the live map into a separate bitmap")
        XCTAssertFalse(body.contains(".allowsHitTesting(false)"))
    }

    func testMacMapPanePinsHeaderAboveFlexibleCanvasForEveryState() throws {
        let root = try rootViewSource()
        let pane = try section(root, from: "private var mapPane: some View {",
                               to: "private var mapContent: some View {")
        let normalized = pane.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        let header = try XCTUnwrap(pane.range(of: ".accessibilityIdentifier(\"workspace.map-header\")"))
        let canvas = try XCTUnwrap(pane.range(of: "ZStack {"))
        XCTAssertLessThan(header.lowerBound, canvas.lowerBound,
                          "The fixed title must remain above the flexible content, never inside the empty-state layout")
        XCTAssertTrue(pane.contains(".frame(height: MacWorkspaceLayout.headerHeight)"))
        XCTAssertTrue(normalized.contains(
            "ZStack { mapContent } .frame(maxWidth: .infinity, maxHeight: .infinity)"
        ), "Intrinsic-height empty/loading content must fill the space below the header")
        XCTAssertTrue(normalized.contains(
            "} .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top) "
                + ".background(ShutterMapDesign.workspaceBackground) .anchorPreference("
        ), "The map pane itself must fill its split column and explicitly pin its content to the top")
        XCTAssertTrue(pane.contains("Text(selectedTrack?.day.formatted(date: .complete, time: .omitted)"))
        XCTAssertTrue(pane.contains("L10n.text(\"轨迹地图\")"))
        XCTAssertTrue(pane.contains("if !isTrackSidebarVisible { sidebarToggle }"))
        XCTAssertTrue(pane.contains(".padding(.leading, isTrackSidebarVisible ? 0 : 80)"))
        XCTAssertTrue(pane.contains(".gesture(WindowDragGesture())"))
    }

    func testMacMapCanvasKeepsSelectedLoadingAndEmptyContentInOneViewTree() throws {
        let root = try rootViewSource()
        let pane = try section(root, from: "private var mapPane: some View {",
                               to: "private var mapContent: some View {")
        XCTAssertEqual(pane.components(separatedBy: "mapContent").count - 1, 1,
                       "All data states must share one flexible canvas, not separately sized copies")
        XCTAssertFalse(pane.contains("if store.isLoadingHistory"))
        XCTAssertFalse(pane.contains(".id(isTrackSidebarVisible)"))
        let content = try section(root, from: "private var mapContent: some View {",
                                  to: "private var sidebarEmptyState: some View {")
        for retained in ["if store.isLoadingHistory", "historyLoadingState",
                         "else if let selectedTrack", "DayTrackMapView(track: selectedTrack)",
                         ".id(selectedTrack.id)", "mapEmptyState"] {
            XCTAssertTrue(content.contains(retained), retained)
        }
        XCTAssertFalse(content.contains(".navigationTitle("))
        let empty = try section(root, from: "private var mapEmptyState: some View {",
                                to: "private var cloudToolbarButtonTitle: String {")
        for cloudState in ["case .syncing:", "case .idle, .success:",
                           "case .unavailable(let message):", "case .disabled:"] {
            XCTAssertTrue(empty.contains(cloudState), cloudState)
        }
        XCTAssertTrue(empty.contains("ProgressView()"),
                      "The short pending-iCloud view that exposed the vertical centering bug must remain covered")
        XCTAssertTrue(empty.contains("ContentUnavailableView("))
    }

    func testMacMapCanvasUsesSharedCardInsetsWithoutBlockingMapControls() throws {
        let root = try rootViewSource()
        let pane = try section(root, from: "private var mapPane: some View {",
                               to: "private var mapContent: some View {")
        let canvas = try section(pane, from: "ZStack {", to: ".anchorPreference(")
        let normalized = canvas.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
        XCTAssertTrue(normalized.contains(
            ".frame(maxWidth: .infinity, maxHeight: .infinity) "
                + ".modifier(TrackSectionCardStyle()) .padding(MacWorkspaceLayout.contentInsets)"
        ), "Loading, unavailable, and actual map content must share the same card surface and outer gutters")
        XCTAssertTrue(canvas.contains(".accessibilityIdentifier(\"workspace.map-canvas\")"))
        for blockedBehavior in [".allowsHitTesting(false)", ".drawingGroup(",
                                ".accessibilityElement(children: .ignore)",
                                ".accessibilityElement(children: .combine)"] {
            XCTAssertFalse(canvas.contains(blockedBehavior), blockedBehavior)
        }
        let card = try section(root, from: "struct TrackSectionCardStyle: ViewModifier {",
                               to: "struct ShutterMapWorkspacePage<")
        XCTAssertTrue(card.contains("cornerRadius: ShutterMapDesign.workspaceCardCornerRadius"))
        XCTAssertTrue(card.contains(".background(background, in: shape)"))
        XCTAssertTrue(card.contains(".clipShape(shape)"))
        XCTAssertTrue(card.contains(".accessibilityElement(children: .contain)"),
                      "The real canvas container must retain native map and overlay accessibility children")
    }
}
