import Foundation
import OSLog
#if os(iOS)
import UIKit
#elseif os(macOS)
import Security
#endif

@MainActor
enum LocalLocationCapture {
    static var isSupported: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }
}

enum PhotoOutputMode: String, CaseIterable, Identifiable, Sendable {
    case replace
    case copy

    var id: String { rawValue }
}

protocol ICloudKeyValueStoring: AnyObject {
    func synchronize() -> Bool
    func object(forKey aKey: String) -> Any?
    func string(forKey aKey: String) -> String?
    func longLong(forKey aKey: String) -> Int64
    func bool(forKey aKey: String) -> Bool
    func double(forKey aKey: String) -> Double
    func set(_ aValue: Any?, forKey aKey: String)
}

extension NSUbiquitousKeyValueStore: ICloudKeyValueStoring {}

enum MetadataCloudField: String, CaseIterable, Codable, Sendable {
    case author = "metadataAuthor"
    case email = "metadataEmail"
    case website = "metadataWebsite"
    case copyright = "metadataCopyright"
    case authorEnabled = "metadataAuthorEnabled"
    case emailEnabled = "metadataEmailEnabled"
    case websiteEnabled = "metadataWebsiteEnabled"
    case copyrightEnabled = "metadataCopyrightEnabled"

    static let stringFields: Set<Self> = [
        .author, .email, .website, .copyright
    ]
    static let booleanFields: Set<Self> = [
        .authorEnabled, .emailEnabled, .websiteEnabled, .copyrightEnabled
    ]
}

struct MetadataCloudProfile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumCloudStringBytes = 16_384

    var schemaVersion = currentSchemaVersion
    var stringValues: [String: String] = [:]
    var booleanValues: [String: Bool] = [:]
    var modifiedAt: [String: TimeInterval] = [:]
    var modifiedBy: [String: String] = [:]

    mutating func set(
        _ value: String,
        for field: MetadataCloudField,
        modifiedAt date: Date,
        deviceID: String
    ) {
        stringValues[field.rawValue] = value
        booleanValues.removeValue(forKey: field.rawValue)
        self.modifiedAt[field.rawValue] = date.timeIntervalSince1970
        modifiedBy[field.rawValue] = deviceID
    }

    mutating func set(
        _ value: Bool,
        for field: MetadataCloudField,
        modifiedAt date: Date,
        deviceID: String
    ) {
        booleanValues[field.rawValue] = value
        stringValues.removeValue(forKey: field.rawValue)
        self.modifiedAt[field.rawValue] = date.timeIntervalSince1970
        modifiedBy[field.rawValue] = deviceID
    }

    func contains(_ field: MetadataCloudField) -> Bool {
        modifiedAt[field.rawValue] != nil
    }

    var isEmpty: Bool {
        modifiedAt.isEmpty
    }

    var oversizedStringFields: Set<MetadataCloudField> {
        Set(MetadataCloudField.stringFields.filter {
            (stringValues[$0.rawValue]?.utf8.count ?? 0) > Self.maximumCloudStringBytes
        })
    }

    var isStructurallyValid: Bool {
        isValidLocalSnapshot && oversizedStringFields.isEmpty
    }

    // Local snapshots preserve entered text even when it cannot be uploaded.
    // The CloudKit record encoder and decoder retain the stricter byte limit.
    var isValidLocalSnapshot: Bool {
        guard schemaVersion == Self.currentSchemaVersion else { return false }
        let allowedKeys = Set(MetadataCloudField.allCases.map(\.rawValue))
        let stringKeys = Set(stringValues.keys)
        let booleanKeys = Set(booleanValues.keys)
        let timestampKeys = Set(modifiedAt.keys)
        let deviceKeys = Set(modifiedBy.keys)
        guard stringKeys.isDisjoint(with: booleanKeys),
              stringKeys.union(booleanKeys) == timestampKeys,
              timestampKeys == deviceKeys,
              timestampKeys.isSubset(of: allowedKeys) else { return false }

        for field in MetadataCloudField.allCases where contains(field) {
            let key = field.rawValue
            guard let timestamp = modifiedAt[key], timestamp.isFinite,
                  let deviceID = modifiedBy[key],
                  !deviceID.isEmpty,
                  deviceID.utf8.count <= 256 else { return false }
            if MetadataCloudField.stringFields.contains(field) {
                guard stringValues[key] != nil else { return false }
            } else if booleanValues[key] == nil {
                return false
            }
        }
        return true
    }

    func keeping(_ fields: Set<MetadataCloudField>) -> MetadataCloudProfile {
        var output = MetadataCloudProfile()
        for field in fields {
            let key = field.rawValue
            guard let timestamp = modifiedAt[key] else { continue }
            output.copyValue(
                from: self,
                field: field,
                timestamp: timestamp
            )
        }
        return output
    }

    func isNewer(
        than other: MetadataCloudProfile,
        for field: MetadataCloudField
    ) -> Bool {
        let key = field.rawValue
        guard let timestamp = modifiedAt[key] else { return false }
        guard let otherTimestamp = other.modifiedAt[key] else { return true }
        if timestamp != otherTimestamp { return timestamp > otherTimestamp }
        return (modifiedBy[key] ?? "") > (other.modifiedBy[key] ?? "")
    }

    static func merged(
        remote: MetadataCloudProfile?,
        local: MetadataCloudProfile,
        pendingFields: Set<MetadataCloudField> = []
    ) -> MetadataCloudProfile {
        var output = remote ?? MetadataCloudProfile()
        for field in MetadataCloudField.allCases where local.contains(field) {
            let key = field.rawValue
            let localMustWin = pendingFields.contains(field)
                || local.isNewer(than: output, for: field)
            guard localMustWin, var timestamp = local.modifiedAt[key] else {
                continue
            }
            if pendingFields.contains(field),
               let remoteTimestamp = output.modifiedAt[key],
               timestamp <= remoteTimestamp {
                timestamp = remoteTimestamp.nextUp
            }
            output.copyValue(
                from: local,
                field: field,
                timestamp: timestamp
            )
        }
        output.schemaVersion = currentSchemaVersion
        return output
    }

    private mutating func copyValue(
        from source: MetadataCloudProfile,
        field: MetadataCloudField,
        timestamp: TimeInterval
    ) {
        let key = field.rawValue
        if MetadataCloudField.stringFields.contains(field),
           let value = source.stringValues[key] {
            stringValues[key] = value
            booleanValues.removeValue(forKey: key)
        } else if MetadataCloudField.booleanFields.contains(field),
                  let value = source.booleanValues[key] {
            booleanValues[key] = value
            stringValues.removeValue(forKey: key)
        } else {
            return
        }
        modifiedAt[key] = timestamp
        modifiedBy[key] = source.modifiedBy[key]
    }
}

struct MetadataCloudSyncState: Equatable, Sendable {
    let accountScope: String
    let profile: MetadataCloudProfile
    let pendingFields: Set<MetadataCloudField>
}

private struct MetadataCloudLocalEnvelope: Codable {
    var profile: MetadataCloudProfile
    var pendingFields: Set<MetadataCloudField>
}

enum ICloudCapability {
    #if os(macOS)
    static var hasCloudKitContainerEntitlement: Bool {
        guard let identifiers = entitlement(
            "com.apple.developer.icloud-container-identifiers"
        ) as? [String] else { return false }
        return !identifiers.isEmpty
    }

    static var hasKeyValueStoreEntitlement: Bool {
        guard let identifier = entitlement(
            "com.apple.developer.ubiquity-kvstore-identifier"
        ) as? String else { return false }
        return !identifier.isEmpty
    }

    static var hasCloudDocumentsEntitlement: Bool {
        guard let services = entitlement(
            "com.apple.developer.icloud-services"
        ) as? [String],
        services.contains("CloudDocuments"),
        let identifiers = entitlement(
            "com.apple.developer.ubiquity-container-identifiers"
        ) as? [String] else { return false }
        return !identifiers.isEmpty
    }

    private static func entitlement(_ key: String) -> Any? {
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        return SecTaskCopyValueForEntitlement(task, key as CFString, nil)
    }
    #elseif targetEnvironment(simulator) || (DEBUG && SHUTTERMAP_CLOUD_TESTING)
    // Simulator integration tests inject CloudSyncBackend into the real sync
    // worker. The ordinary preview process does not need a live CKContainer;
    // unsigned simulator builds may raise an Objective-C exception creating it.
    // Re-signed cloud UI-test builds likewise lack this app's iCloud rights.
    static let hasCloudKitContainerEntitlement = false
    static let hasKeyValueStoreEntitlement = false
    static let hasCloudDocumentsEntitlement = false
    #else
    // Physical iOS/iPadOS apps are always signed before installation and the
    // configured entitlements are enforced by the operating system.
    static let hasCloudKitContainerEntitlement = true
    static let hasKeyValueStoreEntitlement = true
    static let hasCloudDocumentsEntitlement = true
    #endif
}

enum GPXUpdateIntervalUnit: String, Sendable {
    case minutes
    case hours

    var secondsMultiplier: Int {
        switch self {
        case .minutes: 60
        case .hours: 3_600
        }
    }
}

enum ContinuousRecordingDurationUnit: String, CaseIterable, Identifiable, Sendable {
    case seconds
    case minutes
    case hours

    var id: String { rawValue }

    static let inputUnits: [Self] = [.minutes, .hours]

    var secondsMultiplier: Int {
        switch self {
        case .seconds: 1
        case .minutes: 60
        case .hours: 3_600
        }
    }

    var label: String {
        switch self {
        case .seconds: L10n.text("秒")
        case .minutes: L10n.text("分钟")
        case .hours: L10n.text("小时")
        }
    }

    func displayLabel(for draft: String, locale: Locale = .current) -> String {
        guard ContinuousRecordingDurationInput.number(from: draft, locale: locale) == 1
        else { return label }
        switch self {
        case .seconds: return L10n.text("秒（单数）")
        case .minutes: return L10n.text("分钟（单数）")
        case .hours: return L10n.text("小时（单数）")
        }
    }
}

/// A window keeps its unit aligned with its own numeric draft. Persist only
/// the initial preference for newly opened dashboards; another window must not
/// reinterpret an in-progress draft by changing its unit underneath it.
struct ContinuousRecordingDurationUnitPreference: Sendable {
    private let defaultsKey: String
    private(set) var unit: ContinuousRecordingDurationUnit

    init(
        defaults: UserDefaults = .standard,
        defaultsKey: String = "continuousRecordingDurationUnit"
    ) {
        self.defaultsKey = defaultsKey
        let saved = defaults.string(forKey: defaultsKey)
            .flatMap(ContinuousRecordingDurationUnit.init(rawValue:)) ?? .hours
        unit = saved == .seconds ? .minutes : saved
    }

    mutating func select(
        _ unit: ContinuousRecordingDurationUnit,
        defaults: UserDefaults = .standard
    ) {
        self.unit = unit
        defaults.set(unit.rawValue, forKey: defaultsKey)
    }
}

enum ContinuousRecordingDurationInput {
    // NumberFormatter uses these positional digits for the hanidec preference;
    // Scanner recognizes the locale's decimal separator, but not these digits.
    private static let hanidecDigits = Dictionary(
        uniqueKeysWithValues: zip(Array("〇一二三四五六七八九"), Array("0123456789"))
    )

    fileprivate static func number(from text: String, locale: Locale) -> Decimal? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if locale.numberingSystem.identifier == "hanidec",
           text.contains(where: { hanidecDigits[$0] != nil }) {
            let separator = locale.decimalSeparator ?? "."
            // Don't treat words, grouping separators, or mixed numeral systems as a number.
            guard text.allSatisfy({ hanidecDigits[$0] != nil || String($0) == separator }) else {
                return nil
            }
            text = String(text.map { hanidecDigits[$0] ?? $0 })
        }
        // Scanner cannot read all decimal digits emitted by NumberFormatter,
        // including the supplementary-plane digits used by Adlam and Chakma.
        text = text.unicodeScalars.map { scalar in
            guard !scalar.isASCII, scalar.properties.generalCategory == .decimalNumber,
                  let digit = Character(String(scalar)).wholeNumberValue else { return String(scalar) }
            return String(digit)
        }.joined()
        let scanner = Scanner(string: text)
        scanner.locale = locale
        scanner.charactersToBeSkipped = nil
        // Decimal parsing alone accepts an unfinished exponent such as "1e+".
        guard let number = scanner.scanDouble(), scanner.isAtEnd, number.isFinite else { return nil }
        return Decimal(string: text, locale: locale)
    }

    static func seconds(
        from text: String,
        unit: ContinuousRecordingDurationUnit,
        locale: Locale = .current,
        minimumSeconds: Int = 1
    ) -> Int? {
        guard let value = number(from: text, locale: locale) else { return nil }
        var seconds = value * Decimal(unit.secondsMultiplier)
        guard seconds.isFinite, seconds >= Decimal(minimumSeconds), seconds <= 86_400 else {
            return nil
        }
        // Round the entered decimal after conversion. Binary multiplication
        // puts 1.025 minutes just below its exact midpoint of 61.5 seconds.
        var wholeSeconds = Decimal()
        NSDecimalRound(&wholeSeconds, &seconds, 0, .plain)
        return NSDecimalNumber(decimal: wholeSeconds).intValue
    }

    static func text(
        for seconds: Int,
        unit: ContinuousRecordingDurationUnit,
        locale: Locale = .current
    ) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 6
        let value = Double(seconds) / Double(unit.secondsMultiplier)
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

enum GPXFileGrouping: String, CaseIterable, Identifiable, Sendable {
    case single
    case monthly
    case weekly
    case daily

    static let defaultValue = GPXFileGrouping.daily

    var id: String { rawValue }

    var label: String {
        switch self {
        case .single: L10n.text("单个文件")
        case .monthly: L10n.text("每月一个")
        case .weekly: L10n.text("每周一个")
        case .daily: L10n.text("每天一个")
        }
    }
}

enum LocationStorageMode: String, CaseIterable, Identifiable, Sendable {
    case localOnly
    case iCloudOnly
    case localAndICloud

    static let defaultsKey = "locationStorageMode"
    static let defaultValue = LocationStorageMode.localAndICloud

    var id: String { rawValue }

    var label: String {
        switch self {
        case .localOnly: L10n.text("仅本机")
        case .iCloudOnly: L10n.text("仅 iCloud")
        case .localAndICloud: L10n.text("本机与 iCloud")
        }
    }

    var usesICloud: Bool {
        self != .localOnly
    }

    var retainsLocalCopy: Bool {
        self != .iCloudOnly
    }
}

