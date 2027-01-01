import OSLog
import SwiftUI
#if os(iOS)
import UIKit
#endif
#if DEBUG
import CloudKit
import Combine
import notify
#endif

#if os(macOS)
enum ShutterMapWindowID {
    static let settings = "settings"
}
#endif

/// Settles the bounded metadata lifecycle pass, then records location demand
/// without waiting behind a CloudKit request. The shared arbiter preserves the
/// private-database order, while launch and activation remain responsive even
/// when the framework delays a request or its cancellation callback.
@MainActor
enum LifecycleCloudRefreshSequence {
    static func run(
        canContinue: () -> Bool = { true },
        refreshMetadata: () async -> Bool,
        requestLocation: () -> Void
    ) async {
        guard !Task.isCancelled, canContinue() else { return }
        _ = await refreshMetadata()
        // A user pause invalidates this pass even if the metadata request
        // finishes after cancellation. Ordinary backoff still allows location.
        guard !Task.isCancelled, canContinue() else { return }
        requestLocation()
    }
}

/// Check eligibility after every suspension. On iOS the foreground loop must
/// leave background capture to its independent location session and scheduler.
@MainActor
enum ForegroundGPXRefreshLoop {
    @discardableResult
    static func refreshIfEligible(
        canRefresh: () -> Bool,
        refresh: (GPXLocationCaptureContext) async -> Void
    ) async -> Bool {
        // Activation work can outlive the foreground period that started it.
        // Read live eligibility immediately before issuing the capture request.
        guard !Task.isCancelled, canRefresh() else { return false }
        await refresh(.foreground)
        return true
    }

    static func run(
        canRefresh: () -> Bool,
        nextScheduledDate: () -> Date?,
        now: () -> Date = { Date() },
        wait: (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        refresh: (GPXLocationCaptureContext) async -> Void
    ) async {
        while !Task.isCancelled, nextScheduledDate() != nil {
            guard await refreshIfEligible(canRefresh: canRefresh, refresh: refresh) else { return }
            guard !Task.isCancelled, canRefresh(),
                  let nextDate = nextScheduledDate() else { return }
            do {
                // Recheck earlier retries within a minute. Using the date as
                // the task identity could cancel a refresh's own file write
                // when that refresh advances its schedule before writing.
                try await wait(min(max(nextDate.timeIntervalSince(now()), 60), 60))
            } catch {
                return
            }
        }
    }
}

@main
struct ShutterMapApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = TrackStore.shared
    @StateObject private var recorder = LocationRecorder.shared
    @StateObject private var cloud = CloudSyncService.shared
    @StateObject private var settings = AppSettings.shared
    @StateObject private var metadataCloud = MetadataCloudSyncService.shared
    @StateObject private var dailyGPX = DailyGPXExportService.shared
    @StateObject private var purchase = PurchaseManager.shared
    @State private var initialCloudRefreshCompleted = false

