import Foundation

/// Build-configured identifiers that separate open-source Apache-2.0 builds from
/// publisher App Store builds without hardcoding signing identities in source.
enum AppIdentity {
    private static func infoString(_ key: String, fallback: String) -> String {
        if let value = Bundle.main.object(forInfoDictionaryKey: key) as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") {
                return trimmed
            }
        }
        return fallback
    }

    static let namespace: String = infoString(
        "ShutterMapNamespace",
        fallback: "org.shuttermap.ShutterMap"
    )

    static let storageFolderName: String = infoString(
        "ShutterMapStorageFolder",
        fallback: "ShutterMapStore"
    )

    static let videoMetadataPrefix: String = infoString(
        "ShutterMapVideoMetadataPrefix",
        fallback: "org.shuttermap."
    )

    static let iCloudContainerID = "iCloud." + namespace
    static let backgroundRefreshTaskID = namespace + ".refresh"
    static let lowPowerDepartureRegionID = namespace + ".lowPowerDepartureAnchor"
    static let cloudLocationZoneName = namespace + ".locations.v2"
    static let cloudLocationSubscriptionID = namespace + ".location-point-changes.v2"
    static let cloudNetworkQueueLabel = namespace + ".cloud-network"
    static let kvsInitialSyncProbeKey = namespace + ".kvsInitialSyncProbe.v1"
    static let kvsBootstrapCompletedKey = namespace + ".kvsBootstrapFromLocal.v2"
    static let metadataCloudMutationNotificationName = namespace + ".metadata-cloud-mutation"
    static let locationStorageModeDidChangeNotificationName = namespace + ".location-storage-mode-did-change"
    static let missingCloudAccountTokenMarker = namespace + ".missing-cloud-account-token"
    static let photoAdjustmentFormatIdentifier = namespace + ".metadata"
    static let lifetimeProductID = namespace + ".lifetime"
    static let trialStartKey = namespace + ".trialStart"
    static let trialSyncQueueLabel = namespace + ".trial-kvs-sync"
    static let installationUnlockKeychainService = namespace + ".installation-unlock-v1"
}