enum MetadataTextNormalization {
    /// Trims outer whitespace and collapses internal tabs, carriage returns,
    /// and newlines into single spaces for single-line metadata fields.
    static func singleLine(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.contains(where: {
            $0 == "\t" || CharacterSet.newlines.contains($0)
        }) else {
            return trimmed
        }
        var output = ""
        output.reserveCapacity(trimmed.count)
        var pendingSpace = false
        for scalar in trimmed.unicodeScalars {
            if scalar == "\t" || CharacterSet.newlines.contains(scalar) {
                while output.last == " " { output.removeLast() }
                pendingSpace = true
            } else if pendingSpace, scalar == " " {
                continue
            } else {
                if pendingSpace {
                    output.append(" ")
                    pendingSpace = false
                }
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}

enum CopyrightNotice {
    static func editableText(from value: String) -> String {
        let normalized = MetadataTextNormalization.singleLine(value)
        guard normalized.first == "©" else { return normalized }
        return MetadataTextNormalization.singleLine(
            String(normalized.dropFirst())
        )
    }

    static func prefixed(_ value: String) -> String {
        let editableText = editableText(from: value)
        return editableText.isEmpty ? "" : "© \(editableText)"
    }

    static func standard(year: Int, author: String) -> String {
        let normalizedAuthor = MetadataTextNormalization.singleLine(author)
        return normalizedAuthor.isEmpty
            ? "© \(year)"
            : "© \(year) \(normalizedAuthor)"
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    static let authorPlaceholder = "name"
    static let emailPlaceholder = "mail@name.com"
    static let websitePlaceholder = "https://name.com"

    private enum Key {
        static let gpxUpdateIntervalSeconds = "gpxUpdateIntervalSeconds"
        static let gpxFileGrouping = "gpxFileGrouping"
        static let legacySyncIntervalValue = "syncIntervalValue"
        static let legacySyncIntervalUnit = "syncIntervalUnit"
        static let legacySyncInterval = "syncInterval"
        static let automaticGPXExportEnabled = "automaticGPXExportEnabled"
        static let mapDisplayCorrectionEnabled = "mapDisplayCorrectionEnabled"
        static let preferredPhotoOutputMode = "preferredPhotoOutputMode"
        static let lowPowerStationaryUpdateIntervalSeconds =
            "lowPowerStationaryUpdateIntervalSeconds"
        static let continuousRecordingDurationSeconds =
            "continuousRecordingDurationSeconds"
        static let authorMetadataEnabled = "metadataAuthorEnabled"
        static let emailMetadataEnabled = "metadataEmailEnabled"
        static let websiteMetadataEnabled = "metadataWebsiteEnabled"
        static let copyrightMetadataEnabled = "metadataCopyrightEnabled"
        static let author = "metadataAuthor"
        static let email = "metadataEmail"
        static let website = "metadataWebsite"
        static let copyright = "metadataCopyright"
        static let cameraTimeZone = "cameraTimeZone"
        static let cameraClockOffset = "cameraClockOffset"
        static let maxMatchHours = "maxMatchHours"
        static let cloudAccountToken = "settingsCloudAccountToken"
        static let lastCloudAccountToken = "settingsLastCloudAccountToken"
        static let pendingCloudWrites = "settingsPendingCloudWrites"
        static let pendingCloudAccountToken = "settingsPendingCloudAccountToken"
        static let pendingCloudIdentityFingerprint =
            "settingsPendingCloudIdentityFingerprint"
        static let lastUbiquityIdentityFingerprint =
            "settingsLastUbiquityIdentityFingerprint"
        static let knownCloudAccountTokensByIdentity =
            "settingsKnownCloudAccountTokensByIdentity.v1"
        static let identityBoundaryPending =
            "settingsIdentityBoundaryPending"
        static let identityBoundaryFingerprint =
            "settingsIdentityBoundaryFingerprint"
        static let identityBoundaryRejectedAccountToken =
            "settingsIdentityBoundaryRejectedAccountToken"
        static let identityBoundaryCandidateAccountToken =
            "settingsIdentityBoundaryCandidateAccountToken"
        static let identityBoundaryCandidateFingerprint =
            "settingsIdentityBoundaryCandidateFingerprint"
        static let initialSyncProbe =
            AppIdentity.kvsInitialSyncProbeKey
        static let productKVSBootstrapCompleted =
            AppIdentity.kvsBootstrapCompletedKey
        static let metadataCloudAccountScope =
            "metadataCloudAccountScope.v1"
        static let metadataCloudBoundaryPending =
            "metadataCloudBoundaryPending.v1"
        static let metadataCloudModifiedAt =
            "metadataCloudModifiedAt.v1"
        static let metadataCloudModifiedBy =
            "metadataCloudModifiedBy.v1"
        static let metadataCloudPendingFields =
            "metadataCloudPendingFields.v1"
        static let metadataCloudDeviceID =
            "metadataCloudDeviceID.v1"
        static let metadataCloudResolutionDraftFields =
            "metadataCloudResolutionDraftFields.v1"
        static let metadataCloudUnattributedLegacyBackup =
            "metadataCloudUnattributedLegacyBackup.v1"
        static let metadataCloudUnscopedEditsMustNotBind =
            "metadataCloudUnscopedEditsMustNotBind.v1"
        static let metadataCloudLegacyScopeFrozen =
            "metadataCloudLegacyScopeFrozen.v1"
        static let metadataCloudFrozenLegacyScope =
            "metadataCloudFrozenLegacyScope.v1"
        static let metadataCloudScopedStatePrefix =
            "metadataCloudScopedState.v1."
        static let metadataCloudRetryNotBeforePrefix =
            "metadataCloudRetryNotBefore.v1."
        static let metadataCloudContainerRetryNotBefore =
            "metadataCloudContainerRetryNotBefore.v1"
    }

    private enum CloudIntervalSource {
        case current
        case legacy
        case absent
    }

    private let defaults: UserDefaults
    private let supportsLocationCapture: Bool
    private let cloud: (any ICloudKeyValueStoring)?
    private let notificationCenter: NotificationCenter
    private let ubiquityIdentityFingerprintProvider: () -> Data?
    private let requiresUbiquityIdentityForCloudAccess: Bool
    private let usesPrivateMetadataCloudSync: Bool
    private let now: () -> Date
    private var applyingCloudChange = false
    private var cloudReadyForWrites = false
    private var currentCloudAccountToken: String?
    private var pendingCloudWrites: [String: Any]
    private var pendingCloudAccountToken: String?
    private var pendingCloudIdentityFingerprint: Data?
    private var pendingWritesCreatedInCurrentProcess = false
    private var cloudChangeObserver: NSObjectProtocol?
    private var ubiquityIdentityChangeObserver: NSObjectProtocol?
    private var initialSyncProtectionIsActive = true
    private var initialSyncProbeHasBeenWritten = false
    private var metadataCloudAccountScope: String?
    private var metadataCloudModifiedAt: [String: TimeInterval]
    private var metadataCloudModifiedBy: [String: String]
    private var metadataCloudPendingFields: Set<MetadataCloudField>
    private var metadataCloudResolutionDraftFields: Set<MetadataCloudField>
    private let metadataCloudDeviceID: String

    static let metadataCloudMutationNotification = Notification.Name(
        AppIdentity.metadataCloudMutationNotificationName
    )
    static let locationStorageModeDidChangeNotification = Notification.Name(
        AppIdentity.locationStorageModeDidChangeNotificationName
    )

    private static let missingCloudAccountTokenMarker =
        AppIdentity.missingCloudAccountTokenMarker

    @Published var gpxUpdateIntervalSeconds: Int {
        didSet {
            let clamped = Self.clampedGPXUpdateInterval(gpxUpdateIntervalSeconds)
            if clamped != gpxUpdateIntervalSeconds {
                gpxUpdateIntervalSeconds = clamped
            }
            save(Key.gpxUpdateIntervalSeconds, clamped)
        }
    }
    // Retire in-flight scheduled work even if the user turns this switch
    // off and back on before its next actor turn. No task survives a restart.
    private(set) var automaticGPXActivationGeneration: UInt64 = 0
    @Published var automaticGPXExportEnabled: Bool {
        didSet {
            #if os(iOS)
            if automaticGPXExportEnabled && !supportsLocationCapture {
                automaticGPXExportEnabled = false
            }
            #endif
            if oldValue != automaticGPXExportEnabled {
                automaticGPXActivationGeneration &+= 1
            }
            save(Key.automaticGPXExportEnabled, automaticGPXExportEnabled)
        }
    }
    @Published var mapDisplayCorrectionEnabled: Bool {
        didSet { save(Key.mapDisplayCorrectionEnabled, mapDisplayCorrectionEnabled) }
    }
    // Keep this device's explicit output choice independently of metadata sync.
    @Published var preferredPhotoOutputMode: PhotoOutputMode {
        didSet { defaults.set(preferredPhotoOutputMode.rawValue, forKey: Key.preferredPhotoOutputMode) }
    }
    @Published var gpxFileGrouping: GPXFileGrouping {
        didSet {
            save(Key.gpxFileGrouping, gpxFileGrouping.rawValue)
        }
    }
    @Published var lowPowerStationaryUpdateIntervalSeconds: Int {
        didSet {
            let clamped = Self.clampedGPXUpdateInterval(
                lowPowerStationaryUpdateIntervalSeconds
            )
            if clamped != lowPowerStationaryUpdateIntervalSeconds {
                lowPowerStationaryUpdateIntervalSeconds = clamped
            }
            save(Key.lowPowerStationaryUpdateIntervalSeconds, clamped)
        }
    }
    @Published var continuousRecordingDurationSeconds: Int {
        didSet {
            let clamped = Self.clampedContinuousRecordingDuration(
                continuousRecordingDurationSeconds
            )
            if clamped != continuousRecordingDurationSeconds {
                continuousRecordingDurationSeconds = clamped
            }
            save(Key.continuousRecordingDurationSeconds, clamped)
        }
    }
    @Published var isAuthorMetadataEnabled: Bool { didSet { save(Key.authorMetadataEnabled, isAuthorMetadataEnabled) } }
    @Published var isEmailMetadataEnabled: Bool { didSet { save(Key.emailMetadataEnabled, isEmailMetadataEnabled) } }
    @Published var isWebsiteMetadataEnabled: Bool { didSet { save(Key.websiteMetadataEnabled, isWebsiteMetadataEnabled) } }
    @Published var isCopyrightMetadataEnabled: Bool { didSet { save(Key.copyrightMetadataEnabled, isCopyrightMetadataEnabled) } }
    @Published var author: String { didSet { save(Key.author, author) } }
    @Published var email: String { didSet { save(Key.email, email) } }
    @Published var website: String { didSet { save(Key.website, website) } }
    @Published var copyright: String { didSet { save(Key.copyright, copyright) } }
    @Published var cameraTimeZoneIdentifier: String { didSet { save(Key.cameraTimeZone, cameraTimeZoneIdentifier) } }
    @Published var cameraClockOffsetSeconds: Int { didSet { save(Key.cameraClockOffset, cameraClockOffsetSeconds) } }
    @Published var maxMatchHours: Double { didSet { save(Key.maxMatchHours, maxMatchHours) } }
    @Published var locationStorageMode: LocationStorageMode {
        didSet {
            defaults.set(
                locationStorageMode.rawValue,
                forKey: LocationStorageMode.defaultsKey
            )
            guard oldValue != locationStorageMode else { return }
            notificationCenter.post(
                name: Self.locationStorageModeDidChangeNotification,
                object: self
            )
        }
    }

    var gpxUpdateIntervalHours: Int {
        get { gpxUpdateIntervalSeconds / 3_600 }
        set {
            let safeHours = min(max(newValue, 1), 24)
            gpxUpdateIntervalSeconds = safeHours * 3_600
        }
    }

    var lowPowerStationaryUpdateIntervalHours: Int {
        get { lowPowerStationaryUpdateIntervalSeconds / 3_600 }
        set {
            let safeHours = min(max(newValue, 1), 24)
            lowPowerStationaryUpdateIntervalSeconds = safeHours * 3_600
        }
    }

    var continuousRecordingDurationHours: Int {
        get { continuousRecordingDurationSeconds / 3_600 }
        set {
            let safeHours = min(max(newValue, 1), 24)
            continuousRecordingDurationSeconds = safeHours * 3_600
        }
    }

    var effectiveAuthor: String {
        normalizedMetadataValue(author)
    }

    var effectiveEmail: String {
        normalizedMetadataValue(email)
    }

    var effectiveWebsite: String {
        normalizedMetadataValue(website)
    }

    private static let startupLogger = Logger(
        subsystem: AppIdentity.namespace,
        category: "Startup"
    )

    private convenience init() {
        Self.startupLogger.info("AppSettings singleton init started")
        self.init(
            defaults: .standard,
            cloud: ICloudCapability.hasKeyValueStoreEntitlement
                ? NSUbiquitousKeyValueStore.default
                : nil,
            notificationCenter: .default,
            supportsLocationCapture: LocalLocationCapture.isSupported,
            ubiquityIdentityFingerprintProvider: {
                Self.currentSystemUbiquityIdentityFingerprint()
            },
            requiresUbiquityIdentityForCloudAccess: true,
            usesPrivateMetadataCloudSync: true
        )
        Self.startupLogger.info("AppSettings singleton init completed")
    }

    init(
        defaults: UserDefaults,
        cloud: (any ICloudKeyValueStoring)?,
        notificationCenter: NotificationCenter,
        supportsLocationCapture: Bool = true,
        ubiquityIdentityFingerprint: Data? = nil,
        ubiquityIdentityFingerprintProvider: (() -> Data?)? = nil,
        requiresUbiquityIdentityForCloudAccess: Bool = false,
        usesPrivateMetadataCloudSync: Bool = false,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.supportsLocationCapture = supportsLocationCapture
        self.cloud = cloud
        self.notificationCenter = notificationCenter
        let fixedUbiquityIdentityFingerprint = ubiquityIdentityFingerprint
        self.ubiquityIdentityFingerprintProvider =
            ubiquityIdentityFingerprintProvider
            ?? { fixedUbiquityIdentityFingerprint }
        self.requiresUbiquityIdentityForCloudAccess =
            requiresUbiquityIdentityForCloudAccess
        self.usesPrivateMetadataCloudSync = usesPrivateMetadataCloudSync
        self.now = now
        currentCloudAccountToken = defaults.string(forKey: Key.lastCloudAccountToken)
        if requiresUbiquityIdentityForCloudAccess {
            Self.seedLastConfirmedCloudAccountBindingIfNeeded(in: defaults)
        }
        pendingCloudWrites = defaults.dictionary(forKey: Key.pendingCloudWrites) ?? [:]
        // Location capture switches are device choices. Older builds could
        // leave the scheduled-location switch in the durable KVS queue, so
        // remove it before any account binding or resend can occur.
        pendingCloudWrites = pendingCloudWrites.filter {
            !Self.deviceLocalSettingKeys.contains($0.key)
        }
        pendingCloudAccountToken = defaults.string(forKey: Key.pendingCloudAccountToken)
        pendingCloudIdentityFingerprint = defaults.data(
            forKey: Key.pendingCloudIdentityFingerprint
        )
        if usesPrivateMetadataCloudSync {
            pendingCloudWrites = pendingCloudWrites.filter {
                MetadataCloudField(rawValue: $0.key) == nil
            }
        }
        if pendingCloudWrites.isEmpty {
            pendingCloudAccountToken = nil
            pendingCloudIdentityFingerprint = nil
            defaults.removeObject(forKey: Key.pendingCloudWrites)
            defaults.removeObject(forKey: Key.pendingCloudAccountToken)
            defaults.removeObject(forKey: Key.pendingCloudIdentityFingerprint)
        } else {
            // Persist the filtered queue so a retired device-local key cannot
            // reappear on a later launch.
            defaults.set(pendingCloudWrites, forKey: Key.pendingCloudWrites)
        }
        metadataCloudAccountScope = defaults.string(
            forKey: Key.metadataCloudAccountScope
        )
        metadataCloudModifiedAt = Self.metadataTimestamps(
            from: defaults.dictionary(forKey: Key.metadataCloudModifiedAt)
        )
        metadataCloudModifiedBy = Self.metadataDeviceIDs(
            from: defaults.dictionary(forKey: Key.metadataCloudModifiedBy)
        )
        metadataCloudPendingFields = Set(
            (defaults.array(forKey: Key.metadataCloudPendingFields) as? [String] ?? [])
                .compactMap(MetadataCloudField.init(rawValue:))
        )
        metadataCloudResolutionDraftFields = Set(
            (defaults.array(
                forKey: Key.metadataCloudResolutionDraftFields
            ) as? [String] ?? []).compactMap(
                MetadataCloudField.init(rawValue:)
            )
        )
        if let savedDeviceID = defaults.string(forKey: Key.metadataCloudDeviceID),
           !savedDeviceID.isEmpty {
            metadataCloudDeviceID = savedDeviceID
        } else {
            let newDeviceID = UUID().uuidString
            metadataCloudDeviceID = newDeviceID
            defaults.set(newDeviceID, forKey: Key.metadataCloudDeviceID)
        }

        let savedGPXInterval = defaults.object(forKey: Key.gpxUpdateIntervalSeconds) as? NSNumber
        let savedGPXFileGrouping = defaults.string(forKey: Key.gpxFileGrouping)
            .flatMap(GPXFileGrouping.init(rawValue:))
        let savedLowPowerStationaryInterval = defaults.object(
            forKey: Key.lowPowerStationaryUpdateIntervalSeconds
        ) as? NSNumber
        let savedContinuousRecordingDuration = defaults.object(
            forKey: Key.continuousRecordingDurationSeconds
        ) as? NSNumber
        let savedIntervalValue = defaults.object(forKey: Key.legacySyncIntervalValue) as? NSNumber
        let savedIntervalUnit = defaults.string(forKey: Key.legacySyncIntervalUnit)
        let legacyIntervalSeconds = defaults.object(forKey: Key.legacySyncInterval) as? NSNumber
        let savedAuthor = defaults.object(forKey: Key.author) as? String
        let savedEmail = defaults.object(forKey: Key.email) as? String
        let savedWebsite = defaults.object(forKey: Key.website) as? String
        let savedLocationStorageMode = defaults.string(
            forKey: LocationStorageMode.defaultsKey
        ).flatMap(LocationStorageMode.init(rawValue:))
        let hadUnattributedManagedLocalValues = cloud != nil
            && defaults.data(forKey: Key.lastUbiquityIdentityFingerprint) == nil
            && defaults.string(forKey: Key.lastCloudAccountToken) == nil
            && defaults.data(forKey: Key.pendingCloudIdentityFingerprint) == nil
            && Self.managedCloudKeys.contains {
                defaults.object(forKey: $0) != nil
            }

        // A pre-fingerprint installation can contain settings from an Apple
        // account that is no longer signed in. Preserve the local values, but
        // permanently disable automatic whole-snapshot bootstrap for this
        // ambiguous legacy state. New edits are identity-tagged individually.
        if hadUnattributedManagedLocalValues {
            defaults.set(true, forKey: Key.productKVSBootstrapCompleted)
        }

        defaults.register(defaults: [
            // Location access must start from an explicit user choice. A new
            // installation therefore leaves timed capture off until the user
            // enables it from the Location screen.
            Key.automaticGPXExportEnabled: false,
            Key.mapDisplayCorrectionEnabled: true,
            Key.gpxFileGrouping: GPXFileGrouping.defaultValue.rawValue,
            Key.authorMetadataEnabled: false,
            Key.emailMetadataEnabled: false,
            Key.websiteMetadataEnabled: false,
            Key.copyrightMetadataEnabled: false,
            Key.author: "",
            Key.email: "",
            Key.website: "",
            Key.cameraTimeZone: TimeZone.current.identifier,
            Key.cameraClockOffset: 0,
            Key.maxMatchHours: 4.0,
            LocationStorageMode.defaultsKey: LocationStorageMode.defaultValue.rawValue
        ])

        let resolvedGPXUpdateInterval: Int
        if let savedGPXInterval {
            resolvedGPXUpdateInterval = Self.clampedGPXUpdateInterval(
                savedGPXInterval.intValue
            )
        } else if let savedIntervalValue,
           let savedIntervalUnit,
           let unit = GPXUpdateIntervalUnit(rawValue: savedIntervalUnit) {
            resolvedGPXUpdateInterval = Self.migratedLegacyInterval(
                value: savedIntervalValue.intValue,
                unit: unit
            )
        } else if let legacyIntervalSeconds {
            resolvedGPXUpdateInterval = Self.migratedLegacyInterval(
                seconds: legacyIntervalSeconds.intValue
            )
        } else {
            resolvedGPXUpdateInterval = 3_600
        }
        gpxUpdateIntervalSeconds = resolvedGPXUpdateInterval
        #if os(iOS)
        if !supportsLocationCapture && defaults.bool(forKey: Key.automaticGPXExportEnabled) {
            defaults.set(false, forKey: Key.automaticGPXExportEnabled)
        }
        #endif
        automaticGPXExportEnabled = defaults.bool(forKey: Key.automaticGPXExportEnabled)
        mapDisplayCorrectionEnabled = defaults.bool(forKey: Key.mapDisplayCorrectionEnabled)
        preferredPhotoOutputMode = defaults.string(forKey: Key.preferredPhotoOutputMode)
            .flatMap(PhotoOutputMode.init(rawValue:)) ?? .replace
        gpxFileGrouping = savedGPXFileGrouping ?? .defaultValue
        lowPowerStationaryUpdateIntervalSeconds = Self.clampedGPXUpdateInterval(
            savedLowPowerStationaryInterval?.intValue
                ?? resolvedGPXUpdateInterval
        )
        continuousRecordingDurationSeconds =
            Self.clampedContinuousRecordingDuration(
                savedContinuousRecordingDuration?.intValue ?? 3_600
            )
        isAuthorMetadataEnabled = defaults.bool(forKey: Key.authorMetadataEnabled)
        isEmailMetadataEnabled = defaults.bool(forKey: Key.emailMetadataEnabled)
        isWebsiteMetadataEnabled = defaults.bool(forKey: Key.websiteMetadataEnabled)
        isCopyrightMetadataEnabled = defaults.bool(forKey: Key.copyrightMetadataEnabled)
        // Placeholders are display-only. Every stored value is user data,
        // even when it happens to match text used by an older app version.
        author = savedAuthor ?? ""
        email = savedEmail ?? ""
        website = savedWebsite ?? ""
        copyright = defaults.string(forKey: Key.copyright) ?? ""
        cameraTimeZoneIdentifier = defaults.string(forKey: Key.cameraTimeZone) ?? TimeZone.current.identifier
        cameraClockOffsetSeconds = min(
            max(defaults.integer(forKey: Key.cameraClockOffset), -43_200),
            43_200
        )
        maxMatchHours = min(max(defaults.double(forKey: Key.maxMatchHours), 0.5), 12)
        locationStorageMode = savedLocationStorageMode ?? .defaultValue

        // Persist the one-time semantic migration locally. The former iCloud
        // sync interval now controls only automatic GPX updates.
        defaults.set(gpxUpdateIntervalSeconds, forKey: Key.gpxUpdateIntervalSeconds)
        defaults.set(gpxFileGrouping.rawValue, forKey: Key.gpxFileGrouping)
        defaults.set(
            lowPowerStationaryUpdateIntervalSeconds,
            forKey: Key.lowPowerStationaryUpdateIntervalSeconds
        )
        defaults.set(
            continuousRecordingDurationSeconds,
            forKey: Key.continuousRecordingDurationSeconds
        )
        defaults.set(author, forKey: Key.author)
        defaults.set(email, forKey: Key.email)
        defaults.set(website, forKey: Key.website)
        defaults.set(copyright, forKey: Key.copyright)
        defaults.set(
            locationStorageMode.rawValue,
            forKey: LocationStorageMode.defaultsKey
        )

        // Older builds could leave a token-scoped queue without recording
        // the OS-level iCloud identity. Keep the values already saved in
        // UserDefaults, but quarantine that unprovable queue so it can never
        // be replayed into a different Apple account. New edits are tagged
        // with the current identity below.
        if !pendingCloudWrites.isEmpty,
           defaults.data(forKey: Key.lastUbiquityIdentityFingerprint) == nil,
           pendingCloudIdentityFingerprint == nil,
           self.ubiquityIdentityFingerprintProvider() != nil {
            discardPendingCloudWrites()
        }

        // NSUbiquityIdentityDidChange is not replayed if the Apple account was
        // switched while the app was not running. Detect that boundary before
        // consulting the KVS cache; it can still contain account A briefly
        // even though FileManager already reports account B.
        _ = beginSystemIdentityBoundaryIfNeeded()

        if let cloud {
            cloudChangeObserver = notificationCenter.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: cloud as AnyObject,
                queue: .main
            ) { [weak self] notification in
                let reason = (notification.userInfo?[
                    NSUbiquitousKeyValueStoreChangeReasonKey
                ] as? NSNumber)?.intValue
                let changedKeys = Set(
                    notification.userInfo?[
                        NSUbiquitousKeyValueStoreChangedKeysKey
                    ] as? [String] ?? []
                )
                MainActor.assumeIsolated {
                    self?.handleCloudValuesChanged(
                        reason: reason,
                        changedKeys: changedKeys
                    )
                }
            }
            ubiquityIdentityChangeObserver = notificationCenter.addObserver(
                forName: NSNotification.Name.NSUbiquityIdentityDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSystemUbiquityIdentityChanged()
                }
            }
            if cloudIdentityIsAvailable {
                let initialStoreIsReady = cloud.synchronize()
                if identityBoundaryIsPending,
                   defaults.data(forKey: Key.identityBoundaryFingerprint) == nil {
                    refreshICloudSettingsIfNeeded()
                } else if initialStoreIsReady {
                    handleConfirmedInitialCloudSnapshot()
                } else {
                    requestInitialSyncNotification(from: cloud)
                }
            }
        }

    }

    private func save(_ key: String, _ value: Any) {
        defaults.set(value, forKey: key)
        // Recording and map-display choices belong to this device. Never
        // queue, upload, download or rebind these switches through iCloud.
        guard !Self.deviceLocalSettingKeys.contains(key) else { return }
        if usesPrivateMetadataCloudSync,
           let metadataField = MetadataCloudField(rawValue: key) {
            guard !applyingCloudChange else { return }
            markPrivateMetadataChanged(metadataField)
            notificationCenter.post(
                name: Self.metadataCloudMutationNotification,
                object: self
            )
            return
        }
        guard !applyingCloudChange, let cloud else { return }

        // FileManager's identity can change before its notification is
        // delivered. Detect that boundary synchronously before this edit can
        // touch a stale KVS cache. The reset preserves the value whose didSet
        // brought us here; it is queued below with the new identity.
        _ = beginSystemIdentityBoundaryIfNeeded(
            preservingManagedKey: key
        )

        if requiresUbiquityIdentityForCloudAccess,
           ubiquityIdentityFingerprintProvider() == nil {
            // A setting entered while signed out is valid local data, but it
            // has no Apple-account provenance. Prevent a later whole-snapshot
            // bootstrap from forwarding it into whichever account signs in
            // next. A subsequent edit made while signed in still syncs.
            defaults.set(true, forKey: Key.productKVSBootstrapCompleted)
        }

        // An initial iCloud download can still arrive shortly after
        // synchronize() succeeds. Keep edits made during that window in the
        // durable queue so the incoming snapshot cannot replace text that the
        // person has just entered. Offline writes use the same queue.
        if initialSyncProtectionIsActive || !cloudReadyForWrites {
            let queueWasEmpty = pendingCloudWrites.isEmpty
            pendingCloudWrites[key] = value
            if queueWasEmpty {
                pendingCloudAccountToken = currentCloudAccountToken
                pendingCloudIdentityFingerprint =
                    ubiquityIdentityFingerprintProvider()
                pendingWritesCreatedInCurrentProcess = true
            }
            persistPendingCloudWrites()
        }

        if cloudIdentityIsAvailable,
           cloudReadyForWrites || canWriteUnconfirmedEditToCurrentIdentity {
            cloud.set(value, forKey: key)
        }
    }

    @discardableResult
    private func applyCloudValues(
        resetAllMissingKeys: Bool = false,
        resetMissingKeys: Set<String> = [],
        preservingKeys: Set<String> = [],
        applyingKeys: Set<String>? = nil
    ) -> CloudIntervalSource {
        guard let cloud else { return .absent }
        applyingCloudChange = true
        defer { applyingCloudChange = false }

        func shouldReset(_ key: String) -> Bool {
            resetAllMissingKeys || resetMissingKeys.contains(key)
        }

        func shouldApply(_ key: String) -> Bool {
            if usesPrivateMetadataCloudSync,
               MetadataCloudField(rawValue: key) != nil {
                return false
            }
            return applyingKeys?.contains(key) ?? true
        }

        let appliesAnIntervalKey = applyingKeys.map { keys in
            keys.contains(Key.gpxUpdateIntervalSeconds)
                || keys.contains(Key.legacySyncIntervalValue)
                || keys.contains(Key.legacySyncIntervalUnit)
                || keys.contains(Key.legacySyncInterval)
        } ?? true

        let intervalSource: CloudIntervalSource
        if !appliesAnIntervalKey
            || preservingKeys.contains(Key.gpxUpdateIntervalSeconds) {
            intervalSource = .current
        } else if cloud.object(forKey: Key.gpxUpdateIntervalSeconds) != nil {
            gpxUpdateIntervalSeconds = Self.clampedGPXUpdateInterval(
                Int(cloud.longLong(forKey: Key.gpxUpdateIntervalSeconds))
            )
            intervalSource = .current
        } else if cloud.object(forKey: Key.legacySyncIntervalValue) != nil,
                  let rawUnit = cloud.string(forKey: Key.legacySyncIntervalUnit),
                  let unit = GPXUpdateIntervalUnit(rawValue: rawUnit) {
            gpxUpdateIntervalSeconds = Self.migratedLegacyInterval(
                value: Int(cloud.longLong(forKey: Key.legacySyncIntervalValue)),
                unit: unit
            )
            intervalSource = .legacy
        } else if cloud.object(forKey: Key.legacySyncInterval) != nil {
            gpxUpdateIntervalSeconds = Self.migratedLegacyInterval(
                seconds: Int(cloud.longLong(forKey: Key.legacySyncInterval))
            )
            intervalSource = .legacy
        } else {
            if shouldReset(Key.gpxUpdateIntervalSeconds) {
                gpxUpdateIntervalSeconds = 3_600
            }
            intervalSource = .absent
        }
        if shouldApply(Key.gpxFileGrouping),
           !preservingKeys.contains(Key.gpxFileGrouping) {
            if let rawGrouping = cloud.string(forKey: Key.gpxFileGrouping),
               let grouping = GPXFileGrouping(rawValue: rawGrouping) {
                gpxFileGrouping = grouping
            } else if shouldReset(Key.gpxFileGrouping) {
                gpxFileGrouping = .defaultValue
            }
        }
        if shouldApply(Key.lowPowerStationaryUpdateIntervalSeconds),
           !preservingKeys.contains(
               Key.lowPowerStationaryUpdateIntervalSeconds
           ) {
            if cloud.object(
                forKey: Key.lowPowerStationaryUpdateIntervalSeconds
            ) != nil {
                lowPowerStationaryUpdateIntervalSeconds =
                    Self.clampedGPXUpdateInterval(
                        Int(cloud.longLong(
                            forKey: Key.lowPowerStationaryUpdateIntervalSeconds
                        ))
                    )
            } else if shouldReset(
                Key.lowPowerStationaryUpdateIntervalSeconds
            ) {
                lowPowerStationaryUpdateIntervalSeconds = 3_600
            }
        }
        if shouldApply(Key.continuousRecordingDurationSeconds),
           !preservingKeys.contains(Key.continuousRecordingDurationSeconds) {
            if cloud.object(
                forKey: Key.continuousRecordingDurationSeconds
            ) != nil {
                continuousRecordingDurationSeconds =
                    Self.clampedContinuousRecordingDuration(
                        Int(cloud.longLong(
                            forKey: Key.continuousRecordingDurationSeconds
                        ))
                    )
            } else if shouldReset(
                Key.continuousRecordingDurationSeconds
            ) {
                continuousRecordingDurationSeconds = 3_600
            }
        }
        if shouldApply(Key.authorMetadataEnabled),
           !preservingKeys.contains(Key.authorMetadataEnabled) {
            if cloud.object(forKey: Key.authorMetadataEnabled) != nil {
                isAuthorMetadataEnabled = cloud.bool(forKey: Key.authorMetadataEnabled)
            } else if shouldReset(Key.authorMetadataEnabled) {
                isAuthorMetadataEnabled = false
            }
        }
        if shouldApply(Key.emailMetadataEnabled),
           !preservingKeys.contains(Key.emailMetadataEnabled) {
            if cloud.object(forKey: Key.emailMetadataEnabled) != nil {
                isEmailMetadataEnabled = cloud.bool(forKey: Key.emailMetadataEnabled)
            } else if shouldReset(Key.emailMetadataEnabled) {
                isEmailMetadataEnabled = false
            }
        }
        if shouldApply(Key.websiteMetadataEnabled),
           !preservingKeys.contains(Key.websiteMetadataEnabled) {
            if cloud.object(forKey: Key.websiteMetadataEnabled) != nil {
                isWebsiteMetadataEnabled = cloud.bool(forKey: Key.websiteMetadataEnabled)
            } else if shouldReset(Key.websiteMetadataEnabled) {
                isWebsiteMetadataEnabled = false
            }
        }
        if shouldApply(Key.copyrightMetadataEnabled),
           !preservingKeys.contains(Key.copyrightMetadataEnabled) {
            if cloud.object(forKey: Key.copyrightMetadataEnabled) != nil {
                isCopyrightMetadataEnabled = cloud.bool(forKey: Key.copyrightMetadataEnabled)
            } else if shouldReset(Key.copyrightMetadataEnabled) {
                isCopyrightMetadataEnabled = false
            }
        }
        if shouldApply(Key.author),
           !preservingKeys.contains(Key.author) {
            if let cloudAuthor = cloud.string(forKey: Key.author) {
                author = cloudAuthor
            } else if shouldReset(Key.author) {
                author = ""
            }
        }
        if shouldApply(Key.email),
           !preservingKeys.contains(Key.email) {
            if let cloudEmail = cloud.string(forKey: Key.email) {
                email = cloudEmail
            } else if shouldReset(Key.email) {
                email = ""
            }
        }
        if shouldApply(Key.website),
           !preservingKeys.contains(Key.website) {
            if let cloudWebsite = cloud.string(forKey: Key.website) {
                website = cloudWebsite
            } else if shouldReset(Key.website) {
                website = ""
            }
        }
        if shouldApply(Key.copyright),
           !preservingKeys.contains(Key.copyright) {
            if let cloudCopyright = cloud.string(forKey: Key.copyright) {
                copyright = cloudCopyright
            } else if shouldReset(Key.copyright) {
                copyright = ""
            }
        }
        if shouldApply(Key.cameraTimeZone),
           !preservingKeys.contains(Key.cameraTimeZone) {
            if let cloudTimeZone = cloud.string(forKey: Key.cameraTimeZone) {
                cameraTimeZoneIdentifier = cloudTimeZone
            } else if shouldReset(Key.cameraTimeZone) {
                cameraTimeZoneIdentifier = TimeZone.current.identifier
            }
        }
        if shouldApply(Key.cameraClockOffset),
           !preservingKeys.contains(Key.cameraClockOffset) {
            if cloud.object(forKey: Key.cameraClockOffset) != nil {
                cameraClockOffsetSeconds = min(
                    max(Int(cloud.longLong(forKey: Key.cameraClockOffset)), -43_200),
                    43_200
                )
            } else if shouldReset(Key.cameraClockOffset) {
                cameraClockOffsetSeconds = 0
            }
        }
        if shouldApply(Key.maxMatchHours),
           !preservingKeys.contains(Key.maxMatchHours) {
            if cloud.object(forKey: Key.maxMatchHours) != nil {
                maxMatchHours = min(max(cloud.double(forKey: Key.maxMatchHours), 0.5), 12)
            } else if shouldReset(Key.maxMatchHours) {
                maxMatchHours = 4
            }
        }
        return intervalSource
    }

    private var identityBoundaryIsPending: Bool {
        defaults.bool(forKey: Key.identityBoundaryPending)
    }

    private var cloudIdentityIsAvailable: Bool {
        !requiresUbiquityIdentityForCloudAccess
            || ubiquityIdentityFingerprintProvider() != nil
    }

    private var identityBoundaryMatchesCurrentIdentity: Bool {
        guard identityBoundaryIsPending,
              let boundaryFingerprint = defaults.data(
                forKey: Key.identityBoundaryFingerprint
              ),
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider() else {
            return false
        }
        return boundaryFingerprint == currentFingerprint
    }

    private var identityBoundaryHasRequiredSystemIdentityProof: Bool {
        !requiresUbiquityIdentityForCloudAccess
            || identityBoundaryMatchesCurrentIdentity
    }

    private static func identityBindingKey(for fingerprint: Data) -> String {
        fingerprint.base64EncodedString()
    }

    private static func knownCloudAccountBindings(
        in defaults: UserDefaults
    ) -> [String: [String]] {
        (defaults.dictionary(forKey: Key.knownCloudAccountTokensByIdentity) ?? [:])
            .reduce(into: [:]) { bindings, entry in
                let tokens = (entry.value as? [String] ?? []).filter {
                    !$0.isEmpty
                }
                if !tokens.isEmpty {
                    bindings[entry.key] = tokens
                }
            }
    }

    private static func seedLastConfirmedCloudAccountBindingIfNeeded(
        in defaults: UserDefaults
    ) {
        guard let fingerprint = defaults.data(
            forKey: Key.lastUbiquityIdentityFingerprint
        ),
        let accountToken = defaults.string(forKey: Key.lastCloudAccountToken),
        !accountToken.isEmpty else {
            return
        }
        rememberConfirmedCloudAccountBinding(
            fingerprint: fingerprint,
            accountToken: accountToken,
            in: defaults
        )
    }

    private static func rememberConfirmedCloudAccountBinding(
        fingerprint: Data,
        accountToken: String,
        in defaults: UserDefaults
    ) {
        guard !accountToken.isEmpty else { return }
        let key = identityBindingKey(for: fingerprint)
        var bindings = knownCloudAccountBindings(in: defaults)
        var tokens = bindings[key] ?? []
        if !tokens.contains(accountToken) {
            tokens.append(accountToken)
        }
        // The app token should normally be stable. Retaining a small history
        // also tolerates the legitimate first-launch convergence race between
        // two devices without turning this local proof store into unbounded
        // state.
        bindings[key] = Array(tokens.suffix(4))
        defaults.set(bindings, forKey: Key.knownCloudAccountTokensByIdentity)
    }

    private var identityBoundarySnapshotMatchesKnownAccount: Bool {
        guard identityBoundaryIsPending,
              requiresUbiquityIdentityForCloudAccess else {
            return true
        }
        guard let fingerprint = ubiquityIdentityFingerprintProvider(),
              let accountToken = cloud?.string(forKey: Key.cloudAccountToken),
              !accountToken.isEmpty else {
            return false
        }
        let key = Self.identityBindingKey(for: fingerprint)
        return Self.knownCloudAccountBindings(in: defaults)[key]?
            .contains(accountToken) == true
    }

    private var canWriteUnconfirmedEditToCurrentIdentity: Bool {
        guard let currentFingerprint =
                ubiquityIdentityFingerprintProvider() else {
            return false
        }
        if identityBoundaryIsPending {
            // FileManager can expose the new identity before the KVS cache has
            // left the old account. Keep edits local and identity-tagged until
            // the boundary snapshot is confirmed; writing here could otherwise
            // send a new-account email or author into the previous account.
            return false
        }
        if let lastFingerprint = defaults.data(
            forKey: Key.lastUbiquityIdentityFingerprint
        ) {
            return lastFingerprint == currentFingerprint
        }
        // A first install or one-time upgrade has no previous OS identity to
        // leak from. Only edits made now are tagged and written; existing
        // local values are never bootstrapped from this unconfirmed state.
        return true
    }

    private var canReplayIdentityBoundPendingWrites: Bool {
        guard canWriteUnconfirmedEditToCurrentIdentity,
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider() else {
            return false
        }
        return pendingCloudIdentityFingerprint == currentFingerprint
    }

    private func isLateAccountChangeForCurrentIdentity() -> Bool {
        guard !identityBoundaryIsPending,
              let cloud,
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider(),
              currentFingerprint == defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
              ),
              let currentCloudAccountToken,
              let cachedToken = cloud.string(forKey: Key.cloudAccountToken),
              !cachedToken.isEmpty else {
            return false
        }
        return cachedToken == currentCloudAccountToken
    }

    private var cloudTokenChangedBeforeSystemIdentity: Bool {
        guard let cloud,
              let cachedToken = cloud.string(forKey: Key.cloudAccountToken),
              !cachedToken.isEmpty,
              let knownToken = currentCloudAccountToken
                ?? defaults.string(forKey: Key.lastCloudAccountToken),
              cachedToken != knownToken,
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider(),
              let lastFingerprint = defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
              ) else {
            return false
        }
        return currentFingerprint == lastFingerprint
    }