    private static let startupLogger = Logger(
        subsystem: AppIdentity.namespace,
        category: "Startup"
    )

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            #if DEBUG
            if GPSCoordinateUITestFixture.isEnabled {
                GPSCoordinateUITestFixture()
            } else if GPXCoordinateImportUITestFixture.isEnabled {
                GPXCoordinateImportUITestFixture()
            } else if CalendarGestureUITestFixture.isEnabled {
                CalendarGestureUITestFixture()
            } else {
                appContent
            }
            #else
            appContent
            #endif
        }
        .defaultSize(width: 1_480, height: 840)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: Set(["*"]))
        .commands {
            ShutterMapMacCommands()
        }

        Window("ShutterMap 设置", id: ShutterMapWindowID.settings) {
            SettingsView()
                .environmentObject(store)
                .environmentObject(cloud)
                .environmentObject(settings)
                .environmentObject(metadataCloud)
                .environmentObject(dailyGPX)
                .environmentObject(purchase)
                .task { await purchase.prepareForLaunch() }
                .background {
                    MacSettingsWindowChromeConfigurator()
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                .frame(
                    minWidth: 680,
                    idealWidth: 820,
                    maxWidth: .infinity,
                    minHeight: 620,
                    idealHeight: 760,
                    maxHeight: .infinity
                )
        }
        .defaultSize(width: 820, height: 760)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        #else
        WindowGroup {
            #if DEBUG
            #if targetEnvironment(simulator)
            if PhotoLibraryBatchUITestFixture.isEnabled {
                PhotoLibraryBatchUITestFixture()
            } else {
                iOSDebugContent
            }
            #else
            iOSDebugContent
            #endif
            #else
            appContent
            #endif
        }
        #endif
    }

    #if os(iOS) && DEBUG
    @ViewBuilder
    private var iOSDebugContent: some View {
        if GPSCoordinateUITestFixture.isEnabled {
            GPSCoordinateUITestFixture()
        } else if GPXCoordinateImportUITestFixture.isEnabled {
            GPXCoordinateImportUITestFixture()
        } else if CalendarGestureUITestFixture.isEnabled {
            CalendarGestureUITestFixture()
        } else {
            appContent
        }
    }
    #endif

    private var appContent: some View {
        RootView()
            #if os(macOS)
            .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
            #endif
            .environmentObject(store)
            .environmentObject(recorder)
            .environmentObject(cloud)
            .environmentObject(settings)
            .environmentObject(metadataCloud)
            .environmentObject(dailyGPX)
            .environmentObject(purchase)
            .task {
                let locationStopGeneration = cloud.userRequestStopGeneration
                let metadataStopGeneration = metadataCloud.userRequestStopGeneration
                purchase.setApplicationActive(scenePhase == .active)
                store.refreshTrackIndexForCurrentTimeZone()
                // Preserve the access gate before any potentially slow cloud
                // maintenance. Paid recording must never remain locked behind
                // a delayed CloudKit request.
                await purchase.prepareForLaunch()
                Self.startupLogger.info("Purchase launch preparation completed")
                settings.refreshICloudSettingsIfNeeded()
                Self.startupLogger.info("Settings refresh completed")
                #if os(iOS)
                recorder.applicationDidBecomeActive()
                recorder.ensureLowPowerAnchorInForegroundIfNeeded()
                #endif
                do {
                    let metadataLease = metadataCloud
                        .beginAutomaticRefreshDeferral()
                    defer {
                        metadataCloud.endAutomaticRefreshDeferral(
                            metadataLease
                        )
                    }
                    await LifecycleCloudRefreshSequence.run(
                        canContinue: {
                            cloud.userRequestStopGeneration == locationStopGeneration
                                && metadataCloud.userRequestStopGeneration == metadataStopGeneration
                        },
                        refreshMetadata: {
                            await metadataCloud.refreshForAppActivation(
                                automaticRefreshDeferralLease: metadataLease
                            )
                        },
                        requestLocation: {
                            cloud.requestAppActivationRefresh()
                        }
                    )
                }
                _ = await dailyGPX.exportPendingDatesAndCurrentDayInBackground(
                    now: Date(),
                    advancesSchedule: false
                )
                initialCloudRefreshCompleted = true
                Self.startupLogger.info("Initial cloud lifecycle completed")
                #if os(iOS)
                BackgroundScheduler.shared.scheduleNext()
                #endif
            }
            .task(id: scenePhase == .active && initialCloudRefreshCompleted) {
                guard scenePhase == .active, initialCloudRefreshCompleted else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(CloudAutomaticRefreshPolicy.foregroundInterval))
                    } catch { return }
                    guard !Task.isCancelled else { return }
                    metadataCloud.requestForegroundRefreshIfNeeded()
                    cloud.requestForegroundRefreshIfNeeded()
                }
            }
            .task(id: gpxScheduleIdentifier) {
                await ForegroundGPXRefreshLoop.run(
                    canRefresh: {
                        guard initialCloudRefreshCompleted,
                              purchase.hasFullAccess else { return false }
                        #if os(iOS)
                        guard scenePhase == .active else { return false }
                        // The scene can lag the application's actual state
                        // during locking or a foreground/background transition.
                        return UIApplication.shared.applicationState == .active
                        #else
                        return true
                        #endif
                    },
                    nextScheduledDate: { dailyGPX.nextScheduledExportDate },
                    refresh: { context in
                        await cloud.refreshGPXIfDue(captureContext: context)
                    }
                )
            }
            .onChange(of: scenePhase) { _, phase in
                purchase.setApplicationActive(phase == .active)
                if phase == .active {
                    store.refreshTrackIndexForCurrentTimeZone()
                    #if os(iOS)
                    recorder.applicationDidBecomeActive()
                    recorder.ensureLowPowerAnchorInForegroundIfNeeded()
                    #endif
                    let locationStopGeneration = cloud.userRequestStopGeneration
                    let metadataStopGeneration = metadataCloud.userRequestStopGeneration
                    Task {
                        // The initial `.task` already performs the same full
                        // reconciliation. Avoid a second launch-time CloudKit
                        // burst before it finishes, which can provoke a
                        // transient rate limit on slower mobile networks.
                        guard initialCloudRefreshCompleted else { return }
                        await purchase.refreshEntitlements()
                        settings.refreshICloudSettingsIfNeeded()
                        do {
                            let metadataLease = metadataCloud
                                .beginAutomaticRefreshDeferral()
                            defer {
                                metadataCloud.endAutomaticRefreshDeferral(
                                    metadataLease
                                )
                            }
                            await LifecycleCloudRefreshSequence.run(
                                canContinue: {
                                    cloud.userRequestStopGeneration == locationStopGeneration
                                        && metadataCloud.userRequestStopGeneration == metadataStopGeneration
                                },
                                refreshMetadata: {
                                    await metadataCloud.refreshForAppActivation(
                                        automaticRefreshDeferralLease:
                                            metadataLease
                                    )
                                },
                                requestLocation: {
                                    cloud.requestAppActivationRefresh()
                                }
                            )
                        }
                        _ = await dailyGPX.exportPendingDatesAndCurrentDayInBackground(
                            now: Date(),
                            advancesSchedule: false
                        )
                        #if os(iOS)
                        BackgroundScheduler.shared.scheduleNext()
                        #endif
                        // Scheduled capture/export is useful on activation,
                        // but no entitlement, settings, or lifecycle state is
                        // allowed to wait behind its CloudKit pass.
                        // The same activation must not restart cloud work
                        // after a pause during metadata or local GPX export.
                        await ForegroundGPXRefreshLoop.refreshIfEligible(
                            canRefresh: {
                                guard scenePhase == .active,
                                      cloud.userRequestStopGeneration == locationStopGeneration,
                                      metadataCloud.userRequestStopGeneration == metadataStopGeneration
                                else { return false }
                                #if os(iOS)
                                return UIApplication.shared.applicationState == .active
                                #else
                                return true
                                #endif
                            },
                            refresh: { context in
                                _ = await cloud.refreshGPXIfDue(
                                    captureContext: context,
                                    recoverOverdueCaptureOnActivation: true
                                )
                            }
                        )
                    }
                } else if phase == .background {
                    metadataCloud.flushBeforeBackgrounding()
                    #if os(iOS)
                    recorder.applicationDidEnterBackground()
                    BackgroundScheduler.shared.scheduleNext()
                    #endif
                }
            }
            .onChange(of: store.isLoadingHistory) { _, isLoading in
                if !isLoading {
                    #if os(iOS)
                    recorder.syncLowPowerDepartureGeofenceIfNeeded()
                    if scenePhase == .active {
                        recorder.ensureLowPowerAnchorInForegroundIfNeeded()
                    }
                    BackgroundScheduler.shared.scheduleNext()
                    #endif
                    Task {
                        _ = await dailyGPX.exportPendingDatesAndCurrentDayInBackground(
                            now: Date(),
                            advancesSchedule: false
                        )
                    }
                }
            }
            #if os(iOS)
            .onChange(of: store.hasCompleteHistoryForGPX) { _, hasHistory in
                guard hasHistory else { return }
                recorder.syncLowPowerDepartureGeofenceIfNeeded()
                if scenePhase == .active {
                    recorder.ensureLowPowerAnchorInForegroundIfNeeded()
                }
                BackgroundScheduler.shared.scheduleNext()
            }
            #endif
            .onChange(of: settings.gpxFileGrouping) { _, _ in
                Task {
                    _ = await dailyGPX.exportPendingDatesAndCurrentDayInBackground(
                        now: Date(),
                        advancesSchedule: false
                    )
                }
            }
    }

    private var gpxScheduleIdentifier: String {
        #if os(iOS)
        let sceneIdentifier = "\(scenePhase == .active)-"
        #else
        let sceneIdentifier = ""
        #endif
        return "\(sceneIdentifier)\(initialCloudRefreshCompleted)-\(purchase.hasFullAccess)-\(settings.automaticGPXExportEnabled)-\(settings.gpxUpdateIntervalSeconds)-\(settings.gpxFileGrouping.rawValue)-\(recorder.isLowPowerRecordingEnabled)-\(recorder.isRecording)-\(settings.lowPowerStationaryUpdateIntervalSeconds)-\(dailyGPX.nextScheduledExportDate != nil)"
    }
}

