import Foundation
import OSLog

#if os(iOS)
import UIKit

@MainActor
private final class RemoteNotificationCompletionGate {
    private var didFinish = false
    private let completion: (UIBackgroundFetchResult) -> Void

    init(completion: @escaping (UIBackgroundFetchResult) -> Void) {
        self.completion = completion
    }

    func finish(_ result: UIBackgroundFetchResult) {
        guard !didFinish else { return }
        didFinish = true
        completion(result)
    }
}

@MainActor
private final class LocationLaunchBackgroundGate {
    private let application: UIApplication
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(application: UIApplication) {
        self.application = application
    }

    func begin() {
        identifier = application.beginBackgroundTask { [weak self] in
            Task { @MainActor in
                LocationRecorder.shared.cancelLocationRelaunchPreparation()
                self?.finish()
            }
        }
    }

    func finish() {
        guard identifier != .invalid else { return }
        application.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    private static let startupLogger = Logger(
        subsystem: AppIdentity.namespace,
        category: "Startup"
    )

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.startupLogger.info("AppDelegate didFinishLaunching entered")
        BackgroundScheduler.shared.register()
        Self.startupLogger.info("BackgroundScheduler registered")
        let wasLaunchedForLocationEvent = launchOptions?[.location] != nil
        if wasLaunchedForLocationEvent {
            LocationRecorder.retireUnsupportedRecording(
                wasLaunchedForLocationEvent: true,
                supportsLocationCapture: LocalLocationCapture.isSupported
            )
        }
        // Reconcile verified offline Keychain ownership or an active local
        // trial synchronously first so background location wakes and scene
        // launches with nil launchOptions do not stall behind StoreKit XPC.
        // Full StoreKit reconciliation still runs immediately afterward to
        // verify revocations or trial expiry.
        PurchaseManager.shared.reconcileCachedLaunchAccessIfAvailable()
        Self.startupLogger.info("Cached launch access reconciled")
        let shouldPrepareLocationRelaunch =
            LocationLaunchPreparationPolicy.shouldPrepareForLocationRelaunch(
                wasLaunchedForLocationEvent: wasLaunchedForLocationEvent,
                persistedRecordingEnabled: LocationRecorder.persistedRecordingEnabled
            )
        let needsUnresolvedSceneLocationBuffering = !shouldPrepareLocationRelaunch
            && LocalLocationCapture.isSupported
            && LocationRecorder.persistedRecordingEnabled
            && !PurchaseManager.shared.hasFullAccess
        let needsLocationLaunchGate = shouldPrepareLocationRelaunch
            || (needsUnresolvedSceneLocationBuffering && application.applicationState == .background)
        let locationLaunchGate = needsLocationLaunchGate
            ? LocationLaunchBackgroundGate(application: application)
            : nil
        if shouldPrepareLocationRelaunch {
            // Core Location can deliver the launch callback before StoreKit
            // finishes. Install the delegate and restore the relaunch-capable
            // services synchronously so that first event is not lost.
            LocationRecorder.shared.prepareForLocationRelaunch()
            locationLaunchGate?.begin()
        } else if needsUnresolvedSceneLocationBuffering {
            // Scene-based apps can launch with nil launchOptions while cached
            // entitlement is still unavailable. Install the delegate and buffer
            // an early passive event until StoreKit resolves access.
            LocationRecorder.shared.prepareForPassiveLaunchBufferingIfUnresolved(
                restartsServices: application.applicationState == .background
            )
            locationLaunchGate?.begin()
        }
        // A location event or BGTask can cold-launch the process without ever
        // presenting the SwiftUI scene. Resolve paid access first; the recorder
        // restores persisted services only from that reconciliation callback.
        Task { @MainActor in
            await PurchaseManager.shared.refreshEntitlements()
            locationLaunchGate?.finish()
        }
        application.registerForRemoteNotifications()
        Self.startupLogger.info("AppDelegate didFinishLaunching returning")
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        LocationRecorder.shared.applicationDidEnterBackground()
        BackgroundScheduler.shared.scheduleNext()
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let gate = RemoteNotificationCompletionGate(completion: completionHandler)
        let syncTask = Task { @MainActor in
            let outcome = await CloudSyncService.shared.handleRemoteNotification(
                userInfo: userInfo
            )
            switch outcome {
            case .newData:
                gate.finish(.newData)
            case .ignored, .noData:
                gate.finish(.noData)
            case .failed:
                gate.finish(.failed)
            }
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled else { return }
            syncTask.cancel()
            gate.finish(.failed)
        }
    }
}
#elseif os(macOS)
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.registerForRemoteNotifications()
    }

    func application(
        _ application: NSApplication,
        didReceiveRemoteNotification userInfo: [String: Any]
    ) {
        let payload = Dictionary(
            uniqueKeysWithValues: userInfo.map { (AnyHashable($0.key), $0.value) }
        )
        Task { @MainActor in
            _ = await CloudSyncService.shared.handleRemoteNotification(
                userInfo: payload
            )
        }
    }
}
#endif