    private var accountChangeArrivedBeforeSystemIdentity: Bool {
        guard let currentFingerprint =
                ubiquityIdentityFingerprintProvider(),
              let lastFingerprint = defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
              ) else {
            return false
        }
        return currentFingerprint == lastFingerprint
    }

    private var isWaitingForSystemIdentityAfterCloudTokenChange: Bool {
        identityBoundaryIsPending
            && defaults.data(forKey: Key.identityBoundaryFingerprint) == nil
    }

    private var returnedToLastConfirmedIdentityDuringBoundary: Bool {
        guard identityBoundaryIsPending,
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider(),
              let lastFingerprint = defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
              ) else {
            return false
        }
        let boundaryFingerprint = defaults.data(
            forKey: Key.identityBoundaryFingerprint
        )
        let candidateFingerprint = defaults.data(
            forKey: Key.identityBoundaryCandidateFingerprint
        )
        return currentFingerprint == lastFingerprint
            && (boundaryFingerprint != currentFingerprint
                || candidateFingerprint != currentFingerprint)
    }

    private var canRestoreLastConfirmedIdentityDuringBoundary: Bool {
        guard returnedToLastConfirmedIdentityDuringBoundary,
              let cloud,
              let rejectedToken = defaults.string(
                forKey: Key.identityBoundaryRejectedAccountToken
              ),
              let cachedToken = cloud.string(forKey: Key.cloudAccountToken),
              !cachedToken.isEmpty else {
            return false
        }
        return cachedToken == rejectedToken
    }

    private func restoreBoundaryForLastConfirmedIdentity() {
        guard let currentFingerprint =
                ubiquityIdentityFingerprintProvider() else { return }
        // The person returned to the previously confirmed Apple account before
        // the intervening boundary finished. The token rejected for account B
        // is the valid token for this restored account A, so it must no longer
        // block the synchronized A snapshot.
        defaults.set(currentFingerprint, forKey: Key.identityBoundaryFingerprint)
        defaults.removeObject(
            forKey: Key.identityBoundaryRejectedAccountToken
        )
        initialSyncProbeHasBeenWritten = false
        cloudReadyForWrites = false
    }

    private func waitForSystemIdentityAfterCloudTokenChange() {
        if !identityBoundaryIsPending {
            // KVS can report account B before FileManager updates its
            // ubiquity identity token. An unbound boundary prevents the old A
            // fingerprint and pending queue from being attached to B.
            beginIdentityBoundary(to: nil)
        }
        cloudReadyForWrites = false
        rememberBoundaryCandidateAccountToken()
        if let cloud {
            requestInitialSyncNotification(from: cloud)
        }
    }

    private var currentCloudAccountTokenMarker: String {
        guard let token = cloud?.string(forKey: Key.cloudAccountToken),
              !token.isEmpty else {
            return Self.missingCloudAccountTokenMarker
        }
        return token
    }

    private func rememberBoundaryCandidateAccountToken() {
        defaults.set(
            currentCloudAccountTokenMarker,
            forKey: Key.identityBoundaryCandidateAccountToken
        )
        if defaults.data(forKey: Key.identityBoundaryCandidateFingerprint) == nil,
           let currentFingerprint = ubiquityIdentityFingerprintProvider() {
            defaults.set(
                currentFingerprint,
                forKey: Key.identityBoundaryCandidateFingerprint
            )
        }
    }

    private func deferBoundaryAccountChangeUntilIdentitySettles() {
        // A second KVS account signal can precede FileManager's identity
        // update. Make the boundary unbound and keep current-identity edits in
        // their tagged queue; they are discarded if the next OS identity is a
        // different account. No managed cloud value is consumed in this state.
        cloudReadyForWrites = false
        defaults.removeObject(forKey: Key.identityBoundaryFingerprint)
        defaults.removeObject(forKey: Key.identityBoundaryCandidateFingerprint)
        rememberBoundaryCandidateAccountToken()
        initialSyncProbeHasBeenWritten = false
        if let cloud {
            requestInitialSyncNotification(from: cloud)
        }
    }

    private func bindUnboundBoundaryToSettledSystemIdentity() -> Bool {
        guard identityBoundaryIsPending,
              defaults.data(forKey: Key.identityBoundaryFingerprint) == nil,
              let currentFingerprint =
                ubiquityIdentityFingerprintProvider(),
              currentFingerprint != defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
              ),
              defaults.string(
                forKey: Key.identityBoundaryCandidateAccountToken
              ) == currentCloudAccountTokenMarker,
              let candidateFingerprint = defaults.data(
                forKey: Key.identityBoundaryCandidateFingerprint
              ),
              candidateFingerprint != currentFingerprint else {
            return false
        }

        if !pendingCloudWrites.isEmpty,
           pendingCloudIdentityFingerprint != currentFingerprint {
            discardPendingCloudWrites()
            resetManagedSettingsForIdentityBoundary()
        }
        defaults.set(currentFingerprint, forKey: Key.identityBoundaryFingerprint)
        defaults.removeObject(forKey: Key.identityBoundaryCandidateAccountToken)
        defaults.removeObject(forKey: Key.identityBoundaryCandidateFingerprint)
        initialSyncProbeHasBeenWritten = false
        return true
    }

    func refreshICloudSettingsIfNeeded() {
        guard let cloud else {
            cloudReadyForWrites = false
            return
        }
        _ = beginSystemIdentityBoundaryIfNeeded()
        guard cloudIdentityIsAvailable else {
            cloudReadyForWrites = false
            return
        }
        if identityBoundaryIsPending,
           defaults.data(forKey: Key.identityBoundaryFingerprint) == nil,
           !bindUnboundBoundaryToSettledSystemIdentity() {
            requestInitialSyncNotification(from: cloud)
            return
        }
        if cloud.synchronize() {
            handleConfirmedInitialCloudSnapshot()
        } else {
            requestInitialSyncNotification(from: cloud)
        }
    }

    @discardableResult
    private func beginSystemIdentityBoundaryIfNeeded(
        preservingManagedKey: String? = nil
    ) -> Bool {
        guard let currentFingerprint =
                ubiquityIdentityFingerprintProvider() else {
            return false
        }

        let preservingKeys = preservingManagedKey.map { Set([$0]) } ?? []
        // A pending boundary may represent KVS changing before FileManager.
        // Let the existing notification/candidate state machine settle it;
        // restarting here could misattribute a three-account A→B→C race.
        guard !identityBoundaryIsPending else { return false }

        let lastKnownIdentityFingerprint = defaults.data(
            forKey: Key.lastUbiquityIdentityFingerprint
        ) ?? pendingCloudIdentityFingerprint
        guard let lastKnownIdentityFingerprint,
              currentFingerprint != lastKnownIdentityFingerprint else {
            return false
        }
        beginIdentityBoundary(
            to: currentFingerprint,
            preservingManagedKeys: preservingKeys
        )
        return true
    }

    private func beginIdentityBoundary(
        to fingerprint: Data?,
        preservingManagedKeys: Set<String> = []
    ) {
        let wasAlreadyPending = identityBoundaryIsPending
        cloudReadyForWrites = false
        initialSyncProbeHasBeenWritten = false
        discardPendingCloudWrites()
        let rejectedAccountToken = currentCloudAccountToken
            ?? defaults.string(forKey: Key.lastCloudAccountToken)
        if let rejectedAccountToken {
            defaults.set(
                rejectedAccountToken,
                forKey: Key.identityBoundaryRejectedAccountToken
            )
        } else if !wasAlreadyPending {
            defaults.removeObject(
                forKey: Key.identityBoundaryRejectedAccountToken
            )
        }
        currentCloudAccountToken = nil
        defaults.removeObject(forKey: Key.lastCloudAccountToken)
        defaults.set(true, forKey: Key.identityBoundaryPending)
        if let fingerprint {
            defaults.set(fingerprint, forKey: Key.identityBoundaryFingerprint)
        } else {
            defaults.removeObject(forKey: Key.identityBoundaryFingerprint)
        }
        defaults.removeObject(forKey: Key.identityBoundaryCandidateAccountToken)
        defaults.removeObject(forKey: Key.identityBoundaryCandidateFingerprint)
        resetManagedSettingsForIdentityBoundary(
            preservingKeys: preservingManagedKeys
        )
    }

    private func clearIdentityBoundary() {
        defaults.removeObject(forKey: Key.identityBoundaryPending)
        defaults.removeObject(forKey: Key.identityBoundaryFingerprint)
        defaults.removeObject(
            forKey: Key.identityBoundaryRejectedAccountToken
        )
        defaults.removeObject(forKey: Key.identityBoundaryCandidateAccountToken)
        defaults.removeObject(forKey: Key.identityBoundaryCandidateFingerprint)
    }

    private var identityBoundaryStillShowsRejectedAccount: Bool {
        guard identityBoundaryIsPending,
              let cloud,
              let rejectedToken = defaults.string(
                forKey: Key.identityBoundaryRejectedAccountToken
              ),
              let cachedToken = cloud.string(forKey: Key.cloudAccountToken),
              !cachedToken.isEmpty else {
            return false
        }
        return cachedToken == rejectedToken
    }

    private func resetManagedSettingsForIdentityBoundary(
        preservingKeys: Set<String> = []
    ) {
        applyingCloudChange = true
        defer { applyingCloudChange = false }
        if !preservingKeys.contains(Key.gpxUpdateIntervalSeconds) {
            gpxUpdateIntervalSeconds = 3_600
        }
        if !preservingKeys.contains(Key.gpxFileGrouping) {
            gpxFileGrouping = .defaultValue
        }
        if !preservingKeys.contains(Key.lowPowerStationaryUpdateIntervalSeconds) {
            lowPowerStationaryUpdateIntervalSeconds = 3_600
        }
        if !preservingKeys.contains(Key.continuousRecordingDurationSeconds) {
            continuousRecordingDurationSeconds = 3_600
        }
        if !usesPrivateMetadataCloudSync {
            if !preservingKeys.contains(Key.authorMetadataEnabled) {
                isAuthorMetadataEnabled = false
            }
            if !preservingKeys.contains(Key.emailMetadataEnabled) {
                isEmailMetadataEnabled = false
            }
            if !preservingKeys.contains(Key.websiteMetadataEnabled) {
                isWebsiteMetadataEnabled = false
            }
            if !preservingKeys.contains(Key.copyrightMetadataEnabled) {
                isCopyrightMetadataEnabled = false
            }
            if !preservingKeys.contains(Key.author) { author = "" }
            if !preservingKeys.contains(Key.email) { email = "" }
            if !preservingKeys.contains(Key.website) { website = "" }
            if !preservingKeys.contains(Key.copyright) { copyright = "" }
        }
        if !preservingKeys.contains(Key.cameraTimeZone) {
            cameraTimeZoneIdentifier = TimeZone.current.identifier
        }
        if !preservingKeys.contains(Key.cameraClockOffset) {
            cameraClockOffsetSeconds = 0
        }
        if !preservingKeys.contains(Key.maxMatchHours) {
            maxMatchHours = 4
        }
    }

    private func handleCloudValuesChanged(
        reason: Int?,
        changedKeys: Set<String>
    ) {
        if reason != NSUbiquitousKeyValueStoreAccountChange {
            _ = beginSystemIdentityBoundaryIfNeeded()
        }
        let managedChangedKeys = changedKeys.intersection(
            Self.managedCloudKeys
        )

        // The production KVS store can keep locally written values while no
        // Apple account is signed in and forward them to the next account.
        // Never read or write managed data until the OS exposes a concrete
        // ubiquity identity. The identity-change notification will retry.
        guard cloudIdentityIsAvailable else {
            cloudReadyForWrites = false
            return
        }

        if canRestoreLastConfirmedIdentityDuringBoundary {
            restoreBoundaryForLastConfirmedIdentity()
            if cloud?.synchronize() == true {
                handleConfirmedInitialCloudSnapshot()
            } else if let cloud {
                requestInitialSyncNotification(from: cloud)
            }
            return
        }

        // KVS may emit several B-account notifications before FileManager's
        // identity token stops reporting A. Once that ordering gap is known,
        // no notification may rebind the unbound boundary back to A.
        if isWaitingForSystemIdentityAfterCloudTokenChange {
            cloudReadyForWrites = false
            if reason == NSUbiquitousKeyValueStoreAccountChange {
                rememberBoundaryCandidateAccountToken()
            }
            if let cloud {
                requestInitialSyncNotification(from: cloud)
            }
            return
        }

        if reason == NSUbiquitousKeyValueStoreAccountChange {
            if isLateAccountChangeForCurrentIdentity() {
                activateCloudSnapshot(
                    resetAllMissingKeys: false,
                    resetMissingKeys: managedChangedKeys,
                    applyingKeys: managedChangedKeys,
                    syncSnapshotIsConfirmed: true
                )
                return
            }

            if identityBoundaryIsPending,
               defaults.data(forKey: Key.identityBoundaryFingerprint) != nil {
                deferBoundaryAccountChangeUntilIdentitySettles()
                return
            }

            // AccountChange is the authoritative KVS signal that the Apple
            // account changed. FileManager's ubiquity identity token can lag
            // behind it, and a brand-new account can legitimately have no app
            // token yet. In either case, keep an unbound boundary until the OS
            // identity itself changes; otherwise a generated token could be
            // recorded against the old account and rejected forever afterward.
            if cloudTokenChangedBeforeSystemIdentity
                || accountChangeArrivedBeforeSystemIdentity {
                waitForSystemIdentityAfterCloudTokenChange()
                return
            }

            let currentIdentityFingerprint =
                ubiquityIdentityFingerprintProvider()
            if !identityBoundaryMatchesCurrentIdentity {
                beginIdentityBoundary(to: currentIdentityFingerprint)
            }
            _ = cloud?.synchronize()
            if identityBoundaryStillShowsRejectedAccount {
                cloudReadyForWrites = false
                if let cloud {
                    requestInitialSyncNotification(from: cloud)
                }
                return
            }
            handleConfirmedInitialCloudSnapshot()
            return
        }

        if reason == NSUbiquitousKeyValueStoreInitialSyncChange
            || reason == NSUbiquitousKeyValueStoreServerChange,
           identityBoundaryIsPending {
            // A delayed notification can still describe account A after the
            // OS identity already changed to B. Do not consume even the named
            // keys until a complete synchronized snapshot no longer carries
            // the token rejected at the boundary.
            guard cloud?.synchronize() == true,
                  identityBoundaryMatchesCurrentIdentity,
                  !identityBoundaryStillShowsRejectedAccount else {
                cloudReadyForWrites = false
                if let cloud {
                    requestInitialSyncNotification(from: cloud)
                }
                return
            }
            handleConfirmedInitialCloudSnapshot()
            return
        }

        if reason == NSUbiquitousKeyValueStoreInitialSyncChange {
            if cloud?.synchronize() == true {
                handleConfirmedInitialCloudSnapshot()
            } else {
                // InitialSync is also delivered while the first download is
                // still in progress. Until synchronize() confirms the cache,
                // consume only the keys named by the notification and keep
                // bootstrap/pending protection active.
                _ = applyCloudValues(
                    resetMissingKeys: managedChangedKeys,
                    preservingKeys: Set(pendingCloudWrites.keys),
                    applyingKeys: managedChangedKeys
                )
                if let cloud {
                    requestInitialSyncNotification(from: cloud)
                }
            }
            return
        }

        if reason == NSUbiquitousKeyValueStoreServerChange {
            if initialSyncProtectionIsActive,
               cloud?.synchronize() == true {
                handleConfirmedInitialCloudSnapshot()
                return
            }

            // A ServerChange reports only the keys changed by another device;
            // it does not prove that an in-progress initial download is
            // complete. Apply those keys, but never bootstrap missing values
            // or discard the durable local queue from this partial signal.
            _ = applyCloudValues(
                resetMissingKeys: managedChangedKeys,
                preservingKeys: Set(pendingCloudWrites.keys),
                applyingKeys: managedChangedKeys
            )
            if initialSyncProtectionIsActive, let cloud {
                requestInitialSyncNotification(from: cloud)
            }
            return
        }

        _ = applyCloudValues(
            resetMissingKeys: managedChangedKeys,
            applyingKeys: managedChangedKeys
        )
    }

    private func handleSystemUbiquityIdentityChanged() {
        guard let cloud else { return }
        cloudReadyForWrites = false
        let currentIdentityFingerprint =
            ubiquityIdentityFingerprintProvider()
        let lastIdentityFingerprint = defaults.data(
            forKey: Key.lastUbiquityIdentityFingerprint
        )
        let lastKnownIdentityFingerprint = lastIdentityFingerprint
            ?? pendingCloudIdentityFingerprint
        if canRestoreLastConfirmedIdentityDuringBoundary {
            restoreBoundaryForLastConfirmedIdentity()
        }
        if identityBoundaryIsPending,
           defaults.data(forKey: Key.identityBoundaryFingerprint) == nil {
            guard bindUnboundBoundaryToSettledSystemIdentity() else {
                return
            }
        }
        if let currentIdentityFingerprint,
           let lastKnownIdentityFingerprint,
           currentIdentityFingerprint != lastKnownIdentityFingerprint,
           defaults.data(forKey: Key.identityBoundaryFingerprint)
                != currentIdentityFingerprint {
            beginIdentityBoundary(to: currentIdentityFingerprint)
        }
        guard cloudIdentityIsAvailable else { return }
        if cloud.synchronize() {
            handleConfirmedInitialCloudSnapshot()
        } else {
            activateCloudSnapshot(resetAllMissingKeys: false)
        }
    }

    private func handleConfirmedInitialCloudSnapshot() {
        guard let cloud, cloudIdentityIsAvailable else {
            cloudReadyForWrites = false
            return
        }
        if identityBoundaryIsPending {
            guard identityBoundaryHasRequiredSystemIdentityProof,
                  !identityBoundaryStillShowsRejectedAccount,
                  identityBoundarySnapshotMatchesKnownAccount else {
                cloudReadyForWrites = false
                requestInitialSyncNotification(from: cloud)
                return
            }
            activateCloudSnapshot(
                resetAllMissingKeys: true,
                applyingKeys: nil,
                syncSnapshotIsConfirmed: true,
                forceAccountChanged: true,
                preservesIdentityBoundaryWrites: true
            )
            clearIdentityBoundary()
        } else {
            activateCloudSnapshot(
                resetAllMissingKeys: false,
                applyingKeys: nil,
                allowsInitialWriteRebinding: true,
                syncSnapshotIsConfirmed: true,
                allowsCloudBootstrap: true
            )
        }
        completeInitialSyncProtection()
    }

    private func requestInitialSyncNotification(
        from cloud: any ICloudKeyValueStoring
    ) {
        // A KVS write made while the initial download is pending causes the
        // system to deliver an InitialSync notification. The probe contains
        // no settings or user data, so it is safe even when the active iCloud
        // account has not yet been identified.
        guard cloudIdentityIsAvailable,
              !initialSyncProbeHasBeenWritten else { return }
        initialSyncProbeHasBeenWritten = true
        cloud.set(UUID().uuidString, forKey: Key.initialSyncProbe)
    }

    private func activateCloudSnapshot(
        resetAllMissingKeys: Bool,
        resetMissingKeys: Set<String> = [],
        applyingKeys: Set<String>? = nil,
        allowsInitialWriteRebinding: Bool = false,
        syncSnapshotIsConfirmed: Bool = false,
        allowsCloudBootstrap: Bool = false,
        forceAccountChanged: Bool = false,
        preservesIdentityBoundaryWrites: Bool = false
    ) {
        guard let cloud, cloudIdentityIsAvailable else {
            cloudReadyForWrites = false
            return
        }

        // The KVS cache can contain an older snapshot even when synchronize()
        // succeeds. Until iCloud reports InitialSync/ServerChange (or an
        // explicit account change), keep the values loaded from UserDefaults
        // authoritative and do not infer account identity from that cache.
        guard syncSnapshotIsConfirmed else {
            guard !identityBoundaryIsPending else {
                cloudReadyForWrites = false
                resendIdentityBoundPendingCloudWrites()
                requestInitialSyncNotification(from: cloud)
                return
            }
            let cachedToken = cloud.string(forKey: Key.cloudAccountToken)
            let lastIdentityFingerprint = defaults.data(
                forKey: Key.lastUbiquityIdentityFingerprint
            )
            guard let currentUbiquityIdentityFingerprint =
                    ubiquityIdentityFingerprintProvider(),
                  currentUbiquityIdentityFingerprint == lastIdentityFingerprint,
                  let cachedToken,
                  !cachedToken.isEmpty,
                  cachedToken == currentCloudAccountToken else {
                cloudReadyForWrites = false
                resendIdentityBoundPendingCloudWrites()
                requestInitialSyncNotification(from: cloud)
                return
            }

            // Both the OS-level iCloud identity and the app's account token
            // match the last confirmed session. It is safe to write and replay
            // without consuming the queue, while still refusing to read an
            // unconfirmed settings snapshot.
            cloudReadyForWrites = true
            resendPendingCloudWrites(for: cachedToken)
            return
        }

        let currentUbiquityIdentityFingerprint =
            ubiquityIdentityFingerprintProvider()
        let lastUbiquityIdentityFingerprint = defaults.data(
            forKey: Key.lastUbiquityIdentityFingerprint
        )
        let systemIdentityMatchesLastConfirmedSession =
            currentUbiquityIdentityFingerprint != nil
            && currentUbiquityIdentityFingerprint
                == lastUbiquityIdentityFingerprint
        let knownAccountToken = currentCloudAccountToken
            ?? pendingCloudAccountToken
        let cloudAccountToken = cloud.string(forKey: Key.cloudAccountToken)
        let rejectedKnownAccountToken =
            (cloudAccountToken?.isEmpty ?? true)
            && knownAccountToken != nil
            && !systemIdentityMatchesLastConfirmedSession
        let preservesUnfingerprintedLegacyLocalValues =
            !forceAccountChanged
            && (cloudAccountToken?.isEmpty ?? true)
            && lastUbiquityIdentityFingerprint == nil
            && currentCloudAccountToken != nil

        let accountToken: String
        if let existingToken = cloudAccountToken,
           !existingToken.isEmpty {
            accountToken = existingToken
        } else if systemIdentityMatchesLastConfirmedSession,
                  let confirmedToken = knownAccountToken,
                  !confirmedToken.isEmpty {
            // The account token itself can arrive later than other KVS keys.
            // Reuse the last confirmed identity so a same-account initial
            // snapshot cannot look like a new account and erase its durable
            // pending edits. Explicit AccountChange clears both candidates
            // before reaching this branch.
            accountToken = confirmedToken
            cloud.set(confirmedToken, forKey: Key.cloudAccountToken)
        } else {
            accountToken = UUID().uuidString
            cloud.set(accountToken, forKey: Key.cloudAccountToken)
        }

        let appTokenChanged = currentCloudAccountToken.map {
            $0 != accountToken
        } ?? false
        // The UUID stored in KVS is an app-level convergence token, not an
        // Apple-account identity. Two devices can legitimately create
        // different UUIDs on their first simultaneous launch. When the OS
        // ubiquity identity is unchanged, converge to the downloaded token
        // without treating the person as having switched accounts. Explicit
        // AccountChange and an OS identity boundary remain authoritative.
        let accountChanged = forceAccountChanged
            || rejectedKnownAccountToken
            || (appTokenChanged && !systemIdentityMatchesLastConfirmedSession)
        let canRebindIdentityBoundaryWrites =
            preservesIdentityBoundaryWrites
            && identityBoundaryMatchesCurrentIdentity
            && pendingCloudAccountToken == nil
            && pendingCloudIdentityFingerprint
                == currentUbiquityIdentityFingerprint
        let canRebindCurrentProcessInitialWrites = accountChanged
            && allowsInitialWriteRebinding
            && initialSyncProtectionIsActive
            && pendingWritesCreatedInCurrentProcess
            && currentUbiquityIdentityFingerprint != nil
            && pendingCloudIdentityFingerprint
                == currentUbiquityIdentityFingerprint
        if accountChanged {
            if canRebindIdentityBoundaryWrites
                || canRebindCurrentProcessInitialWrites {
                // The first remote snapshot can replace the temporary token
                // that was created before iCloud finished downloading. Edits
                // made in this process belong to the account currently signed
                // in on the device, so rebind only those writes. Queued writes
                // from an earlier process are still discarded on a mismatch.
                pendingCloudAccountToken = accountToken
                persistPendingCloudWrites()
            } else {
                discardPendingCloudWrites()
            }
        } else if !pendingCloudWrites.isEmpty {
            if pendingCloudAccountToken == nil {
                // A queue created before the first account token arrived has
                // no app token yet, but production still requires proof that
                // it was created under the current OS iCloud identity. A
                // signed-out queue has a nil fingerprint and must never be
                // attached to the next account.
                let canBindPendingWithoutAppToken =
                    !requiresUbiquityIdentityForCloudAccess
                    || (currentUbiquityIdentityFingerprint != nil
                        && pendingCloudIdentityFingerprint
                            == currentUbiquityIdentityFingerprint)
                if canBindPendingWithoutAppToken {
                    pendingCloudAccountToken = accountToken
                    persistPendingCloudWrites()
                } else {
                    discardPendingCloudWrites()
                }
            } else if pendingCloudAccountToken != accountToken {
                if systemIdentityMatchesLastConfirmedSession,
                   pendingCloudIdentityFingerprint
                    == currentUbiquityIdentityFingerprint {
                    pendingCloudAccountToken = accountToken
                    persistPendingCloudWrites()
                } else {
                    discardPendingCloudWrites()
                }
            }
        }

        let recoverablePendingKeys = pendingCloudAccountToken == accountToken
            ? Set(pendingCloudWrites.keys)
            : []
        let intervalSource = applyCloudValues(
            resetAllMissingKeys: (resetAllMissingKeys || accountChanged)
                && !preservesUnfingerprintedLegacyLocalValues,
            resetMissingKeys: resetMissingKeys,
            preservingKeys: recoverablePendingKeys,
            applyingKeys: accountChanged ? nil : applyingKeys
        )

        // Only fill an older partial snapshot after iCloud has reported an
        // initial/server change. Apply the reported remote values first, then
        // publish only keys that are genuinely absent. Never bootstrap values
        // from a previous Apple account into a newly detected account.
        if preservesUnfingerprintedLegacyLocalValues {
            // This is the only upgrade state in which the app cannot prove
            // whether the local values and the now-empty KVS belong to the
            // same Apple account. Keep the local copy, but permanently mark
            // automatic bootstrap complete so a later notification cannot
            // publish those unproven values into a different account.
            defaults.set(true, forKey: Key.productKVSBootstrapCompleted)
        }
        if allowsCloudBootstrap,
           !accountChanged,
           !defaults.bool(forKey: Key.productKVSBootstrapCompleted) {
            publishMissingCurrentSettings(to: cloud)
            defaults.set(true, forKey: Key.productKVSBootstrapCompleted)
        }

        currentCloudAccountToken = accountToken
        defaults.set(accountToken, forKey: Key.lastCloudAccountToken)
        if let currentUbiquityIdentityFingerprint {
            defaults.set(
                currentUbiquityIdentityFingerprint,
                forKey: Key.lastUbiquityIdentityFingerprint
            )
            Self.rememberConfirmedCloudAccountBinding(
                fingerprint: currentUbiquityIdentityFingerprint,
                accountToken: accountToken,
                in: defaults
            )
        }
        cloudReadyForWrites = true
        if initialSyncProtectionIsActive {
            resendPendingCloudWrites(for: accountToken)
        } else {
            flushPendingCloudWrites(for: accountToken)
        }
        if !preservesUnfingerprintedLegacyLocalValues {
            publishMigratedIntervalIfNeeded(source: intervalSource)
        }
    }

    private static let deviceLocalSettingKeys: Set<String> = [
        Key.automaticGPXExportEnabled,
        Key.mapDisplayCorrectionEnabled
    ]

    private static let managedCloudKeys: Set<String> = [
            Key.gpxUpdateIntervalSeconds,
            Key.legacySyncIntervalValue,
            Key.legacySyncIntervalUnit,
            Key.legacySyncInterval,
            Key.gpxFileGrouping,
            Key.lowPowerStationaryUpdateIntervalSeconds,
            Key.continuousRecordingDurationSeconds,
            Key.authorMetadataEnabled,
            Key.emailMetadataEnabled,
            Key.websiteMetadataEnabled,
            Key.copyrightMetadataEnabled,
            Key.author,
            Key.email,
            Key.website,
            Key.copyright,
            Key.cameraTimeZone,
            Key.cameraClockOffset,
            Key.maxMatchHours
        ]

    private func publishMissingCurrentSettings(
        to cloud: any ICloudKeyValueStoring
    ) {
        func publishIfMissing(_ value: Any, forKey key: String) {
            guard cloud.object(forKey: key) == nil else { return }
            cloud.set(value, forKey: key)
        }

        let hasAnyCloudInterval = [
            Key.gpxUpdateIntervalSeconds,
            Key.legacySyncIntervalValue,
            Key.legacySyncIntervalUnit,
            Key.legacySyncInterval
        ].contains { cloud.object(forKey: $0) != nil }
        if !hasAnyCloudInterval {
            cloud.set(
                gpxUpdateIntervalSeconds,
                forKey: Key.gpxUpdateIntervalSeconds
            )
        }
        publishIfMissing(
            gpxFileGrouping.rawValue,
            forKey: Key.gpxFileGrouping
        )
        publishIfMissing(
            lowPowerStationaryUpdateIntervalSeconds,
            forKey: Key.lowPowerStationaryUpdateIntervalSeconds
        )
        publishIfMissing(
            continuousRecordingDurationSeconds,
            forKey: Key.continuousRecordingDurationSeconds
        )
        if !usesPrivateMetadataCloudSync {
            publishIfMissing(
                isAuthorMetadataEnabled,
                forKey: Key.authorMetadataEnabled
            )
            publishIfMissing(
                isEmailMetadataEnabled,
                forKey: Key.emailMetadataEnabled
            )
            publishIfMissing(
                isWebsiteMetadataEnabled,
                forKey: Key.websiteMetadataEnabled
            )
            publishIfMissing(
                isCopyrightMetadataEnabled,
                forKey: Key.copyrightMetadataEnabled
            )
            publishIfMissing(author, forKey: Key.author)
            publishIfMissing(email, forKey: Key.email)
            publishIfMissing(website, forKey: Key.website)
            publishIfMissing(copyright, forKey: Key.copyright)
        }
        publishIfMissing(cameraTimeZoneIdentifier, forKey: Key.cameraTimeZone)
        publishIfMissing(cameraClockOffsetSeconds, forKey: Key.cameraClockOffset)
        publishIfMissing(maxMatchHours, forKey: Key.maxMatchHours)
    }

    private func completeInitialSyncProtection() {
        initialSyncProtectionIsActive = false
        guard pendingCloudAccountToken == currentCloudAccountToken else {
            return
        }
        discardPendingCloudWrites()
    }

    private func persistPendingCloudWrites() {
        guard !pendingCloudWrites.isEmpty else {
            defaults.removeObject(forKey: Key.pendingCloudWrites)
            defaults.removeObject(forKey: Key.pendingCloudAccountToken)
            defaults.removeObject(
                forKey: Key.pendingCloudIdentityFingerprint
            )
            return
        }
        defaults.set(pendingCloudWrites, forKey: Key.pendingCloudWrites)
        if let pendingCloudAccountToken {
            defaults.set(pendingCloudAccountToken, forKey: Key.pendingCloudAccountToken)
        } else {
            defaults.removeObject(forKey: Key.pendingCloudAccountToken)
        }
        if let pendingCloudIdentityFingerprint {
            defaults.set(
                pendingCloudIdentityFingerprint,
                forKey: Key.pendingCloudIdentityFingerprint
            )
        } else {
            defaults.removeObject(
                forKey: Key.pendingCloudIdentityFingerprint
            )
        }
    }

    private func flushPendingCloudWrites(for accountToken: String) {
        resendPendingCloudWrites(for: accountToken)
        guard pendingCloudAccountToken == accountToken else { return }
        discardPendingCloudWrites()
    }

    private func resendPendingCloudWrites(for accountToken: String) {
        guard let cloud,
              pendingCloudAccountToken == accountToken else { return }
        for (key, value) in pendingCloudWrites {
            cloud.set(value, forKey: key)
        }
    }

    private func resendIdentityBoundPendingCloudWrites() {
        guard let cloud, canReplayIdentityBoundPendingWrites else { return }
        for (key, value) in pendingCloudWrites {
            cloud.set(value, forKey: key)
        }
    }

    private func discardPendingCloudWrites() {
        pendingCloudWrites = [:]
        pendingCloudAccountToken = nil
        pendingCloudIdentityFingerprint = nil
        pendingWritesCreatedInCurrentProcess = false
        persistPendingCloudWrites()
    }

    private func markPrivateMetadataChanged(_ field: MetadataCloudField) {
        let key = field.rawValue
        let wallClock = now().timeIntervalSince1970
        if let previous = metadataCloudModifiedAt[key], previous >= wallClock {
            metadataCloudModifiedAt[key] = previous + 0.001
        } else {
            metadataCloudModifiedAt[key] = wallClock
        }
        metadataCloudModifiedBy[key] = metadataCloudDeviceID
        metadataCloudPendingFields.insert(field)
        if defaults.bool(forKey: Key.metadataCloudBoundaryPending) {
            metadataCloudResolutionDraftFields.insert(field)
        }
        if metadataCloudAccountScope == nil,
           defaults.bool(forKey: Key.metadataCloudUnscopedEditsMustNotBind) {
            saveCurrentVisiblePrivateMetadataAsUnattributedFallback(
                fields: [field]
            )
        }
        persistPrivateMetadataCloudState()
    }

    /// Freezes the pre-rebind `trackStoreActiveCloudAccountScope` value before
    /// `TrackStore` binds to a new CloudKit account scope. Without this freeze,
    /// a cold background location bind to account B would overwrite the shared
    /// key before `MetadataCloudSyncService` runs, causing account A's legacy
    /// private metadata to appear owned by account B and upload into B's cloud.
    static func freezeLegacyMetadataMigrationScopeIfNeeded(
        in defaults: UserDefaults
    ) {
        guard defaults.string(forKey: Key.metadataCloudAccountScope) == nil,
              !defaults.bool(forKey: Key.metadataCloudLegacyScopeFrozen) else {
            return
        }
        if let existingTrackScope = defaults.string(
            forKey: "trackStoreActiveCloudAccountScope"
        ), !existingTrackScope.isEmpty {
            defaults.set(
                existingTrackScope,
                forKey: Key.metadataCloudFrozenLegacyScope
            )
        } else {
            defaults.removeObject(forKey: Key.metadataCloudFrozenLegacyScope)
        }
        defaults.set(true, forKey: Key.metadataCloudLegacyScopeFrozen)
    }

    private func trustedLegacyMetadataAccountScope() -> String? {
        if defaults.bool(forKey: Key.metadataCloudLegacyScopeFrozen) {
            return defaults.string(forKey: Key.metadataCloudFrozenLegacyScope)
        }
        return defaults.string(forKey: "trackStoreActiveCloudAccountScope")
    }

    func beginPrivateMetadataCloudAccountChange() {
        guard usesPrivateMetadataCloudSync else { return }
        guard !defaults.bool(forKey: Key.metadataCloudBoundaryPending) else {
            return
        }
        if let metadataCloudAccountScope {
            savePrivateMetadataEnvelope(for: metadataCloudAccountScope)
        } else {
            if defaults.bool(
                forKey: Key.metadataCloudUnscopedEditsMustNotBind
            ) {
                quarantineUnboundLegacyPrivateMetadata(trustedScope: nil)
            } else {
                let trustedLegacyScope = trustedLegacyMetadataAccountScope()
                if trustedLegacyScope == nil
                    || trustedLegacyScope.flatMap(privateMetadataEnvelope(for:)) == nil {
                    quarantineUnboundLegacyPrivateMetadata(
                        trustedScope: trustedLegacyScope
                    )
                }
            }
        }
        defaults.set(true, forKey: Key.metadataCloudBoundaryPending)
        if metadataCloudAccountScope == nil,
           !defaults.bool(forKey: Key.metadataCloudUnscopedEditsMustNotBind) {
            metadataCloudResolutionDraftFields = metadataCloudPendingFields
        } else {
            metadataCloudResolutionDraftFields = []
        }
        persistPrivateMetadataCloudState()
    }

    /// Starts a new, authoritative CloudKit account transition. Unlike the
    /// idempotent resolution helper above, a second real CKAccountChanged
    /// notification can represent B -> C before B finished resolving. Drafts
    /// from the abandoned transition remain visible as local-only fallback,
    /// but are never rebound to the next account.
    func restartPrivateMetadataCloudAccountChange() {
        guard usesPrivateMetadataCloudSync else { return }
        if defaults.bool(forKey: Key.metadataCloudBoundaryPending) {
            saveCurrentVisiblePrivateMetadataAsUnattributedFallback(
                fields: metadataCloudResolutionDraftFields
            )
            replacePrivateMetadata(
                with: MetadataCloudLocalEnvelope(
                    profile: MetadataCloudProfile(),
                    pendingFields: []
                )
            )
            applyUnattributedPrivateMetadataFallback(
                missingFrom: MetadataCloudProfile()
            )
            metadataCloudAccountScope = nil
            metadataCloudResolutionDraftFields = []
            defaults.set(true, forKey: Key.metadataCloudBoundaryPending)
            defaults.set(
                true,
                forKey: Key.metadataCloudUnscopedEditsMustNotBind
            )
            persistPrivateMetadataCloudState()
            return
        }
        beginPrivateMetadataCloudAccountChange()
    }

    func resolvePrivateMetadataCloudNoAccount() {
        guard usesPrivateMetadataCloudSync else { return }
        if !defaults.bool(forKey: Key.metadataCloudBoundaryPending) {
            beginPrivateMetadataCloudAccountChange()
        }
        let draftProfile = currentPrivateMetadataProfile()
        let draftFields = metadataCloudResolutionDraftFields
        saveProfileAsUnattributedFallback(
            profileByKeeping(draftFields, from: draftProfile),
            fields: draftFields
        )
        replacePrivateMetadata(
            with: MetadataCloudLocalEnvelope(
                profile: MetadataCloudProfile(),
                pendingFields: []
            )
        )
        applyUnattributedPrivateMetadataFallback(
            missingFrom: MetadataCloudProfile()
        )
        metadataCloudAccountScope = nil
        metadataCloudResolutionDraftFields = []
        defaults.removeObject(forKey: Key.metadataCloudBoundaryPending)
        defaults.set(true, forKey: Key.metadataCloudUnscopedEditsMustNotBind)
        persistPrivateMetadataCloudState()
    }

    func privateMetadataCloudState(
        for accountScope: String
    ) -> MetadataCloudSyncState? {
        guard usesPrivateMetadataCloudSync else { return nil }
        bindPrivateMetadata(to: accountScope)
        let profile = currentPrivateMetadataProfile()
        let oversizedFields = profile.oversizedStringFields
        if !oversizedFields.isSubset(of: metadataCloudPendingFields) {
            metadataCloudPendingFields.formUnion(oversizedFields)
            persistPrivateMetadataCloudState()
        }
        return MetadataCloudSyncState(
            accountScope: accountScope,
            profile: profile,
            pendingFields: metadataCloudPendingFields
        )
    }

    var privateMetadataCloudBoundAccountScope: String? {
        guard usesPrivateMetadataCloudSync else { return nil }
        return metadataCloudAccountScope
    }

    var privateMetadataCloudOversizedFields: Set<MetadataCloudField> {
        guard usesPrivateMetadataCloudSync else { return [] }
        return currentPrivateMetadataProfile().oversizedStringFields
    }

    func privateMetadataCloudRetryNotBefore(
        for accountScope: String
    ) -> Date? {
        guard usesPrivateMetadataCloudSync,
              !accountScope.isEmpty else { return nil }
        let key = Key.metadataCloudRetryNotBeforePrefix + accountScope
        guard defaults.object(forKey: key) != nil else { return nil }
        let timestamp = defaults.double(forKey: key)
        guard timestamp.isFinite, timestamp > 0 else {
            defaults.removeObject(forKey: key)
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    func setPrivateMetadataCloudRetryNotBefore(
        _ date: Date?,
        for accountScope: String
    ) {
        guard usesPrivateMetadataCloudSync,
              !accountScope.isEmpty else { return }
        let key = Key.metadataCloudRetryNotBeforePrefix + accountScope
        guard let date else {
            defaults.removeObject(forKey: key)
            return
        }
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp > 0 else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(timestamp, forKey: key)
    }

    var privateMetadataCloudContainerRetryNotBefore: Date? {
        guard usesPrivateMetadataCloudSync,
              defaults.object(
                forKey: Key.metadataCloudContainerRetryNotBefore
              ) != nil else { return nil }
        let timestamp = defaults.double(
            forKey: Key.metadataCloudContainerRetryNotBefore
        )
        guard timestamp.isFinite, timestamp > 0 else {
            defaults.removeObject(
                forKey: Key.metadataCloudContainerRetryNotBefore
            )
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    func setPrivateMetadataCloudContainerRetryNotBefore(_ date: Date?) {
        guard usesPrivateMetadataCloudSync else { return }
        guard let date else {
            defaults.removeObject(
                forKey: Key.metadataCloudContainerRetryNotBefore
            )
            return
        }
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp > 0 else {
            defaults.removeObject(
                forKey: Key.metadataCloudContainerRetryNotBefore
            )
            return
        }
        defaults.set(
            timestamp,
            forKey: Key.metadataCloudContainerRetryNotBefore
        )
    }

    func migrateLegacyPrivateMetadataIfTrusted(
        accountScope: String,
        remoteProfile: MetadataCloudProfile?
    ) -> MetadataCloudSyncState? {
        guard usesPrivateMetadataCloudSync else { return nil }
        bindPrivateMetadata(to: accountScope)

        // Older releases did not persist a CloudKit owner for these fields.
        // The location store does persist the SHA-256 scope derived from the
        // same CKContainer userRecordID, so an exact match is the only safe
        // automatic migration proof. If it is unavailable or different, keep
        // the local values but wait for a fresh edit rather than risk sending
        // account A's profile into account B.
        let trustedLegacyScope = trustedLegacyMetadataAccountScope()
        if trustedLegacyScope == accountScope,
           !defaults.bool(
                forKey: Key.metadataCloudUnscopedEditsMustNotBind
           ) {
            let migrationDate = now().timeIntervalSince1970
            for field in MetadataCloudField.allCases {
                let key = field.rawValue
                guard metadataCloudModifiedAt[key] == nil,
                      remoteProfile?.contains(field) != true else { continue }
                metadataCloudModifiedAt[key] = migrationDate
                metadataCloudModifiedBy[key] = metadataCloudDeviceID
                metadataCloudPendingFields.insert(field)
            }
            persistPrivateMetadataCloudState()
        }

        return MetadataCloudSyncState(
            accountScope: accountScope,
            profile: currentPrivateMetadataProfile(),
            pendingFields: metadataCloudPendingFields
        )
    }

    func applyPrivateMetadataCloudProfile(
        _ profile: MetadataCloudProfile,
        accountScope: String
    ) {
        guard usesPrivateMetadataCloudSync else { return }
        bindPrivateMetadata(to: accountScope)
        metadataCloudPendingFields.formUnion(
            currentPrivateMetadataProfile().oversizedStringFields
        )
        applyingCloudChange = true
        defer { applyingCloudChange = false }

        for field in MetadataCloudField.allCases {
            let key = field.rawValue
            guard profile.contains(field) else { continue }
            if metadataCloudPendingFields.contains(field) {
                continue
            }
            if MetadataCloudField.stringFields.contains(field),
               let value = profile.stringValues[key] {
                setPrivateMetadataString(value, field: field)
            } else if MetadataCloudField.booleanFields.contains(field),
                      let value = profile.booleanValues[key] {
                setPrivateMetadataBoolean(value, field: field)
            }
            metadataCloudModifiedAt[key] = profile.modifiedAt[key]
            metadataCloudModifiedBy[key] = profile.modifiedBy[key]
            if !currentPrivateMetadataProfile().isNewer(than: profile, for: field) {
                metadataCloudPendingFields.remove(field)
            }
        }
        persistPrivateMetadataCloudState()
    }

    func confirmPrivateMetadataCloudSync(
        _ savedProfile: MetadataCloudProfile,
        accountScope: String
    ) {
        guard usesPrivateMetadataCloudSync,
              metadataCloudAccountScope == accountScope else { return }
        let current = currentPrivateMetadataProfile()
        for field in Array(metadataCloudPendingFields) {
            guard savedProfile.contains(field),
                  !current.isNewer(than: savedProfile, for: field),
                  privateMetadataValuesEqual(
                    current,
                    savedProfile,
                    field: field
                  ) else { continue }
            let key = field.rawValue
            metadataCloudModifiedAt[key] = savedProfile.modifiedAt[key]
            metadataCloudModifiedBy[key] = savedProfile.modifiedBy[key]
            metadataCloudPendingFields.remove(field)
        }
        persistPrivateMetadataCloudState()
    }

    private func bindPrivateMetadata(to accountScope: String) {
        let boundaryPending = defaults.bool(
            forKey: Key.metadataCloudBoundaryPending
        )
        guard metadataCloudAccountScope != accountScope || boundaryPending else {
            return
        }

        let previousScope = metadataCloudAccountScope
        let unscopedEditsMustNotBind = defaults.bool(
            forKey: Key.metadataCloudUnscopedEditsMustNotBind
        )
        let canBindUnscopedEdits = previousScope == nil
            && !unscopedEditsMustNotBind
        let draftFields = boundaryPending
            ? metadataCloudResolutionDraftFields
            : (canBindUnscopedEdits ? metadataCloudPendingFields : [])
        let draftProfile = currentPrivateMetadataProfile()

        if let previousScope, !boundaryPending {
            savePrivateMetadataEnvelope(for: previousScope)
        }

        let trustedLegacyScope = trustedLegacyMetadataAccountScope()
        if previousScope == nil,
           trustedLegacyScope == accountScope,
           !unscopedEditsMustNotBind {
            // This is the same CKContainer owner that the previous location
            // store already verified. Keep the legacy values visible; the
            // migration pass will version and upload only fields missing from
            // the remote profile.
            for field in MetadataCloudField.allCases {
                let key = field.rawValue
                if metadataCloudModifiedAt[key] == nil {
                    metadataCloudModifiedAt[key] = 0
                    metadataCloudModifiedBy[key] = metadataCloudDeviceID
                }
            }
        } else {
            let hasVisibleLocalPrivateMetadata = !currentPrivateMetadataProfile().isEmpty
                || MetadataCloudField.allCases.contains(where: {
                    hasVisiblePrivateMetadataValue(for: $0)
                })
            if previousScope == nil,
               trustedLegacyScope != accountScope,
               hasVisibleLocalPrivateMetadata,
               trustedLegacyScope == nil
                    || trustedLegacyScope.flatMap(privateMetadataEnvelope(for:)) == nil {
                quarantineUnboundLegacyPrivateMetadata(
                    trustedScope: trustedLegacyScope
                )
            }
            let target = privateMetadataEnvelope(for: accountScope)
                ?? MetadataCloudLocalEnvelope(
                    profile: MetadataCloudProfile(),
                    pendingFields: []
                )
            replacePrivateMetadata(with: target)
        }

        if !draftFields.isEmpty {
            let currentTarget = currentPrivateMetadataProfile()
            let merged = MetadataCloudProfile.merged(
                remote: currentTarget,
                local: profileByKeeping(draftFields, from: draftProfile),
                pendingFields: draftFields
            )
            replacePrivateMetadata(
                with: MetadataCloudLocalEnvelope(
                    profile: merged,
                    pendingFields: metadataCloudPendingFields.union(draftFields)
                )
            )
        }

        applyUnattributedPrivateMetadataFallback(
            missingFrom: currentPrivateMetadataProfile()
        )

        metadataCloudAccountScope = accountScope
        defaults.removeObject(forKey: Key.metadataCloudBoundaryPending)
        if !unscopedEditsMustNotBind {
            defaults.removeObject(
                forKey: Key.metadataCloudUnscopedEditsMustNotBind
            )
        }
        metadataCloudResolutionDraftFields = []
        persistPrivateMetadataCloudState()
    }

    private func currentPrivateMetadataProfile() -> MetadataCloudProfile {
        var profile = MetadataCloudProfile()
        for field in MetadataCloudField.allCases {
            let key = field.rawValue
            guard let timestamp = metadataCloudModifiedAt[key] else { continue }
            let deviceID = metadataCloudModifiedBy[key] ?? metadataCloudDeviceID
            switch field {
            case .author:
                profile.set(author, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .email:
                profile.set(email, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .website:
                profile.set(website, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .copyright:
                profile.set(copyright, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .authorEnabled:
                profile.set(isAuthorMetadataEnabled, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .emailEnabled:
                profile.set(isEmailMetadataEnabled, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .websiteEnabled:
                profile.set(isWebsiteMetadataEnabled, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            case .copyrightEnabled:
                profile.set(isCopyrightMetadataEnabled, for: field, modifiedAt: Date(timeIntervalSince1970: timestamp), deviceID: deviceID)
            }
        }
        return profile
    }

    private func setPrivateMetadataString(
        _ value: String,
        field: MetadataCloudField
    ) {
        switch field {
        case .author: author = value
        case .email: email = value
        case .website: website = value
        case .copyright: copyright = value
        default: break
        }
    }

    private func setPrivateMetadataBoolean(
        _ value: Bool,
        field: MetadataCloudField
    ) {
        switch field {
        case .authorEnabled: isAuthorMetadataEnabled = value
        case .emailEnabled: isEmailMetadataEnabled = value
        case .websiteEnabled: isWebsiteMetadataEnabled = value
        case .copyrightEnabled: isCopyrightMetadataEnabled = value
        default: break
        }
    }

    private func applyPrivateMetadataDefaults() {
        let wasApplyingCloudChange = applyingCloudChange
        applyingCloudChange = true
        defer { applyingCloudChange = wasApplyingCloudChange }
        author = ""
        email = ""
        website = ""
        copyright = ""
        isAuthorMetadataEnabled = false
        isEmailMetadataEnabled = false
        isWebsiteMetadataEnabled = false
        isCopyrightMetadataEnabled = false
    }

    private func replacePrivateMetadata(
        with envelope: MetadataCloudLocalEnvelope
    ) {
        applyingCloudChange = true
        defer { applyingCloudChange = false }
        applyPrivateMetadataDefaults()
        for field in MetadataCloudField.allCases {
            let key = field.rawValue
            if MetadataCloudField.stringFields.contains(field),
               let value = envelope.profile.stringValues[key] {
                setPrivateMetadataString(value, field: field)
            } else if MetadataCloudField.booleanFields.contains(field),
                      let value = envelope.profile.booleanValues[key] {
                setPrivateMetadataBoolean(value, field: field)
            }
        }
        metadataCloudModifiedAt = envelope.profile.modifiedAt
        metadataCloudModifiedBy = envelope.profile.modifiedBy
        metadataCloudPendingFields = envelope.pendingFields.union(
            envelope.profile.oversizedStringFields
        )
    }

    private func profileByKeeping(
        _ fields: Set<MetadataCloudField>,
        from source: MetadataCloudProfile
    ) -> MetadataCloudProfile {
        source.keeping(fields)
    }

    private func hasVisiblePrivateMetadataValue(
        for field: MetadataCloudField
    ) -> Bool {
        switch field {
        case .author: !author.isEmpty
        case .email: !email.isEmpty
        case .website: !website.isEmpty
        case .copyright: !copyright.isEmpty
        case .authorEnabled: isAuthorMetadataEnabled
        case .emailEnabled: isEmailMetadataEnabled
        case .websiteEnabled: isWebsiteMetadataEnabled
        case .copyrightEnabled: isCopyrightMetadataEnabled
        }
    }

    private func quarantineUnboundLegacyPrivateMetadata(
        trustedScope: String?
    ) {
        // A legacy snapshot has no per-field modification clock. Epoch zero
        // makes any real CloudKit value win while still allowing fields that
        // do not exist remotely to migrate for the verified old account.
        let date = Date(timeIntervalSince1970: 0)
        var profile = MetadataCloudProfile()
        for field in MetadataCloudField.allCases {
            switch field {
            case .author:
                profile.set(author, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .email:
                profile.set(email, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .website:
                profile.set(website, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .copyright:
                profile.set(copyright, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .authorEnabled:
                profile.set(isAuthorMetadataEnabled, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .emailEnabled:
                profile.set(isEmailMetadataEnabled, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .websiteEnabled:
                profile.set(isWebsiteMetadataEnabled, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            case .copyrightEnabled:
                profile.set(isCopyrightMetadataEnabled, for: field, modifiedAt: date, deviceID: metadataCloudDeviceID)
            }
        }
        let envelope = MetadataCloudLocalEnvelope(
            profile: profile,
            pendingFields: []
        )
        if let trustedScope {
            savePrivateMetadataEnvelope(envelope, for: trustedScope)
        } else {
            defaults.set(
                true,
                forKey: Key.metadataCloudUnscopedEditsMustNotBind
            )
            saveCurrentVisiblePrivateMetadataAsUnattributedFallback(
                fields: Set(MetadataCloudField.allCases)
            )
        }
    }

    private func unattributedPrivateMetadataEnvelope()
        -> MetadataCloudLocalEnvelope? {
        guard let data = defaults.data(
            forKey: Key.metadataCloudUnattributedLegacyBackup
        ),
        let envelope = try? JSONDecoder().decode(
            MetadataCloudLocalEnvelope.self,
            from: data
        ),
        envelope.profile.isValidLocalSnapshot else {
            return nil
        }
        return envelope
    }

    private func saveUnattributedPrivateMetadataEnvelope(
        _ envelope: MetadataCloudLocalEnvelope
    ) {
        guard envelope.profile.isValidLocalSnapshot,
              let data = try? JSONEncoder().encode(envelope) else { return }
        defaults.set(
            data,
            forKey: Key.metadataCloudUnattributedLegacyBackup
        )
    }

    private func saveCurrentVisiblePrivateMetadataAsUnattributedFallback(
        fields: Set<MetadataCloudField>
    ) {
        var envelope = unattributedPrivateMetadataEnvelope()
            ?? MetadataCloudLocalEnvelope(
                profile: MetadataCloudProfile(),
                pendingFields: []
            )
        let timestamp = nextUnattributedPrivateMetadataTimestamp(
            after: envelope.profile.modifiedAt.values.max()
        )
        for field in fields {
            setUnattributedPrivateMetadataValue(
                from: currentPrivateMetadataProfile(),
                field: field,
                fallbackToVisibleValue: true,
                timestamp: timestamp,
                profile: &envelope.profile
            )
        }
        envelope.pendingFields = []
        saveUnattributedPrivateMetadataEnvelope(envelope)
    }

    private func saveProfileAsUnattributedFallback(
        _ source: MetadataCloudProfile,
        fields: Set<MetadataCloudField>
    ) {
        guard !fields.isEmpty else { return }
        var envelope = unattributedPrivateMetadataEnvelope()
            ?? MetadataCloudLocalEnvelope(
                profile: MetadataCloudProfile(),
                pendingFields: []
            )
        let timestamp = nextUnattributedPrivateMetadataTimestamp(
            after: envelope.profile.modifiedAt.values.max()
        )
        for field in fields where source.contains(field) {
            setUnattributedPrivateMetadataValue(
                from: source,
                field: field,
                fallbackToVisibleValue: false,
                timestamp: timestamp,
                profile: &envelope.profile
            )
        }
        envelope.pendingFields = []
        saveUnattributedPrivateMetadataEnvelope(envelope)
    }

    private func nextUnattributedPrivateMetadataTimestamp(
        after previous: TimeInterval?
    ) -> Date {
        let wallClock = now().timeIntervalSince1970
        let timestamp: TimeInterval
        if let previous, previous >= wallClock {
            timestamp = previous.nextUp
        } else {
            timestamp = wallClock
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    private func setUnattributedPrivateMetadataValue(
        from source: MetadataCloudProfile,
        field: MetadataCloudField,
        fallbackToVisibleValue: Bool,
        timestamp: Date,
        profile: inout MetadataCloudProfile
    ) {
        let key = field.rawValue
        if MetadataCloudField.stringFields.contains(field) {
            let value = source.stringValues[key]
                ?? (fallbackToVisibleValue
                    ? visiblePrivateMetadataString(for: field)
                    : nil)
            if let value {
                profile.set(
                    value,
                    for: field,
                    modifiedAt: timestamp,
                    deviceID: metadataCloudDeviceID
                )
            }
        } else {
            let value = source.booleanValues[key]
                ?? (fallbackToVisibleValue
                    ? visiblePrivateMetadataBoolean(for: field)
                    : nil)
            if let value {
                profile.set(
                    value,
                    for: field,
                    modifiedAt: timestamp,
                    deviceID: metadataCloudDeviceID
                )
            }
        }
    }

    private func applyUnattributedPrivateMetadataFallback(
        missingFrom accountProfile: MetadataCloudProfile
    ) {
        guard let fallback = unattributedPrivateMetadataEnvelope() else {
            return
        }
        let wasApplyingCloudChange = applyingCloudChange
        applyingCloudChange = true
        defer { applyingCloudChange = wasApplyingCloudChange }
        for field in MetadataCloudField.allCases
        where !accountProfile.contains(field) && fallback.profile.contains(field) {
            let key = field.rawValue
            if MetadataCloudField.stringFields.contains(field),
               let value = fallback.profile.stringValues[key] {
                setPrivateMetadataString(value, field: field)
            } else if MetadataCloudField.booleanFields.contains(field),
                      let value = fallback.profile.booleanValues[key] {
                setPrivateMetadataBoolean(value, field: field)
            }
        }
    }

    private func visiblePrivateMetadataString(
        for field: MetadataCloudField
    ) -> String? {
        switch field {
        case .author: author
        case .email: email
        case .website: website
        case .copyright: copyright
        default: nil
        }
    }

    private func visiblePrivateMetadataBoolean(
        for field: MetadataCloudField
    ) -> Bool? {
        switch field {
        case .authorEnabled: isAuthorMetadataEnabled
        case .emailEnabled: isEmailMetadataEnabled
        case .websiteEnabled: isWebsiteMetadataEnabled
        case .copyrightEnabled: isCopyrightMetadataEnabled
        default: nil
        }
    }

    private func privateMetadataEnvelope(
        for accountScope: String
    ) -> MetadataCloudLocalEnvelope? {
        let key = Key.metadataCloudScopedStatePrefix + accountScope
        guard let data = defaults.data(forKey: key),
              let envelope = try? JSONDecoder().decode(
                MetadataCloudLocalEnvelope.self,
                from: data
              ),
              envelope.profile.isValidLocalSnapshot else {
            return nil
        }
        return envelope
    }

    private func savePrivateMetadataEnvelope(for accountScope: String) {
        savePrivateMetadataEnvelope(
            MetadataCloudLocalEnvelope(
                profile: currentPrivateMetadataProfile(),
                pendingFields: metadataCloudPendingFields
            ),
            for: accountScope
        )
    }

    private func savePrivateMetadataEnvelope(
        _ envelope: MetadataCloudLocalEnvelope,
        for accountScope: String
    ) {
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        defaults.set(
            data,
            forKey: Key.metadataCloudScopedStatePrefix + accountScope
        )
    }

    private func privateMetadataValuesEqual(
        _ lhs: MetadataCloudProfile,
        _ rhs: MetadataCloudProfile,
        field: MetadataCloudField
    ) -> Bool {
        let key = field.rawValue
        if MetadataCloudField.stringFields.contains(field) {
            return lhs.stringValues[key] == rhs.stringValues[key]
        }
        return lhs.booleanValues[key] == rhs.booleanValues[key]
    }

    private func persistPrivateMetadataCloudState() {
        if let metadataCloudAccountScope {
            defaults.set(
                metadataCloudAccountScope,
                forKey: Key.metadataCloudAccountScope
            )
        } else {
            defaults.removeObject(forKey: Key.metadataCloudAccountScope)
        }
        defaults.set(
            metadataCloudModifiedAt,
            forKey: Key.metadataCloudModifiedAt
        )
        defaults.set(
            metadataCloudModifiedBy,
            forKey: Key.metadataCloudModifiedBy
        )
        defaults.set(
            metadataCloudPendingFields.map(\.rawValue).sorted(),
            forKey: Key.metadataCloudPendingFields
        )
        defaults.set(
            metadataCloudResolutionDraftFields.map(\.rawValue).sorted(),
            forKey: Key.metadataCloudResolutionDraftFields
        )
        if let metadataCloudAccountScope,
           !defaults.bool(forKey: Key.metadataCloudBoundaryPending) {
            savePrivateMetadataEnvelope(for: metadataCloudAccountScope)
        }
    }

    private static func metadataTimestamps(
        from dictionary: [String: Any]?
    ) -> [String: TimeInterval] {
        guard let dictionary else { return [:] }
        return dictionary.reduce(into: [:]) { output, entry in
            let value: TimeInterval?
            if let number = entry.value as? NSNumber {
                value = number.doubleValue
            } else {
                value = entry.value as? TimeInterval
            }
            if let value,
               value.isFinite,
               MetadataCloudField(rawValue: entry.key) != nil {
                output[entry.key] = value
            }
        }
    }

    private static func metadataDeviceIDs(
        from dictionary: [String: Any]?
    ) -> [String: String] {
        guard let dictionary else { return [:] }
        return dictionary.reduce(into: [:]) { output, entry in
            if let value = entry.value as? String,
               !value.isEmpty,
               MetadataCloudField(rawValue: entry.key) != nil {
                output[entry.key] = value
            }
        }
    }

    private func publishMigratedIntervalIfNeeded(source: CloudIntervalSource) {
        guard let cloud else { return }
        switch source {
        case .current:
            return
        case .legacy, .absent:
            cloud.set(
                gpxUpdateIntervalSeconds,
                forKey: Key.gpxUpdateIntervalSeconds
            )
        }
    }

    private func normalizedMetadataValue(_ value: String) -> String {
        MetadataTextNormalization.singleLine(value)
    }

    nonisolated private static func currentSystemUbiquityIdentityFingerprint() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken else {
            return nil
        }
        return try? NSKeyedArchiver.archivedData(
            withRootObject: token,
            requiringSecureCoding: false
        )
    }

    private static func clampedGPXUpdateInterval(_ seconds: Int) -> Int {
        min(max(seconds, 60), 86_400)
    }

    private static func clampedContinuousRecordingDuration(
        _ seconds: Int
    ) -> Int {
        min(max(seconds, 1), 86_400)
    }

    private static func intervalSeconds(
        value: Int,
        unit: GPXUpdateIntervalUnit
    ) -> Int {
        let maximumValue = 86_400 / unit.secondsMultiplier
        let safeValue = min(max(value, 1), maximumValue)
        return clampedGPXUpdateInterval(safeValue * unit.secondsMultiplier)
    }

    private static func migratedLegacyInterval(
        value: Int,
        unit: GPXUpdateIntervalUnit
    ) -> Int {
        migratedLegacyInterval(seconds: intervalSeconds(value: value, unit: unit))
    }

    private static func migratedLegacyInterval(seconds: Int) -> Int {
        // Preserve the behavior of retired syncInterval keys. Current seconds
        // keys retain the user's exact minute or fractional-minute input.
        let cappedSeconds = min(max(seconds, 3_600), 86_400)
        return ((cappedSeconds + 3_599) / 3_600) * 3_600
    }

}