#if DEBUG
@MainActor
private struct CalendarGestureUITestFixture: View {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTestCalendarGesture")
    }

    private static var usesAccessibilitySize: Bool {
        ProcessInfo.processInfo.arguments.contains(
            "-uiTestCalendarAccessibilitySize"
        )
    }

    @StateObject private var store: TrackStore
    @StateObject private var settings: AppSettings
    @StateObject private var settingsPurchase: PurchaseManager
    @StateObject private var fixtureGPX: DailyGPXExportService
    @StateObject private var locationCloud: CloudSyncService
    @StateObject private var metadataCloud: MetadataCloudSyncService
    @StateObject private var workspaceSyncScenario: WorkspaceSyncUITestScenario
    @State private var hasSeededWorkspaceSync = false
    @State private var selectedWorkspaceSection: AppSection = .today
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    private let fixtureDefaults: UserDefaults

    init() {
        let syncScenario = WorkspaceSyncUITestScenario()
        let processID = ProcessInfo.processInfo.processIdentifier
        // A validated, isolated session allows relaunch persistence UI tests.
        let session = ProcessInfo.processInfo.environment["SHUTTERMAP_UI_OUTPUT_SESSION"]
            .flatMap(UUID.init(uuidString:))?.uuidString ?? String(processID)
        let suiteName = "ShutterMapCalendarGestureUITest.\(session)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("UI tests require an isolated settings suite")
        }
        fixtureDefaults = defaults
        defaults.set(
            (syncScenario.isEnabled ? LocationStorageMode.localAndICloud : .localOnly).rawValue,
            forKey: LocationStorageMode.defaultsKey
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "ShutterMapCalendarGestureUITest-\(processID)",
                isDirectory: true
            )
        let fixtureStore = TrackStore(
            storageDirectory: directory,
            defaults: defaults
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let usesChineseDateRows = ProcessInfo.processInfo.arguments.contains(
            "-uiTestCalendarChineseDateRows"
        )
        let usesLongCalendarHistory = ProcessInfo.processInfo.arguments.contains("-uiTestCalendarLongHistory")
        let fixtureDays = (usesLongCalendarHistory ? [(2020, 1, 1)] : []) + (usesChineseDateRows
            ? (1...31).map { (2026, 8, $0) } + (1...6).map { (2026, 9, $0) }
            : [(2026, 7, 31)] + (1...31).map { (2026, 8, $0) }
                + (1...30).map { (2026, 9, $0) })
        let chineseDateRowCounts = [
            13, 21, 34, 18, 27, 42, 15, 31, 22, 59, 33, 27, 54, 66, 15, 19,
            26, 19, 41, 27, 31, 12, 21, 29, 40, 42, 40, 37, 49, 42, 33,
            31, 40, 25, 24, 27, 13
        ]
        let testsGPXNameConflict = ProcessInfo.processInfo.arguments.contains("-uiTestGPXCleanupNameConflict")
        let testsGPXCleanup = testsGPXNameConflict || ProcessInfo.processInfo.arguments.contains("-uiTestGPXCleanup")
        for (index, components) in fixtureDays.prefix(testsGPXCleanup ? 2 : fixtureDays.count).enumerated() {
            guard let timestamp = calendar.date(from: DateComponents(
                year: components.0,
                month: components.1,
                day: components.2,
                hour: 12
            )) else { continue }
            let pointCount = usesChineseDateRows ? chineseDateRowCounts[index] : 1
            for pointIndex in 0..<pointCount {
                _ = fixtureStore.append(LocationPoint(
                    timestamp: timestamp.addingTimeInterval(Double(pointIndex) * 60),
                    latitude: 31.20 + Double(index) * 0.001
                        + Double(pointIndex) * 0.000_001,
                    longitude: 121.40 + Double(index) * 0.001,
                    horizontalAccuracy: 8,
                    source: .timedGPS
                ))
            }
        }
        _store = StateObject(wrappedValue: fixtureStore)
        let fixtureNotifications = NotificationCenter()
        let fixtureSettings = AppSettings(
            defaults: defaults,
            cloud: nil,
            notificationCenter: fixtureNotifications,
            usesPrivateMetadataCloudSync: syncScenario.isEnabled
                || ProcessInfo.processInfo.arguments.contains("-uiTestSettingsCloudStatus")
        )
        _settings = StateObject(wrappedValue: fixtureSettings)
        if testsGPXCleanup {
            let archive = directory.appendingPathComponent("GPX", isDirectory: true)
            let previousFile = archive.appendingPathComponent("ShutterMap.gpx")
            do {
                try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
                let gpx = GPXExporter.string(points: fixtureStore.points, name: "ShutterMap",
                                             preservingPointIdentifiers: true)
                try Data(gpx.utf8).write(to: previousFile)
                if testsGPXNameConflict, let point = fixtureStore.points.first {
                    let name = DailyGPXPlan.filename(for: point.timestamp, grouping: .daily)
                    let externalRoute = """
                    <gpx version="1.1" creator="Route Planner" xmlns="http://www.topografix.com/GPX/1/1">
                      <rte><name>River Walk</name><desc>Use the east entrance</desc>
                        <rtept lat="31.21" lon="121.40"><time>\(point.timestamp.ISO8601Format())</time></rtept>
                      </rte>
                    </gpx>
                    """
                    try Data(externalRoute.utf8).write(to: archive.appendingPathComponent(name))
                }
            } catch {
                preconditionFailure("Could not prepare the isolated GPX cleanup fixture: \(error)")
            }
            _fixtureGPX = StateObject(wrappedValue: DailyGPXExportService(
                defaults: defaults, settings: fixtureSettings, store: fixtureStore,
                localDirectoryOverride: archive, hasFullAccess: { true }
            ))
        } else {
            _fixtureGPX = StateObject(wrappedValue: .shared)
        }
        let fixtureArbiter = ICloudOperationArbiter()
        _locationCloud = StateObject(wrappedValue: CloudSyncService(
            backend: syncScenario.locationBackend,
            store: fixtureStore,
            settings: fixtureSettings,
            defaults: defaults,
            operationArbiter: fixtureArbiter,
            enablesSystemSideEffects: false
        ))
        _metadataCloud = StateObject(wrappedValue: MetadataCloudSyncService(
            backend: syncScenario.metadataBackend,
            settings: fixtureSettings,
            notificationCenter: fixtureNotifications,
            operationArbiter: fixtureArbiter
        ))
        _workspaceSyncScenario = StateObject(wrappedValue: syncScenario)
        // Settings screenshots and access-row checks use signed-state stand-ins;
        // neither their initial state nor their recovery client contacts StoreKit.
        let rejectedInstallation = ProcessInfo.processInfo.arguments.contains(
            "-uiTestSettingsLifetimeRejected"
        )
        let lifetimePurchase = rejectedInstallation
            || ProcessInfo.processInfo.arguments.contains("-uiTestSettingsLifetime")
        let fixturePurchase: PurchaseManager
        #if os(iOS)
        if MultiScenePurchaseUITestHarness.isEnabled {
            fixturePurchase = MultiScenePurchaseUITestHarness.shared.purchase
            defaults.set(true, forKey: "hasPresentedInitialPurchaseOffer")
            defaults.set(true, forKey: ProductIntroductionState.completedDefaultsKey)
        } else {
            fixturePurchase = PurchaseManager(testing: .init(
                synchronize: {}, lifetimeSnapshot: { .init() }
            ))
        }
        #else
        fixturePurchase = PurchaseManager(testing: .init(
            synchronize: {}, lifetimeSnapshot: { .init() }
        ))
        #endif
        if lifetimePurchase {
            fixturePurchase.receiveVerifiedTransactionForTesting(.init(
                transactionID: "ui-fixture", originalTransactionID: "ui-fixture",
                environment: "Xcode", isRevoked: false
            ))
        }
        _settingsPurchase = StateObject(wrappedValue: fixturePurchase)
    }

    var body: some View {
        let tracks = fixtureContent
            .environmentObject(store)
            .environmentObject(locationCloud)
            .environmentObject(fixtureGPX)
            .environmentObject(settings)
            .environmentObject(metadataCloud)
            .environmentObject(PurchaseManager.shared)
            .environment(\.workspaceSyncReducedMotionOverride,
                         ProcessInfo.processInfo.arguments.contains("-uiTestWorkspaceReduceMotion")
                         ? true : nil)
            .preferredColorScheme(ProcessInfo.processInfo.arguments.contains(
                "-uiTestWorkspaceDarkAppearance"
            ) ? .dark : .light)
            .task {
                guard workspaceSyncScenario.isEnabled, !hasSeededWorkspaceSync else { return }
                hasSeededWorkspaceSync = true
                // Seed real service states without taking the toolbar's user-
                // action path or presenting a success alert.
                _ = await locationCloud.refreshNow()
                guard !Task.isCancelled else { return }
                _ = await metadataCloud.refresh()
                guard !Task.isCancelled else { return }
                workspaceSyncScenario.finishInitialSeeding()
                #if os(iOS)
                await receiveFixtureDeletion()
                #endif
            }

        if Self.usesAccessibilitySize {
            tracks.environment(\.dynamicTypeSize, .accessibility5)
        } else if ProcessInfo.processInfo.arguments.contains("-uiTestLargestStandardText") {
            tracks.environment(\.dynamicTypeSize, .xxxLarge)
        } else {
            tracks
        }
    }

    #if os(iOS)
    private func receiveFixtureDeletion() async {
        guard let id = ProcessInfo.processInfo.environment["SHUTTERMAP_DUO_DELETION_SESSION"].flatMap(UUID.init(uuidString:)),
              let scope = store.activeCloudAccountScope, store.dayTracks.count == 2,
              let firstDay = store.dayTracks.min(by: { $0.day < $1.day }) else { return }
        let session = "shuttermap.ui.duo." + id.uuidString
        let (requests, continuation) = AsyncStream<Void>.makeStream()
        var token: Int32 = 0
        guard notify_register_dispatch(session + ".delete", &token, .main, { _ in
            continuation.yield()
            continuation.finish()
        }) == NOTIFY_STATUS_OK else { return }
        defer { notify_cancel(token) }
        notify_post(session + ".ready")
        for await _ in requests {
            let deletesAll = ProcessInfo.processInfo.arguments.contains("-uiTestDeleteAllFixtureDays")
            let ids = Set((deletesAll ? store.points : firstDay.points).map(\.id))
            do {
                _ = try await store.mergeRemoteInBackground([], deletedRecordIDs: ids, accountScope: scope)
                if store.dayTracks.count == (deletesAll ? 0 : 1), ids.isDisjoint(with: store.points.map(\.id)) {
                    notify_post(session + ".deleted")
                }
            } catch {
                assertionFailure("Unexpected fixture merge error: \(error)")
            }
        }
    }
    #endif

    @ViewBuilder
    private var fixtureContent: some View {
        #if os(iOS)
        if ProcessInfo.processInfo.arguments.contains("-uiTestAdaptivePhone") {
            // Exercise the actual persistent phone tabs with isolated data.
            // This resizable fixture is not a hardware Duo simulator.
            RootView()
                .environmentObject(settingsPurchase)
                .environmentObject(LocationRecorder.shared)
                .defaultAppStorage(fixtureDefaults)
        } else {
            standardFixtureContent
        }
        #else
        standardFixtureContent
        #endif
    }

    @ViewBuilder
    private var standardFixtureContent: some View {
        if ProcessInfo.processInfo.arguments.contains("-uiTestPurchaseRecovery") {
            PurchaseRecoveryUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains("-uiTestSettingsCloudStatus") {
            SettingsCloudStatusUITestFixture(
                settings: settings,
                presentation: ProcessInfo.processInfo.arguments.contains(
                    "-uiTestStandaloneSettings"
                ) ? .standalone : .workspace
            )
            .environmentObject(settingsPurchase)
        } else if ProcessInfo.processInfo.arguments.contains("-uiTestWorkspaceSettings") {
            SettingsView(presentation: ProcessInfo.processInfo.arguments.contains(
                "-uiTestStandaloneSettings"
            ) ? .standalone : .workspace)
                .environmentObject(settingsPurchase)
        } else {
            #if os(macOS)
            MacWorkspaceView()
                .environmentObject(settingsPurchase)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("tracks.workspace-fixture")
            #else
            if MultiScenePurchaseUITestHarness.isEnabled {
                // Keep the actual RootView, its sheet and Settings entry point.
                // Only dependencies, diagnostics and scene activation are fixtures.
                RootView()
                    .environmentObject(settingsPurchase)
                    .environmentObject(LocationRecorder.shared)
                    .defaultAppStorage(fixtureDefaults)
                    .background(MultiScenePurchaseUITestSceneObserver(
                        harness: .shared, purchase: settingsPurchase
                    ))
                    .overlay(alignment: .bottom) {
                        MultiScenePurchaseUITestControls(harness: .shared)
                    }
            } else if ProcessInfo.processInfo.arguments.contains("-uiTestRootTabs") {
                RootView()
                    .environmentObject(settingsPurchase)
                    .environmentObject(LocationRecorder.shared)
            } else if ProcessInfo.processInfo.arguments.contains("-uiTestIPadWorkspace") {
                let isNarrow = ProcessInfo.processInfo.arguments.contains(
                    "-uiTestIPadWorkspaceNarrow"
                )
                IPadWorkspaceView(selectedSection: $selectedWorkspaceSection)
                    .environmentObject(LocationRecorder.shared)
                    .frame(width: isNarrow ? 320 : nil)
                    .environment(\.horizontalSizeClass, isNarrow ? .compact : horizontalSizeClass)
            } else if ProcessInfo.processInfo.arguments.contains("-uiTestDashboard") {
                DashboardView(presentation: ProcessInfo.processInfo.arguments.contains(
                    "-uiTestWorkspaceDashboard"
                ) ? .workspace : .standalone)
                    .environmentObject(LocationRecorder.shared)
            } else if ProcessInfo.processInfo.arguments.contains("-uiTestWorkspacePhotos") {
                PhotoTaggerView(presentation: ProcessInfo.processInfo.arguments.contains(
                    "-uiTestStandalonePhotos"
                ) ? .standalone : .workspace)
                    .environmentObject(settingsPurchase)
            } else if ProcessInfo.processInfo.arguments.contains("-uiTestCalendarWorkspace") {
                TracksView(presentation: .workspace)
                    .frame(width: ProcessInfo.processInfo.arguments.contains(
                        "-uiTestCalendarWorkspaceNarrow"
                    ) ? 540 : nil)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("tracks.workspace-fixture")
            } else {
                TracksView()
            }
            #endif
        }
    }
}

#if os(iOS)
/// Observes real UIKit scene/window/presentation objects around the unchanged
/// RootView. The two application scenes share only this isolated purchase client.
@MainActor
private final class MultiScenePurchaseUITestHarness: ObservableObject {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTestMultiScenePurchase")
    }
    static let shared = MultiScenePurchaseUITestHarness()
    let purchase = PurchaseManager(testing: .init(
        synchronize: { throw CancellationError() },
        lifetimeSnapshot: { .init() }, products: { _ in [] }
    ))
    @Published private(set) var receipt = "{}"
    private var phase = "initial"
    private var windows: [String: WeakWindow] = [:]
    private var sceneOrder: [String] = []
    private var managerIDs = Set<String>()
    private var purchaseObserver: AnyCancellable?
    private var script: Task<Void, Never>?
    private var capturedPresentations: [[String: Any]] = []
    private var requesterSceneID: String?
    private var activationError: String?
    private var setupScheduled = false
    private var createAttemptCount = 0
    private var createRejection = ""
    private static let fixtureSessionKey = "ShutterMapMultiScenePurchaseUITestSession"
    private let sessionID = ProcessInfo.processInfo.environment["SHUTTERMAP_UI_OUTPUT_SESSION"]
        .flatMap(UUID.init(uuidString:))?.uuidString ?? UUID().uuidString
    private var receiptURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "ShutterMap-MultiScenePurchase-\(sessionID).json"
        )
    }

    private final class WeakWindow {
        weak var value: UIWindow?
        init(_ value: UIWindow) { self.value = value }
    }

    private init() {
        purchaseObserver = purchase.$offerPresentationTarget.sink { [weak self] target in
            guard target != nil else { return }
            Task { @MainActor [weak self] in
                guard let self, self.phase == "ready" else { return }
                self.observeActualPurchasePresentation()
            }
        }
    }

    func register(_ window: UIWindow, purchase: PurchaseManager) {
        guard let scene = window.windowScene else { return }
        let id = scene.session.persistentIdentifier
        if windows[id] == nil { sceneOrder.append(id) }
        windows[id] = WeakWindow(window)
        managerIDs.insert(String(describing: ObjectIdentifier(purchase)))
        var info = scene.session.userInfo ?? [:]
        info[Self.fixtureSessionKey] = sessionID
        scene.session.userInfo = info
        updateReceipt()
        guard !setupScheduled else { return }
        setupScheduled = true
        // Clean only sessions explicitly marked by an earlier run of this
        // fixture. Unmarked application sessions and other apps are untouched.
        for session in UIApplication.shared.openSessions {
            guard session.persistentIdentifier != id,
                  let previous = session.userInfo?[Self.fixtureSessionKey] as? String,
                  previous != sessionID else { continue }
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil, errorHandler: nil)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            self?.createSecondScene()
        }
    }

    func createSecondScene() {
        createAttemptCount += 1
        guard phase == "initial" else {
            createRejection = "Create request rejected in phase \(phase)"
            updateReceipt()
            return
        }
        if nativeWindows.count == 2 {
            phase = "ready"
            updateReceipt()
            return
        }
        guard let first = nativeWindows.first?.windowScene else {
            createRejection = "No registered native RootView window is attached to a UIWindowScene"
            fail(createRejection)
            return
        }
        guard UIApplication.shared.supportsMultipleScenes else {
            fail("UIKit reports that multiple application scenes are unavailable")
            return
        }
        phase = "creating"
        updateReceipt()
        var request = UISceneSessionActivationRequest(role: .windowApplication)
        let options = UIWindowScene.ActivationRequestOptions()
        options.requestingScene = first
        options.placement = UIWindowSceneStandardPlacement()
        request.options = options
        UIApplication.shared.activateSceneSession(for: request) { [weak self] error in
            self?.fail("Native second-scene activation failed: \(error.localizedDescription)")
        }
        script = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<120 {
                guard !Task.isCancelled, self.phase != "failed" else { return }
                if self.nativeWindows.count == 2 {
                    try? await Task.sleep(for: .milliseconds(500))
                    self.phase = "ready"
                    self.script = nil
                    self.updateReceipt()
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self.fail("Two real UIWindowScenes did not attach their RootView windows")
        }
    }

    private var nativeWindows: [UIWindow] {
        sceneOrder.compactMap { windows[$0]?.value }.filter { $0.windowScene != nil }
    }

    private var nativeSceneIDs: [String] {
        nativeWindows.compactMap { $0.windowScene?.session.persistentIdentifier }
    }

    private func nativePresentations() -> [[String: Any]] {
        nativeWindows.map { window in
            var controller = window.rootViewController?.presentedViewController
            var types: [String] = []
            while let presented = controller {
                types.append(String(reflecting: type(of: presented)))
                controller = presented.presentedViewController
            }
            return [
                "sceneID": window.windowScene?.session.persistentIdentifier ?? "",
                "activationState": window.windowScene?.activationState.rawValue ?? -99,
                "windowID": String(describing: ObjectIdentifier(window)),
                "rootControllerType": window.rootViewController.map { String(reflecting: type(of: $0)) } ?? "",
                "presentedControllerTypes": types,
                "hasPresentedController": !types.isEmpty
            ]
        }
    }

    private func activate(_ id: String) {
        guard let scene = windows[id]?.value?.windowScene else { return }
        var request = UISceneSessionActivationRequest(session: scene.session)
        let options = UIWindowScene.ActivationRequestOptions()
        options.placement = UIWindowSceneStandardPlacement()
        request.options = options
        UIApplication.shared.activateSceneSession(for: request) { [weak self] error in
            self?.fail("Native existing-scene activation failed: \(error.localizedDescription)")
        }
    }

    private func observeActualPurchasePresentation() {
        guard script == nil else { return }
        // The real Settings button is tapped in the one foreground scene of
        // this standard-placement fixture. Record it before inspecting any
        // presenter so a sheet routed to the wrong scene cannot pass the test.
        let requestingWindows = nativeWindows.filter {
            $0.windowScene?.activationState == .foregroundActive
        }
        guard requestingWindows.count == 1,
              let requester = requestingWindows.first?.windowScene?.session.persistentIdentifier else {
            fail("The native fixture could not identify the single requesting foreground scene")
            return
        }
        requesterSceneID = requester
        phase = "observing"
        updateReceipt()
        script = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(800))
            guard let other = self.nativeSceneIDs.first(where: { $0 != requester }) else {
                self.fail("The other real RootView scene was not attached")
                return
            }
            // Some iPad window modes background the original scene. Activate
            // it before sampling so its actual RootView consumes the same state.
            self.activate(other)
            try? await Task.sleep(for: .milliseconds(900))
            self.capturedPresentations = self.nativePresentations()
            self.activate(requester)
            try? await Task.sleep(for: .milliseconds(700))
            guard self.phase != "failed", self.purchase.isShowingOffer else {
                if self.phase != "failed" { self.fail("Purchase was dismissed before native capture") }
                return
            }
            self.phase = "captured"
            self.updateReceipt()
            for _ in 0..<120 {
                guard !Task.isCancelled, self.phase != "failed" else { return }
                if !self.purchase.isShowingOffer,
                   self.nativePresentations().allSatisfy({ $0["hasPresentedController"] as? Bool == false }) {
                    self.phase = "finished"
                    self.script = nil
                    self.updateReceipt()
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self.fail("Native purchase sheets did not finish dismissing")
        }
    }

    private func fail(_ message: String) {
        phase = "failed"
        activationError = message
        script?.cancel()
        script = nil
        updateReceipt()
    }

    private func updateReceipt() {
        let value: [String: Any] = [
            "phase": phase, "sceneIDs": nativeSceneIDs,
            "managerIDs": Array(managerIDs).sorted(),
            "requesterSceneID": requesterSceneID ?? "",
            "capturedPresentations": capturedPresentations,
            "currentPresentations": nativePresentations(),
            "error": activationError ?? "",
            "usesActualRootView": true,
            "sessionID": sessionID, "receiptPath": receiptURL.path,
            "createAttemptCount": createAttemptCount, "createRejection": createRejection,
            "nativeWindowCount": nativeWindows.count,
            "connectedSceneIDs": UIApplication.shared.connectedScenes.map { $0.session.persistentIdentifier }.sorted(),
            "openSessionIDs": UIApplication.shared.openSessions.map(\.persistentIdentifier).sorted()
        ]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            receipt = text
            // Internal fixture evidence survives an inaccessible background
            // scene's AX element or a failed interaction with either sheet.
            try? data.write(to: receiptURL, options: .atomic)
            for window in nativeWindows {
                // UIKit owns this presentation container. Do not insert
                // diagnostic labels into SwiftUI's hosting-controller view.
                guard let view = window.rootViewController?.presentedViewController?.viewIfLoaded?.superview else { continue }
                let tag = 938_104
                let probe: UILabel
                if let existing = view.viewWithTag(tag) as? UILabel {
                    probe = existing
                } else {
                    probe = UILabel(frame: CGRect(x: 8, y: 60, width: 125, height: 20))
                    probe.tag = tag
                    probe.text = "原生窗口检查"
                    probe.font = .systemFont(ofSize: 10)
                    probe.textColor = .secondaryLabel
                    probe.isAccessibilityElement = true
                    probe.accessibilityIdentifier = "multi-scene-purchase.receipt"
                    view.addSubview(probe)
                }
                probe.accessibilityValue = text
            }
        }
    }
}

private struct MultiScenePurchaseUITestSceneObserver: UIViewRepresentable {
    let harness: MultiScenePurchaseUITestHarness
    let purchase: PurchaseManager
    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.didAttach = { window in harness.register(window, purchase: purchase) }
        return view
    }
    func updateUIView(_ view: ObserverView, context: Context) {}
    final class ObserverView: UIView {
        var didAttach: ((UIWindow) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                if let window { self?.didAttach?(window) }
            }
        }
    }
}

private struct MultiScenePurchaseUITestControls: View {
    @ObservedObject var harness: MultiScenePurchaseUITestHarness
    var body: some View {
        HStack {
            Button("创建第二个测试窗口") { harness.createSecondScene() }
                .accessibilityIdentifier("multi-scene-purchase.create")
            Text("原生窗口检查")
                .accessibilityIdentifier("multi-scene-purchase.receipt")
                .accessibilityValue(harness.receipt)
        }
        .font(.caption)
        .padding(8)
        .background(.regularMaterial)
    }
}
#endif

/// Drives the real settings action and metadata state machine with an in-memory
/// backend. Local-only location storage keeps the location CloudKit pass unused.
@MainActor
private struct SettingsCloudStatusUITestFixture: View {
    @StateObject private var metadata: MetadataCloudSyncService
    @State private var hasSeededStatus = false
    private let presentation: SettingsPresentation

    init(settings: AppSettings, presentation: SettingsPresentation) {
        self.presentation = presentation
        _metadata = StateObject(wrappedValue: MetadataCloudSyncService(
            backend: SettingsCloudStatusUITestBackend(
                startsWithFailure: ProcessInfo.processInfo.arguments.contains(
                    "-uiTestSettingsCloudFailure"
                )
            ),
            settings: settings,
            notificationCenter: NotificationCenter(),
            operationArbiter: ICloudOperationArbiter()
        ))
    }

    var body: some View {
        SettingsView(presentation: presentation)
            .environmentObject(metadata)
            .task {
                guard !hasSeededStatus else { return }
                hasSeededStatus = true
                // Seeding bypasses the user-action success alert. Subsequent
                // button taps take the real SettingsView refresh path.
                _ = await metadata.refresh()
            }
    }
}

@MainActor
private final class SettingsCloudStatusUITestBackend: MetadataCloudBackend {
    let containerIdentifier: String? = "iCloud.shuttermap.ui-tests"
    private let startsWithFailure: Bool
    private var accountCheckCount = 0
    private var record: CKRecord?

    init(startsWithFailure: Bool) {
        self.startsWithFailure = startsWithFailure
    }

    func accountStatus() async throws -> CKAccountStatus {
        accountCheckCount += 1
        if accountCheckCount == 1 {
            // A missing account has no automatic retry timer or server gate;
            // only the test's explicit button tap starts the second pass.
            return startsWithFailure ? .noAccount : .available
        }
        // Keep the real service busy long enough for accessibility assertions
        // and a screenshot; cancellation still ends the simulated wait.
        try await Task.sleep(nanoseconds: 8_000_000_000)
        return .available
    }

    func userRecordID() async throws -> CKRecord.ID {
        CKRecord.ID(recordName: "settings-ui-test-user")
    }

    func fetchRecord(withID recordID: CKRecord.ID) async throws -> CKRecord? {
        record
    }

    func saveRecord(_ record: CKRecord) async throws {
        self.record = record
    }
}

/// Keeps the actual iPad workspace's two sync services off production accounts.
/// Slow requests are armed only after both initial passes have settled.
@MainActor
private final class WorkspaceSyncUITestScenario: ObservableObject {
    private enum Mode { case disabled, normal, failure, slow }
    private let mode: Mode
    let locationBackend: WorkspaceLocationCloudUITestBackend?
    let metadataBackend: WorkspaceMetadataCloudUITestBackend?
    var isEnabled: Bool { mode != .disabled }

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        if !arguments.contains("-uiTestIPadWorkspace") {
            mode = .disabled
        } else if arguments.contains("-uiTestWorkspaceSyncFailure") {
            mode = .failure
        } else if arguments.contains("-uiTestWorkspaceSyncSlow") {
            mode = .slow
        } else if arguments.contains("-uiTestWorkspaceSyncNormal") {
            mode = .normal
        } else {
            mode = .disabled
        }
        if mode == .disabled {
            locationBackend = nil
            metadataBackend = nil
        } else {
            locationBackend = WorkspaceLocationCloudUITestBackend(startsWithFailure: mode == .failure)
            metadataBackend = WorkspaceMetadataCloudUITestBackend(startsWithFailure: mode == .failure)
        }
    }

    func finishInitialSeeding() {
        guard mode == .slow else { return }
        locationBackend?.delaysNextPull = true
        metadataBackend?.delaysNextAccountCheck = true
    }
}

@MainActor
private final class WorkspaceLocationCloudUITestBackend: CloudSyncBackend {
    let containerIdentifier = "iCloud.shuttermap.workspace-ui-tests"
    private let startsWithFailure: Bool
    private var accountCheckCount = 0
    private var saved: [CKRecord.ID: CKRecord] = [:]
    private var changes: [CKRecord] = []
    var delaysNextPull = false

    init(startsWithFailure: Bool) { self.startsWithFailure = startsWithFailure }

    func accountStatus() async throws -> CKAccountStatus {
        accountCheckCount += 1
        return startsWithFailure && accountCheckCount == 1 ? .noAccount : .available
    }

    func userRecordName() async throws -> String { "workspace-ui-test-user" }

    func records(for ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, saved[id].map { .success($0) } ?? .failure(CKError(.unknownItem)))
        })
    }

    func modifyRecords(saving records: [CKRecord], deleting ids: [CKRecord.ID],
                       savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
                       atomically: Bool) async throws -> CloudSyncRecordSaveResults {
        for id in ids { saved.removeValue(forKey: id) }
        for record in records {
            saved[record.recordID] = record
            if record.recordType == "LocationPoint",
               record.recordID.zoneID == CloudSyncService.locationZoneID,
               UUID(uuidString: record.recordID.recordName) != nil {
                changes.append(record)
            }
        }
        return CloudSyncRecordSaveResults(saveResults:
            Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) }))
    }

    func recordZones(for ids: [CKRecordZone.ID]) async throws -> [CKRecordZone.ID: Result<CKRecordZone, Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { ($0, .success(CKRecordZone(zoneID: $0))) })
    }

    func saveRecordZone(_ zone: CKRecordZone) async throws -> CloudSyncZoneSaveResults {
        CloudSyncZoneSaveResults(saveResults: [zone.zoneID: .success(zone)])
    }

    private func token(_ offset: Int) -> Data { Data("workspace-page:\(offset)".utf8) }
    private func offset(_ data: Data?) -> Int {
        guard let data, let value = String(data: data, encoding: .utf8),
              value.hasPrefix("workspace-page:"), let number = Int(value.dropFirst(15)) else { return 0 }
        return number
    }

    func isValidChangeTokenData(_ data: Data) -> Bool {
        guard let value = String(data: data, encoding: .utf8), value.hasPrefix("workspace-page:"),
              let number = Int(value.dropFirst(15)) else { return false }
        return number >= 0
    }

    func changePage(since tokenData: Data?, limit: Int) async throws -> CloudSyncChangePage {
        if delaysNextPull {
            delaysNextPull = false
            try await Task.sleep(nanoseconds: 20_000_000_000)
        }
        try Task.checkCancellation()
        let start = min(max(offset(tokenData), 0), changes.count)
        let end = min(start + limit, changes.count)
        let results = Dictionary(changes[start..<end].map { ($0.recordID, Result<CKRecord, Error>.success($0)) },
            uniquingKeysWith: { _, newer in newer })
        return CloudSyncChangePage(modificationResultsByID: results, deletions: [],
            tokenData: token(end), moreComing: end < changes.count)
    }

    func queryPage(inZoneWith zoneID: CKRecordZone.ID?, cursorData: Data?, limit: Int) async throws -> CloudSyncQueryPage {
        // An empty legacy zone needs no account migration. Any V2 query reads
        // the same synthetic records already supplied by the native zone pass.
        guard zoneID != nil else { return CloudSyncQueryPage(matchResults: [], cursorData: nil) }
        let start = min(max(offset(cursorData), 0), changes.count)
        let end = min(start + limit, changes.count)
        return CloudSyncQueryPage(matchResults: changes[start..<end].map { ($0.recordID, .success($0)) },
            cursorData: end < changes.count ? token(end) : nil)
    }

    func subscriptionConfiguration() async throws -> CloudSyncService.LocationSubscriptionConfiguration? {
        CloudSyncService.requiredLocationSubscriptionConfiguration
    }
    func deleteSubscription() async throws {}
    func saveSubscription() async throws {}
}

@MainActor
private final class WorkspaceMetadataCloudUITestBackend: MetadataCloudBackend {
    let containerIdentifier: String? = "iCloud.shuttermap.workspace-ui-tests"
    private let startsWithFailure: Bool
    private var accountCheckCount = 0
    private var record: CKRecord?
    var delaysNextAccountCheck = false

    init(startsWithFailure: Bool) { self.startsWithFailure = startsWithFailure }

    func accountStatus() async throws -> CKAccountStatus {
        accountCheckCount += 1
        if delaysNextAccountCheck {
            delaysNextAccountCheck = false
            try await Task.sleep(nanoseconds: 4_000_000_000)
        }
        return startsWithFailure && accountCheckCount == 1 ? .noAccount : .available
    }
    func userRecordID() async throws -> CKRecord.ID { CKRecord.ID(recordName: "workspace-ui-test-user") }
    func fetchRecord(withID recordID: CKRecord.ID) async throws -> CKRecord? { record }
    func saveRecord(_ record: CKRecord) async throws { self.record = record }
}

/// Exercises recovery without a real App Store account, catalog request, or
/// purchase. Its manager does not reconcile production services or defaults.
@MainActor
private struct PurchaseRecoveryUITestFixture: View {
    @StateObject private var purchase: PurchaseManager

    init() {
        let refreshUnavailable = ProcessInfo.processInfo.arguments.contains(
            "-uiTestPurchaseRecoveryUnavailable"
        )
        let client = PurchaseStoreClient(
            synchronize: {
                if refreshUnavailable { throw URLError(.notConnectedToInternet) }
            },
            lifetimeSnapshot: {
                .init(current: [.init(transactionID: "ui-fixture", originalTransactionID: "ui-fixture",
                                     environment: "Xcode", isRevoked: false)], latest: nil)
            }
        )
        _purchase = StateObject(wrappedValue: PurchaseManager(testing: client))
    }

    var body: some View {
        PurchaseOfferView()
            .environmentObject(purchase)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("purchase.recovery-fixture")
    }
}
#endif

#if os(macOS)
struct MacWorkspaceCommandActions {
    let isTrackSidebarVisible: Bool
    let toggleSidebar: () -> Void
    let canExportTrack: Bool
    let exportTrack: () -> Void
    let canSyncICloud: Bool
    let syncButtonTitle: String
    let triggerSync: () -> Void
}

private struct MacWorkspaceCommandsKey: FocusedValueKey {
    typealias Value = MacWorkspaceCommandActions
}

extension FocusedValues {
    var macWorkspaceCommands: MacWorkspaceCommandActions? {
        get { self[MacWorkspaceCommandsKey.self] }
        set { self[MacWorkspaceCommandsKey.self] = newValue }
    }
}

private struct MacSettingsWindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) { view.applyChrome() }

    final class ChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyChrome()
        }

        func applyChrome() {
            guard let window else { return }
            window.styleMask.remove(.miniaturizable)
            window.collectionBehavior.remove([.fullScreenPrimary, .fullScreenAuxiliary])
            window.collectionBehavior.insert(.fullScreenNone)
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        }
    }
}

private struct ShutterMapMacCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.macWorkspaceCommands) private var workspace

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") {
                openWindow(id: ShutterMapWindowID.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .importExport) {
            Button("导出 GPX…") {
                workspace?.exportTrack()
            }
            .keyboardShortcut("e", modifiers: [.shift, .command])
            .disabled(workspace?.canExportTrack != true)
        }
        CommandGroup(replacing: .sidebar) {
            Button(workspace?.isTrackSidebarVisible == false ? "显示边栏" : "隐藏边栏") {
                workspace?.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .disabled(workspace == nil)

            Divider()

            Button(workspace?.syncButtonTitle ?? L10n.text("同步 iCloud")) {
                workspace?.triggerSync()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(workspace?.canSyncICloud != true)
        }
    }
}
#endif
