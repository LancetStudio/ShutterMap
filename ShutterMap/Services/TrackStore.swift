import CryptoKit
import Darwin
import Foundation

@MainActor
final class TrackStore: ObservableObject {
    static let shared = TrackStore()

    struct StorageModeLaunchResolution: Equatable {
        let mode: LocationStorageMode
        let recoveredInterruptedTransition: Bool
    }

    static let storageModeTransitionMarkerFileName =
        "location-storage-mode-transition-v1"
    static let localAndICloudToICloudOnlyTransitionMarker =
        "localAndICloud->iCloudOnly"

    struct PreparedPointSnapshot: Sendable {
        let points: [LocationPoint]
        let dayTracks: [DayTrack]
        let trackIndexByDay: [Date: Int]
        let pointIndexByID: [UUID: Int]
        let pendingUploadCount: Int
        let timeZoneIdentifier: String
        let destinationWriteRevision: UInt64
    }

    struct TrackTimeZoneChange: Equatable, Sendable {
        let generation: UInt64
        let previousIdentifier: String
        let currentIdentifier: String
    }

    struct StationaryBackfillWindow: Codable, Equatable, Sendable {
        let earliest: Date
        let latest: Date

        func merged(with timestamp: Date) -> Self {
            Self(earliest: min(earliest, timestamp), latest: max(latest, timestamp))
        }

        func merged(with other: Self) -> Self {
            Self(earliest: min(earliest, other.earliest), latest: max(latest, other.latest))
        }
    }

    private struct RemoteMergePlan: Sendable {
        let upserts: [LocationPoint]
        let deletions: Set<UUID>
        let reconciliationIDs: Set<UUID>
        let preparedSnapshot: PreparedPointSnapshot?
    }

    private struct RemotePersistencePlan: Sendable {
        let upserts: [LocationPoint]
        let deletions: Set<UUID>
        let expectations: [UUID: LocationPointRowExpectation]
        let knownRemoteRecordIDs: Set<UUID>
    }

    enum AccountBindingOutcome: Equatable {
        case unchanged
        case resumedAccount
        case firstBinding
        case firstBindingWithQuarantinedLegacyCache
        case switchedAccount
    }

    enum AccountScopeError: LocalizedError {
        case changed
        case concurrentLocalMutation
        case localReplicaChanged
        case localCacheUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .changed:
                L10n.text("iCloud 账户已变化，已停止本次同步")
            case .concurrentLocalMutation:
                L10n.text("同步期间记录了新的本机地点，将自动重试")
            case .localReplicaChanged:
                L10n.text("本机地点已更新，将自动重新同步")
            case .localCacheUnavailable(let message):
                L10n.format("本地地点缓存不可用：%@", message)
            }
        }
    }

    enum PointImportError: LocalizedError {
        case storageUnavailable(String)
        case contextChanged

        var errorDescription: String? {
            switch self {
            case .storageUnavailable(let message):
                L10n.format("无法导入地点：%@", message)
            case .contextChanged:
                L10n.text("地点存储已变化，请重新导入 GPX。")
            }
        }
    }

    struct PointImportContext: Equatable {
        fileprivate let storeIdentifier: ObjectIdentifier
        fileprivate let generation: UInt64
    }

    var pointImportContext: PointImportContext {
        PointImportContext(
            storeIdentifier: ObjectIdentifier(self),
            generation: historyContextGeneration
        )
    }

    @Published private(set) var points: [LocationPoint] = []
    @Published private(set) var persistenceError: String?
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var trackTimeZoneChange: TrackTimeZoneChange?

    private enum Key {
        static let activeCloudAccountScope = "trackStoreActiveCloudAccountScope"
        static let cloudChangeToken = "cloudkit.location-zone-change-token.v2"
        static let legacyCloudMigration = "cloudkit.default-zone-migration.v2"
        static let cloudZoneEstablished = "cloudkit.location-zone-established.v2"
        static let skipLegacyDefaultZoneImportOnRecovery =
            "cloudkit.skip-legacy-default-zone-import-on-recovery.v1"
        static let legacyJSONMigration = "local.legacy-json-migration.v2"
        static let localReplicaGeneration = "local.replica-generation.v1"
        static let pendingStationaryBackfillWindow = "local.pending-stationary-backfill-window.v1"
    }

    private let baseURL: URL
    private var fileURL: URL {
        didSet {
            if fileURL != oldValue { historyContextGeneration &+= 1 }
        }
    }
    private let defaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let calendarProvider: () -> Calendar
    private var calendar: Calendar {
        let source = calendarProvider()
        var snapshot = Calendar(identifier: source.identifier)
        snapshot.locale = source.locale
        snapshot.timeZone = source.timeZone
        snapshot.firstWeekday = source.firstWeekday
        snapshot.minimumDaysInFirstWeek = source.minimumDaysInFirstWeek
        return snapshot
    }
    private var cachedDayTracks: [DayTrack] = []
    private var cachedTrackIndexByDay: [Date: Int] = [:]
    private var pointIndexByID: [UUID: Int] = [:]
    private var cachedLastPoint: LocationPoint?
    private var cachedHasPendingUpload = false
    private var cachedPendingUploadCount = 0
    private var indexedTimeZoneIdentifier = ""
    private var pendingTrackTimeZoneChange: TrackTimeZoneChange?
    private var trackTimeZoneChangeGeneration: UInt64 = 0
    private var systemTimeZoneObserver: NSObjectProtocol?
    private var persistenceIsBlocked = false
    private var deferredInitialLocalLoadTask: Task<Void, Never>?
    private var currentDatabase: LocationPointDatabase?
    private var inFlightAccountPreloads: [String: Task<PreparedPointSnapshot?, Error>] = [:]
    private var destinationWriteRevision: UInt64 = 0
    private var historyReadyObservers: [UUID: ([LocationPoint]) -> Void] = [:]

    @discardableResult
    func addHistoryReadyObserver(
        _ observer: @escaping ([LocationPoint]) -> Void
    ) -> UUID {
        let token = UUID()
        historyReadyObservers[token] = observer
        return token
    }

    func removeHistoryReadyObserver(_ token: UUID) {
        historyReadyObservers.removeValue(forKey: token)
    }

    private func notifyHistoryReadyObservers(
        mergedPreReadyObservations: [LocationPoint]
    ) {
        for observer in historyReadyObservers.values {
            observer(mergedPreReadyObservations)
        }
    }
    private(set) var changeRevision: UInt64 = 0
    // A round trip to the same account or mode still invalidates work that
    // started against the previous history. Ordinary point updates do not.
    private var historyContextGeneration: UInt64 = 0
    var locationCaptureHistoryGeneration: UInt64 { historyContextGeneration }
    private(set) var activeCloudAccountScope: String? {
        didSet {
            if activeCloudAccountScope != oldValue { historyContextGeneration &+= 1 }
        }
    }
    private var remoteMergeInProgressCount = 0
    private var completedFullSnapshotScopeForGPX: String?
    var isPersistenceBlocked: Bool { persistenceIsBlocked }
    var isRemoteMergeInProgress: Bool { remoteMergeInProgressCount > 0 }
    var hasCompleteHistoryForGPX: Bool {
        guard !persistenceIsBlocked else { return false }
        return (!isLoadingHistory && storageMode.retainsLocalCopy
            && (storageMode == .localOnly || activeCloudAccountScope != nil))
            || (activeCloudAccountScope != nil
                && completedFullSnapshotScopeForGPX == activeCloudAccountScope)
    }

    private var gpxJournalScope: String? {
        storageMode == .localOnly ? "local" : activeCloudAccountScope
    }

    // Local-only history explicitly entering iCloud carries its unfinished
    // file work through the same staging generation as its points. This scope
    // is never exposed for export before CloudKit proves that generation's owner.
    nonisolated private static let stagingGPXJournalScope = "staging"

    func pendingGPXMutationJournal() throws -> (scope: String, entries: [PendingGPXMutation])? {
        guard let scope = gpxJournalScope else { return nil }
        return (scope, try database(for: fileURL).pendingGPXMutations(accountScope: scope))
    }

    func acknowledgeGPXMutationJournal(
        scope: String,
        sequences: Set<Int64>
    ) throws {
        guard gpxJournalScope == scope else { throw AccountScopeError.changed }
        try database(for: fileURL).acknowledgeGPXMutations(
            accountScope: scope,
            sequences: sequences
        )
    }
    private var lastKnownCloudAccountScope: String?
    private(set) var storageMode: LocationStorageMode {
        didSet {
            if storageMode != oldValue { historyContextGeneration &+= 1 }
        }
    }
    private static let maximumConcurrentRemoteMergeRetries = 8

    static func storageModeLaunchResolution(
        configuredRawValue: String?,
        transitionMarker: String?
    ) -> StorageModeLaunchResolution {
        let configuredMode = configuredRawValue
            .flatMap(LocationStorageMode.init(rawValue:))
            ?? .defaultValue
        guard transitionMarker == localAndICloudToICloudOnlyTransitionMarker,
              configuredMode == .localAndICloud || configuredMode == .iCloudOnly else {
            return StorageModeLaunchResolution(
                mode: configuredMode,
                recoveredInterruptedTransition: false
            )
        }
        return StorageModeLaunchResolution(
            mode: .iCloudOnly,
            recoveredInterruptedTransition: true
        )
    }

    #if DEBUG
    /// Deterministic seam for exercising the narrow interval between planning
    /// a remote merge and committing its compare-and-swap batches.
    var remoteMergeBeforeBatchApplyForTesting: (() -> Void)?

    func setPersistenceErrorForTesting(_ message: String?) {
        persistenceError = message
    }
    #endif

    private convenience init() {
        let applicationSupportRoot = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first
        ?? FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first
        ?? FileManager.default.temporaryDirectory
        self.init(
            storageDirectory: Self.migratedStorageDirectory(
                applicationSupportRoot: applicationSupportRoot
            ),
            defaults: .standard,
            deferInitialLocalLoad: true,
            systemTimeZoneNotificationCenter: .default
        )
    }

    static func migratedStorageDirectory(
        applicationSupportRoot: URL,
        fileManager: FileManager = .default
    ) -> URL {
        let destination = applicationSupportRoot.appendingPathComponent(
            AppIdentity.storageFolderName,
            isDirectory: true
        )
        let legacy = applicationSupportRoot.appendingPathComponent(
            "ShutterMap",
            isDirectory: true
        )
        let completionMarker = destination.appendingPathComponent(
            ".storage-migration-complete-v2"
        )

        guard fileManager.fileExists(atPath: legacy.path) else {
            try? fileManager.createDirectory(
                at: destination,
                withIntermediateDirectories: true
            )
            return destination
        }

        if fileManager.fileExists(atPath: completionMarker.path) {
            return destination
        }

        if !fileManager.fileExists(atPath: destination.path) {
            do {
                try fileManager.moveItem(at: legacy, to: destination)
                _ = fileManager.createFile(
                    atPath: completionMarker.path,
                    contents: Data([1])
                )
                return destination
            } catch {
                // Fall through to the item-by-item recovery path. Existing
                // data remains at the legacy URL until each item is durable in
                // the target storage directory.
            }
        }

        do {
            try fileManager.createDirectory(
                at: destination,
                withIntermediateDirectories: true
            )
            let legacyItems = try fileManager.contentsOfDirectory(
                at: legacy,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            for source in legacyItems {
                let target = destination.appendingPathComponent(
                    source.lastPathComponent,
                    isDirectory: false
                )
                if fileManager.fileExists(atPath: target.path) {
                    // This is either an interrupted copy or a genuinely newer
                    // destination. Never guess which SQLite/WAL group wins.
                    // Continue using the complete legacy directory instead.
                    return legacy
                }
                // Copy first so a failure halfway through a SQLite/WAL group
                // cannot strand the only complete store across two folders.
                try fileManager.copyItem(at: source, to: target)
            }
            guard fileManager.createFile(
                atPath: completionMarker.path,
                contents: Data([1])
            ) else {
                return legacy
            }
            // The source is removed only after the entire destination and its
            // completion marker are durable. Failure leaves a harmless backup.
            try? fileManager.removeItem(at: legacy)
            return destination
        } catch {
            // Never strand a user's only cache behind a failed directory
            // migration. A later launch retries the move.
            return legacy
        }
    }

    convenience init(storageDirectory: URL, defaults: UserDefaults) {
        self.init(
            storageDirectory: storageDirectory,
            defaults: defaults,
            deferInitialLocalLoad: false
        )
    }

    init(
        storageDirectory: URL,
        defaults: UserDefaults,
        deferInitialLocalLoad: Bool,
        calendarProvider: @escaping () -> Calendar = {
            Calendar.autoupdatingCurrent
        },
        systemTimeZoneNotificationCenter: NotificationCenter? = nil
    ) {
        let storageBaseURL = storageDirectory
        baseURL = storageBaseURL
        try? FileManager.default.createDirectory(at: storageBaseURL, withIntermediateDirectories: true)
        self.defaults = defaults
        self.calendarProvider = calendarProvider

        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let storageModeTransitionMarkerURL = storageBaseURL.appendingPathComponent(
            Self.storageModeTransitionMarkerFileName,
            isDirectory: false
        )
        let transitionMarker = try? String(
            contentsOf: storageModeTransitionMarkerURL,
            encoding: .utf8
        )
        let launchResolution = Self.storageModeLaunchResolution(
            configuredRawValue: defaults.string(
                forKey: LocationStorageMode.defaultsKey
            ),
            transitionMarker: transitionMarker
        )
        storageMode = launchResolution.mode
        if launchResolution.recoveredInterruptedTransition {
            // A local+cloud -> iCloud-only switch compacts the scoped replica.
            // If the process stopped after that SQLite transaction but before
            // AppSettings saved the new mode, retaining the old mode would also
            // retain its change token and skip the full replay needed to rebuild
            // local history. Commit the prepared transition forward instead.
            defaults.set(
                storageMode.rawValue,
                forKey: LocationStorageMode.defaultsKey
            )
            if defaults.synchronize() {
                try? FileManager.default.removeItem(
                    at: storageModeTransitionMarkerURL
                )
            }
        } else if transitionMarker != nil {
            // A marker paired with local-only (or an unknown payload) is stale,
            // not authorization to change the user's current storage choice.
            try? FileManager.default.removeItem(at: storageModeTransitionMarkerURL)
        }

        let savedScope = defaults.string(forKey: Key.activeCloudAccountScope)
            .flatMap { Self.isValidAccountScope($0) ? $0 : nil }
        lastKnownCloudAccountScope = savedScope
        activeCloudAccountScope = nil
        var deferredLocalURL: URL?
        if storageMode == .localOnly {
            fileURL = storageBaseURL.appendingPathComponent("locations-local.sqlite")
            if deferInitialLocalLoad {
                points = []
                isLoadingHistory = true
                deferredLocalURL = fileURL
            } else {
                do {
                    points = try readPoints(from: fileURL)
                } catch {
                    // Never interpret a damaged history as an empty one. Otherwise
                    // the next location would replace the user's recoverable file.
                    points = []
                    persistenceIsBlocked = true
                    persistenceError = L10n.format(
                        "读取本地轨迹失败，原文件已保留：%@",
                        error.localizedDescription
                    )
                }
            }
        } else if savedScope == nil,
                  !Self.hasAnyEstablishedCloudAccountStore(in: storageBaseURL) {
            // Brand-new installation that has never bound to any iCloud account
            // (including unsigned GitHub builds or offline first launch).
            // Reuse a single pre-account staging database so imported GPX files
            // and recorded points survive restarts without risking cross-account
            // mixing once an account is bound.
            let initialURL = storageBaseURL.appendingPathComponent(
                Self.initialUnboundStagingFilename
            )
            fileURL = initialURL
            if FileManager.default.fileExists(atPath: initialURL.path)
                || LocationPointDatabase.hasPendingRecoveryArtifacts(for: initialURL) {
                do {
                    points = try readPoints(from: initialURL)
                } catch {
                    points = []
                    persistenceIsBlocked = true
                    persistenceError = L10n.format(
                        "读取本地轨迹失败，原文件已保留：%@",
                        error.localizedDescription
                    )
                }
            } else {
                points = []
            }
        } else {
            // Never trust the previous process's account at launch. Until
            // CloudKit resolves the current identity, all new locations go into
            // a fresh per-process staging file.
            fileURL = Self.makeStagingFileURL(
                in: storageBaseURL,
                accountScopeHint: savedScope
            )
            points = []
        }
        points = StationaryCarryForwardPolicy.canonicalized(
            points.filter(\.canBeWrittenToGPX)
        )
        let initialCalendar = calendar
        indexedTimeZoneIdentifier = initialCalendar.timeZone.identifier
        rebuildTrackIndex(using: initialCalendar)
        if let systemTimeZoneNotificationCenter {
            systemTimeZoneObserver = systemTimeZoneNotificationCenter.addObserver(
                forName: .NSSystemTimeZoneDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = self?.refreshTrackIndexForCurrentTimeZone()
                }
            }
        }
        if let deferredLocalURL {
            deferredInitialLocalLoadTask = Task { [weak self] in
                await self?.finishDeferredLocalLoad(from: deferredLocalURL)
            }
        }
    }

    func awaitInitialLocalLoadIfNeeded() async {
        await deferredInitialLocalLoadTask?.value
    }

    private func finishDeferredLocalLoad(from url: URL) async {
        let expectedResetGeneration = historyContextGeneration
        let groupingCalendar = calendar
        defer {
            isLoadingHistory = false
            deferredInitialLocalLoadTask = nil
        }
        do {
            let prepared = try await Task.detached(priority: .userInitiated) {
                let loaded = try Self.loadLocalHistoryAndMigrateIfNeeded(from: url)
                return Self.prepareSnapshot(
                    for: loaded,
                    calendar: groupingCalendar
                )
            }.value
            guard storageMode == .localOnly,
                  fileURL.standardizedFileURL == url.standardizedFileURL,
                  historyContextGeneration == expectedResetGeneration else {
                return
            }
            // Include points recorded while the background snapshot was being
            // read. UUID merging keeps this restart-safe and idempotent.
            let preReadyLocalObservations = points.filter(\.source.isLocalDeviceObservation)
            if points.isEmpty {
                applyPreparedSnapshot(prepared)
            } else {
                // A location may arrive while the retained JSON is being
                // migrated. Rewrite the one-time merged snapshot so a
                // stationary duplicate spanning the old history and the live
                // delta cannot leave SQLite ahead of canonical memory.
                let merged = StationaryCarryForwardPolicy.canonicalized(
                    Self.mergedLocal(prepared.points + points)
                )
                try database(for: url).replaceAll(with: merged)
                replacePublishedPoints(merged)
            }
            persistenceError = nil
            isLoadingHistory = false
            deferredInitialLocalLoadTask = nil
            notifyHistoryReadyObservers(
                mergedPreReadyObservations: preReadyLocalObservations
            )
        } catch {
            guard storageMode == .localOnly,
                  fileURL.standardizedFileURL == url.standardizedFileURL else {
                return
            }
            persistenceIsBlocked = true
            persistenceError = L10n.format(
                "读取本地轨迹失败，原文件已保留：%@",
                error.localizedDescription
            )
        }
    }

    static func accountScopeIdentifier(
        containerIdentifier: String,
        userRecordName: String,
        cloudEnvironment: String = "production"
    ) -> String {
        let input = Data(
            "\(containerIdentifier)\u{0}\(userRecordName)\u{0}\(cloudEnvironment)".utf8
        )
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    static func legacyAccountScopeIdentifier(
        containerIdentifier: String,
        userRecordName: String
    ) -> String {
        let input = Data("\(containerIdentifier)\u{0}\(userRecordName)".utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    func bind(
        toCloudAccountScope newScope: String,
        legacyCloudAccountScope: String? = nil,
        verifiedRemoteRecordIDs: Set<UUID> = [],
        preloadedAccountSnapshot: PreparedPointSnapshot? = nil
    ) throws -> AccountBindingOutcome {
        guard storageMode.usesICloud,
              Self.isValidAccountScope(newScope) else {
            throw AccountScopeError.changed
        }
        guard activeCloudAccountScope != newScope else {
            return .unchanged
        }

        let previousScope = lastKnownCloudAccountScope
        let destination = scopedFileURL(for: newScope)
        if preloadedAccountSnapshot == nil,
           !FileManager.default.fileExists(atPath: destination.path),
           let legacyCloudAccountScope,
           Self.isValidAccountScope(legacyCloudAccountScope),
           legacyCloudAccountScope != newScope {
            let legacyScopedURL = scopedFileURL(for: legacyCloudAccountScope)
            let legacyScopedJSON = legacyScopedURL
                .deletingPathExtension()
                .appendingPathExtension("json")
            let legacySourceURL = FileManager.default.fileExists(atPath: legacyScopedURL.path)
                ? legacyScopedURL
                : legacyScopedJSON
            if FileManager.default.fileExists(atPath: legacySourceURL.path) {
                // The old namespace did not distinguish Development from
                // Production. Only the production client supplies this legacy
                // scope, and the source remains as a recovery copy.
                let legacyScopedPoints = try readPoints(from: legacySourceURL)
                try writeAndReport(
                    pointsForLocalPersistence(legacyScopedPoints),
                    to: destination
                )
            }
        }
        let stagedPoints: [LocationPoint]
        let stagedFileURL: URL?
        if activeCloudAccountScope == nil {
            // Once CloudKit has proved the current account, claim this
            // process's staging generation for that scope before touching the
            // destination. If the process stops after either this rename or
            // the later destination write, the next launch can recover the
            // same generation only into this account.
            stagedFileURL = try claimCurrentStaging(for: newScope)
            stagedPoints = points
        } else {
            stagedFileURL = nil
            stagedPoints = []
        }
        let destinationExistsOnDisk = FileManager.default.fileExists(atPath: destination.path)
        var accountPointsNeedWrite = false
        let reusablePreloadedSnapshot: PreparedPointSnapshot?
        var accountPoints: [LocationPoint]
        if let preloadedAccountSnapshot,
           preloadedAccountSnapshot.destinationWriteRevision == destinationWriteRevision {
            accountPoints = preloadedAccountSnapshot.points
            reusablePreloadedSnapshot = preloadedAccountSnapshot
            if !destinationExistsOnDisk {
                accountPointsNeedWrite = true
            }
        } else {
            accountPoints = try readPoints(from: destination)
            reusablePreloadedSnapshot = nil
        }

        var historicalStagingFileURLs = try recoverableStagingFileURLs(
            matching: newScope,
            excluding: stagedFileURL
        )
        if let legacyCloudAccountScope,
           Self.isValidAccountScope(legacyCloudAccountScope),
           legacyCloudAccountScope != newScope {
            historicalStagingFileURLs.append(contentsOf: try recoverableStagingFileURLs(
                matching: legacyCloudAccountScope,
                excluding: stagedFileURL
            ))
            historicalStagingFileURLs = Dictionary(
                uniqueKeysWithValues: historicalStagingFileURLs.map {
                    ($0.standardizedFileURL.path, $0)
                }
            ).values.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        var recoveredStagingPoints: [LocationPoint] = []
        var recoveredStagingFileURLs: [URL] = []
        var recoveredStagingGPXChanges = try stagedFileURL.map {
            try gpxMutationChanges(from: $0, accountScope: Self.stagingGPXJournalScope)
        } ?? []
        var mergedStagingBackfillWindow: StationaryBackfillWindow? = stagedFileURL.flatMap {
            readPendingStationaryBackfillWindow(from: $0)
        }
        for historicalURL in historicalStagingFileURLs {
            do {
                let recoveredPoints = try readPoints(from: historicalURL)
                let recoveredGPXChanges = try gpxMutationChanges(
                    from: historicalURL,
                    accountScope: Self.stagingGPXJournalScope
                )
                if let historicalWindow = readPendingStationaryBackfillWindow(from: historicalURL) {
                    mergedStagingBackfillWindow = mergedStagingBackfillWindow?.merged(with: historicalWindow)
                        ?? historicalWindow
                }
                recoveredStagingPoints.append(contentsOf: recoveredPoints)
                recoveredStagingGPXChanges.append(contentsOf: recoveredGPXChanges)
                recoveredStagingFileURLs.append(historicalURL)
            } catch {
                // A migrated staging generation deliberately retains its JSON
                // source. If the SQLite successor is damaged and has no usable
                // rolling backup, recover the same generation from that source
                // instead of letting the preferred extension hide it forever.
                let recoveryJSON = historicalURL
                    .deletingPathExtension()
                    .appendingPathExtension("json")
                if historicalURL.pathExtension == "sqlite",
                   FileManager.default.fileExists(atPath: recoveryJSON.path),
                   let recovered = try? readPoints(from: recoveryJSON) {
                    recoveredStagingPoints.append(contentsOf: recovered)
                    // Do not clean up either representation. The JSON is a
                    // trustworthy fallback, but it is not proof that a damaged
                    // newer SQLite generation contains no additional points.
                    // Re-merging the UUID-keyed fallback is idempotent; deleting
                    // the unreadable group would not be recoverable.
                    continue
                }
                // A malformed matching file is not proof that its contents
                // are safe to discard. Leave it untouched as a quarantine.
                continue
            }
        }

        var quarantinedLegacyCache = false

        // Version 1 used one unscoped locations.json file and didn't persist
        // the CloudKit account identity. Migrate it only when a previously
        // acknowledged local record is also present in the current account.
        // Otherwise keep locations.json untouched as a quarantine: assigning
        // an unproven pending point to the current account could leak an old
        // account's location after an account switch followed by an upgrade.
        if previousScope == nil,
           FileManager.default.fileExists(atPath: legacyFileURL.path) {
            let legacyPoints: [LocationPoint]
            do {
                legacyPoints = try readPoints(from: legacyFileURL)
            } catch {
                throw AccountScopeError.localCacheUnavailable(error.localizedDescription)
            }
            let legacyBelongsToCurrentAccount = legacyPoints.isEmpty || legacyPoints.contains {
                !$0.needsUpload && verifiedRemoteRecordIDs.contains($0.id)
            }
            if legacyBelongsToCurrentAccount {
                accountPoints = Self.mergedLocal(
                    accountPoints + legacyPoints
                )
                accountPointsNeedWrite = true
            } else {
                quarantinedLegacyCache = true
            }
        }

        // Historical staging is recoverable only when its creation-time
        // account hint matches the identity CloudKit just resolved. Unbound,
        // old-format, malformed, and other-account staging stays quarantined.
        let stagingAdditions = recoveredStagingPoints + stagedPoints
        let mergedPoints = StationaryCarryForwardPolicy.canonicalized(
            stagingAdditions.isEmpty
            ? accountPoints
            : Self.mergedLocal(accountPoints + stagingAdditions)
        )
        let existingDestinationBackfillWindow = destinationExistsOnDisk
            ? readPendingStationaryBackfillWindow(from: destination)
            : nil
        let finalBackfillWindow: StationaryBackfillWindow?
        switch (existingDestinationBackfillWindow, mergedStagingBackfillWindow) {
        case let (existing?, staged?):
            finalBackfillWindow = existing.merged(with: staged)
        case let (existing?, nil):
            finalBackfillWindow = existing
        case let (nil, staged?):
            finalBackfillWindow = staged
        case (nil, nil):
            finalBackfillWindow = nil
        }
        let backfillWindowChanged = finalBackfillWindow != existingDestinationBackfillWindow
        let backfillWindowStateUpdate: (key: String, value: Data?)? = backfillWindowChanged
            ? (Key.pendingStationaryBackfillWindow, Self.encodeBackfillWindow(finalBackfillWindow))
            : nil
        if accountPointsNeedWrite || !stagingAdditions.isEmpty
            || !recoveredStagingGPXChanges.isEmpty
            || backfillWindowChanged {
            let beforeByID = Dictionary(
                uniqueKeysWithValues: accountPoints.map { ($0.id, $0) }
            )
            let afterByID = Dictionary(
                uniqueKeysWithValues: mergedPoints.map { ($0.id, $0) }
            )
            var stagingGPXChanges = recoveredStagingGPXChanges
            for id in Set(stagingAdditions.map(\.id)) {
                guard let current = afterByID[id],
                      current.canBeWrittenToGPX,
                      beforeByID[id] != current else { continue }
                stagingGPXChanges.append(.init(timestamp: current.timestamp))
                if let previous = beforeByID[id],
                   GPXExporter.semanticPointPayloads([previous])
                    != GPXExporter.semanticPointPayloads([current]) {
                    stagingGPXChanges.append(.init(
                        timestamp: previous.timestamp,
                        supersededID: previous.id,
                        supersededPayload: GPXExporter
                            .semanticPointPayloads([previous]).first
                    ))
                }
            }
            try writeAndReport(
                pointsForLocalPersistence(mergedPoints),
                to: destination,
                stateUpdate: backfillWindowStateUpdate,
                gpxMutationAccountScope: newScope,
                gpxMutationChanges: Self.compactedGPXJournalChanges(
                    stagingGPXChanges
                ),
                deduplicatingGPXMutations: true
            )
        }

        // Delete the now-merged staging replicas before publishing the new
        // binding. A failed cleanup is retryable and must not be hidden behind
        // an apparently successful account switch.
        if let stagedFileURL,
           stagedFileURL != destination,
           stagedFileURL != legacyFileURL {
            try removeStorage(at: stagedFileURL)
        }
        for historicalURL in recoveredStagingFileURLs
        where historicalURL != destination && historicalURL != legacyFileURL {
            try removeStorage(at: historicalURL)
        }
        removeAbandonedMigrationReplicas(for: newScope)

        let accountPointIDsBeforeBind = Set(accountPoints.map(\.id))
        let newlyMergedStagedLocalObservations = stagingAdditions.filter {
            $0.source.isLocalDeviceObservation
                && !accountPointIDsBeforeBind.contains($0.id)
        }
        // Freeze any pre-existing legacy track account scope before overwriting
        // it so unbound legacy private metadata can never be misattributed to a
        // newly bound CloudKit account after a cold background location bind.
        AppSettings.freezeLegacyMetadataMigrationScopeIfNeeded(in: defaults)
        defaults.set(newScope, forKey: Key.activeCloudAccountScope)
        lastKnownCloudAccountScope = newScope
        activeCloudAccountScope = newScope
        destinationWriteRevision &+= 1
        completedFullSnapshotScopeForGPX = nil
        fileURL = destination
        currentDatabase = nil
        if stagingAdditions.isEmpty,
           !accountPointsNeedWrite,
           let reusablePreloadedSnapshot {
            applyPreparedSnapshot(reusablePreloadedSnapshot)
        } else {
            replacePublishedPoints(mergedPoints)
        }
        persistenceError = nil
        persistenceIsBlocked = false
        notifyHistoryReadyObservers(
            mergedPreReadyObservations: newlyMergedStagedLocalObservations
        )

        if previousScope == nil {
            return quarantinedLegacyCache
                ? .firstBindingWithQuarantinedLegacyCache
                : .firstBinding
        }
        return previousScope == newScope ? .resumedAccount : .switchedAccount
    }

    func preloadAccountPointsForBinding(
        accountScope: String,
        legacyAccountScope: String? = nil
    ) async throws -> PreparedPointSnapshot? {
        guard Self.isValidAccountScope(accountScope) else {
            throw AccountScopeError.changed
        }
        if let existingTask = inFlightAccountPreloads[accountScope] {
            return try await existingTask.value
        }
        let url = scopedFileURL(for: accountScope)
        let newScopedJSON = url.deletingPathExtension().appendingPathExtension("json")
        let sourceURL: URL
        let shouldCreateEnvironmentReplica: Bool
        if FileManager.default.fileExists(atPath: url.path)
            || FileManager.default.fileExists(atPath: newScopedJSON.path) {
            sourceURL = url
            shouldCreateEnvironmentReplica = false
        } else if let legacyAccountScope,
                  Self.isValidAccountScope(legacyAccountScope),
                  legacyAccountScope != accountScope {
            let legacySQLite = scopedFileURL(for: legacyAccountScope)
            let legacyJSON = legacySQLite
                .deletingPathExtension()
                .appendingPathExtension("json")
            if FileManager.default.fileExists(atPath: legacySQLite.path) {
                sourceURL = legacySQLite
            } else if FileManager.default.fileExists(atPath: legacyJSON.path) {
                sourceURL = legacyJSON
            } else {
                return nil
            }
            shouldCreateEnvironmentReplica = true
        } else {
            return nil
        }
        // A multi-year SQLite read and sort must not monopolize MainActor while
        // the settings or map UI is appearing. Coalesce concurrent preloads for
        // the same scope and publish migrated environment replicas via an atomic
        // non-overwriting link so a second writer can never erase newer rows.
        let groupingCalendar = calendar
        let capturedWriteRevision = destinationWriteRevision
        let task = Task.detached(priority: .userInitiated) { () throws -> PreparedPointSnapshot? in
            let loaded: [LocationPoint]
            if sourceURL.pathExtension == "sqlite" {
                loaded = try Self.loadLocalHistoryAndMigrateIfNeeded(from: sourceURL)
            } else {
                loaded = try Self.decodeLegacyJSONPoints(from: sourceURL)
            }
            let canonicalLoaded = StationaryCarryForwardPolicy.canonicalized(loaded)
            if shouldCreateEnvironmentReplica {
                let tempURL = url.deletingLastPathComponent()
                    .appendingPathComponent("locations-migrating-\(accountScope)-\(UUID().uuidString).sqlite")
                defer {
                    for suffix in ["", "-wal", "-shm"] {
                        try? FileManager.default.removeItem(atPath: tempURL.path + suffix)
                    }
                }
                let tempDatabase = try LocationPointDatabase(
                    url: tempURL,
                    enablesRollingBackups: false
                )
                try tempDatabase.replaceAll(with: canonicalLoaded)
                guard try tempDatabase.loadAll() == canonicalLoaded else {
                    throw AccountScopeError.localCacheUnavailable(
                        L10n.text("无法验证已保存的地点")
                    )
                }
                let maintenanceLease = try tempDatabase.checkpointAndCloseForMove()
                defer { maintenanceLease.finish() }
                if Darwin.link(tempURL.path, url.path) != 0 {
                    let linkError = errno
                    if linkError == EEXIST {
                        let existing = try Self.loadLocalHistoryAndMigrateIfNeeded(from: url)
                        return Self.prepareSnapshot(
                            for: existing,
                            calendar: groupingCalendar,
                            destinationWriteRevision: capturedWriteRevision
                        )
                    }
                    throw AccountScopeError.localCacheUnavailable(
                        POSIXError(POSIXErrorCode(rawValue: linkError) ?? .EIO).localizedDescription
                    )
                }
            }
            return Self.prepareSnapshot(
                for: canonicalLoaded,
                calendar: groupingCalendar,
                destinationWriteRevision: capturedWriteRevision
            )
        }
        inFlightAccountPreloads[accountScope] = task
        defer {
            inFlightAccountPreloads.removeValue(forKey: accountScope)
        }
        return try await task.value
    }

    var requiresLegacyAccountVerification: Bool {
        storageMode.usesICloud
            && lastKnownCloudAccountScope == nil
            && FileManager.default.fileExists(atPath: legacyFileURL.path)
    }

    // Called synchronously from CKAccountChanged handling. Any points written
    // before the notification remain in their old account/scoped staging file;
    // only points recorded after this call can join the next resolved account.
    func suspendCloudAccountBinding() {
        guard storageMode.usesICloud else { return }
        activeCloudAccountScope = nil
        completedFullSnapshotScopeForGPX = nil
        currentDatabase = nil
        fileURL = Self.makeStagingFileURL(
            in: baseURL,
            accountScopeHint: nil
        )
        replacePublishedPoints([])
        persistenceError = nil
        persistenceIsBlocked = false
    }

    func isBound(toCloudAccountScope scope: String) -> Bool {
        activeCloudAccountScope == scope
    }

    var dayTracks: [DayTrack] {
        ensureTrackIndexUsesCurrentTimeZone()
        return cachedDayTracks
    }

    var todayPoints: [LocationPoint] {
        todayTrack?.points ?? []
    }

    var todayTrack: DayTrack? {
        dayTrack(containing: Date())
    }

    func dayTrack(containing date: Date) -> DayTrack? {
        let currentCalendar = calendar
        ensureTrackIndexUsesCurrentTimeZone(using: currentCalendar)
        let day = currentCalendar.startOfDay(for: date)
        return cachedTrackIndexByDay[day].map { cachedDayTracks[$0] }
    }

    func point(withID id: UUID) -> LocationPoint? {
        pointIndexByID[id].map { points[$0] }
    }

    var lastPoint: LocationPoint? {
        cachedLastPoint
    }

    /// Imported/synced future points remain valid history, but must never be
    /// a lower time bound for a current passive location callback.
    func latestPoint(notAfter date: Date) -> LocationPoint? {
        latestPointIndex(notAfter: date).map { points[$0] }
    }

    /// Returns the newest persisted point strictly before `date` so deferred
    /// stationary catch-up can find the predecessor of an already-saved fix.
    func latestPoint(before date: Date) -> LocationPoint? {
        guard date.timeIntervalSince1970.isFinite else { return nil }
        let index = lowerBound(for: date)
        return index > points.startIndex ? points[index - 1] : nil
    }

    /// A passive delivery must be compared with observed history, rather than a
    /// later timestamp inferred by stationary carry-forward.
    func latestObservedPoint(notAfter date: Date) -> LocationPoint? {
        guard let latestIndex = latestPointIndex(notAfter: date) else { return nil }
        for index in stride(from: latestIndex, through: points.startIndex, by: -1) {
            if points[index].source != .stationaryInterval { return points[index] }
        }
        return nil
    }

    /// Returns the newest locally recorded observation on this device,
    /// excluding synthetic stationary intervals, imported GPX tracks, and
    /// foreign cloud-only rows so local geofencing and daily anchors track
    /// actual iPhone movement.
    func latestLocallyCapturedPoint(notAfter date: Date) -> LocationPoint? {
        guard let latestIndex = latestPointIndex(notAfter: date) else { return nil }
        for index in stride(from: latestIndex, through: points.startIndex, by: -1) {
            if points[index].source.isLocalDeviceObservation { return points[index] }
        }
        return nil
    }

    private func latestPointIndex(notAfter date: Date) -> Int? {
        guard date.timeIntervalSince1970.isFinite else { return nil }
        let end = upperBound(for: date)
        return end > points.startIndex ? end - 1 : nil
    }

    var hasPendingUpload: Bool {
        cachedHasPendingUpload
    }

    func points(on date: Date) -> [LocationPoint] {
        dayTrack(containing: date)?.points ?? []
    }

    private func ensureTrackIndexUsesCurrentTimeZone() {
        ensureTrackIndexUsesCurrentTimeZone(using: calendar)
    }

    private func ensureTrackIndexUsesCurrentTimeZone(
        using currentCalendar: Calendar
    ) {
        guard stageTrackTimeZoneChangeIfNeeded(using: currentCalendar) else {
            return
        }
        rebuildTrackIndex(using: currentCalendar)
    }

    @discardableResult
    func refreshTrackIndexForCurrentTimeZone() -> TrackTimeZoneChange? {
        let currentCalendar = calendar
        if stageTrackTimeZoneChangeIfNeeded(using: currentCalendar) {
            rebuildTrackIndex(using: currentCalendar)
        }
        return publishPendingTrackTimeZoneChangeIfNeeded()
    }

    private func stageTrackTimeZoneChangeIfNeeded(
        using currentCalendar: Calendar
    ) -> Bool {
        stageTrackTimeZoneChangeIfNeeded(
            to: currentCalendar.timeZone.identifier
        )
    }

    private func stageTrackTimeZoneChangeIfNeeded(
        to currentIdentifier: String
    ) -> Bool {
        guard indexedTimeZoneIdentifier != currentIdentifier else {
            return false
        }
        trackTimeZoneChangeGeneration &+= 1
        pendingTrackTimeZoneChange = TrackTimeZoneChange(
            generation: trackTimeZoneChangeGeneration,
            previousIdentifier: pendingTrackTimeZoneChange?.previousIdentifier
                ?? indexedTimeZoneIdentifier,
            currentIdentifier: currentIdentifier
        )
        return true
    }

    @discardableResult
    private func publishPendingTrackTimeZoneChangeIfNeeded()
        -> TrackTimeZoneChange? {
        guard let change = pendingTrackTimeZoneChange else { return nil }
        pendingTrackTimeZoneChange = nil
        trackTimeZoneChange = change
        return change
    }

    private func rebuildTrackIndex(using groupingCalendar: Calendar) {
        let grouped = Dictionary(grouping: points) {
            groupingCalendar.startOfDay(for: $0.timestamp)
        }
        cachedDayTracks = grouped
            .map { DayTrack(day: $0.key, chronologicalPoints: $0.value) }
            .sorted { $0.day > $1.day }
        rebuildDayTrackIndex()
        rebuildPointIndex()
        cachedLastPoint = points.last
        cachedPendingUploadCount = points.lazy.filter(\.needsUpload).count
        cachedHasPendingUpload = cachedPendingUploadCount > 0
        indexedTimeZoneIdentifier = groupingCalendar.timeZone.identifier
    }

    @discardableResult
    func append(_ point: LocationPoint) -> Bool {
        appendMutation(point) != nil
    }

    struct LocalPointMutation {
        let committed: LocationPoint
        let replaced: LocationPoint?
    }

    @discardableResult
    func appendMutation(
        _ point: LocationPoint,
        stationaryIntervals: [LocationPoint] = []
    ) -> LocalPointMutation? {
        commitAppendMutation(point, stationaryIntervals: stationaryIntervals)
    }

    /// Return only versions still in the committed snapshot. A callback may
    /// refine the same identity more than once before publishing its batch.
    func currentVersions(of snapshots: [LocationPoint]) -> [LocationPoint] {
        var retainedIDs = Set<UUID>()
        return snapshots.compactMap { snapshot in
            guard let index = pointIndexByID[snapshot.id],
                  points[index].cloudPayloadVersion == snapshot.cloudPayloadVersion,
                  retainedIDs.insert(snapshot.id).inserted else { return nil }
            return points[index]
        }
    }

    /// A fresh observation for an active precise capture is independent of nearby
    /// earlier captures. Preserve both observations instead of treating the
    /// new one as a replacement for the previous CloudKit record.
    @discardableResult
    func appendLiveObservation(
        _ point: LocationPoint,
        requestedAt: Date,
        responseAt: Date
    ) -> Bool {
        appendLiveObservationMutation(
            point,
            requestedAt: requestedAt,
            responseAt: responseAt
        ) != nil
    }

    @discardableResult
    func appendLiveObservationMutation(
        _ point: LocationPoint,
        requestedAt: Date,
        responseAt: Date,
        stationaryIntervals: [LocationPoint] = []
    ) -> LocalPointMutation? {
        guard LocationUpdateBatch.isFreshObservation(
            point, requestedAt: requestedAt, responseAt: responseAt
        ), pointIndexByID[point.id] == nil else { return nil }
        // Core Location can redeliver the same sample in a different batch
        // role, producing a new UUID/source. Search only its timestamp range;
        // a genuinely later observation at the same place must remain distinct.
        let candidateRange = lowerBound(for: point.timestamp)..<upperBound(for: point.timestamp)
        let candidates = points[candidateRange]
        guard !candidates.contains(where: {
            $0.source != .stationaryInterval
                && $0.latitude == point.latitude
                && $0.longitude == point.longitude
                && $0.measuredAltitude == point.measuredAltitude
                && $0.measuredHorizontalAccuracy == point.measuredHorizontalAccuracy
        }) else { return nil }
        // An improvement of the same approximate sample keeps its durable ID.
        // Different sample times remain independent observations on a journey.
        if let existingIndex = candidateRange.first(where: {
            points[$0].source != .stationaryInterval
                && points[$0].source != .importedGPX
                && points[$0].source != .cloud
                && (points[$0].isApproximateLocation || point.isApproximateLocation)
        }) {
            guard point.horizontalAccuracy < points[existingIndex].horizontalAccuracy else {
                return nil
            }
            return commitAppendMutation(
                point, replacingObservationAt: existingIndex, stationaryIntervals: stationaryIntervals
            )
        }
        return commitAppendMutation(
            point, preservesLiveObservation: true, stationaryIntervals: stationaryIntervals
        )
    }

    /// Confirm an exact system observation after an append was deduplicated.
    /// The published row alone is insufficient: verify its current SQLite ID
    /// and payload so removal, replacement or a failed write cannot succeed.
    func persistedObservation(
        matching observation: LocationPoint,
        requestedAt: Date,
        responseAt: Date
    ) throws -> LocationPoint? {
        guard !persistenceIsBlocked,
              LocationUpdateBatch.isFreshObservation(
                observation, requestedAt: requestedAt, responseAt: responseAt
              ) else { return nil }
        let candidates = points[lowerBound(for: observation.timestamp)..<upperBound(for: observation.timestamp)]
        guard let candidate = candidates.first(where: {
            $0.source != .stationaryInterval
                && $0.latitude == observation.latitude
                && $0.longitude == observation.longitude
                && $0.measuredAltitude == observation.measuredAltitude
                && $0.measuredHorizontalAccuracy == observation.measuredHorizontalAccuracy
        }) else { return nil }
        let stored = try database(for: fileURL).load(recordIDs: [candidate.id])
        guard stored.contains(where: { $0.cloudPayloadVersion == candidate.cloudPayloadVersion }) else {
            return nil
        }
        return candidate
    }

    @discardableResult
    func appendLowPowerEvent(_ point: LocationPoint) -> Bool {
        appendLowPowerEventMutation(point) != nil
    }

    /// Commits a sample from an unshared passive low-power refinement session.
    /// Exact same-timestamp duplicates are skipped so Core Location batch
    /// redeliveries never duplicate rows, and in-place replacement is strictly
    /// scoped to the coarse observation committed by this refinement session
    /// rather than an unrelated prior manual/GPS observation.
    @discardableResult
    func appendOrReplacePassiveRefinementMutation(
        _ point: LocationPoint,
        replacingCoarsePointID targetID: UUID?,
        stationaryIntervals: [LocationPoint] = []
    ) -> LocalPointMutation? {
        guard point.canBeWrittenToGPX,
              !persistenceIsBlocked,
              pointIndexByID[point.id] == nil else {
            return nil
        }
        let candidateRange = lowerBound(for: point.timestamp)..<upperBound(for: point.timestamp)
        let sameTimestampCandidates = points[candidateRange]
        guard !sameTimestampCandidates.contains(where: {
            $0.source != .stationaryInterval
                && $0.latitude == point.latitude
                && $0.longitude == point.longitude
                && $0.measuredAltitude == point.measuredAltitude
                && $0.measuredHorizontalAccuracy == point.measuredHorizontalAccuracy
        }) else {
            return nil
        }

        if let targetID,
           let targetIndex = pointIndexByID[targetID] {
            let target = points[targetIndex]
            let targetIsCoarseLocal = target.source.isLocalDeviceObservation
                && target.horizontalAccuracy > LocationCaptureAccuracyPolicy.maximumHorizontalAccuracy(elapsed: 0)
            let replacementRadius = max(
                150.0,
                min(target.horizontalAccuracy, LocationCaptureAccuracyPolicy.maximumNewCaptureHorizontalAccuracyMeters)
            )
            if targetIsCoarseLocal,
               abs(point.timestamp.timeIntervalSince(target.timestamp)) < 120,
               target.distance(to: point) < replacementRadius {
                let isMoreAccurate = point.horizontalAccuracy > 0
                    && (target.horizontalAccuracy <= 0 || point.horizontalAccuracy < target.horizontalAccuracy)
                guard isMoreAccurate else { return nil }
                return commitAppendMutation(
                    point,
                    replacingObservationAt: targetIndex,
                    stationaryIntervals: stationaryIntervals
                )
            }
        }

        return commitAppendMutation(
            point,
            preservesLiveObservation: true,
            stationaryIntervals: stationaryIntervals
        )
    }

    @discardableResult
    func appendLowPowerEventMutation(
        _ point: LocationPoint,
        stationaryIntervals: [LocationPoint] = [],
        replaceableLocalPointID: UUID? = nil,
        restrictsInPlaceReplacementToLocalPoint: Bool = false
    ) -> LocalPointMutation? {
        commitAppendMutation(
            point,
            appliesAutomaticLowPowerMerge: true,
            stationaryIntervals: stationaryIntervals,
            replaceableLocalPointID: replaceableLocalPointID,
            restrictsInPlaceReplacementToLocalPoint: restrictsInPlaceReplacementToLocalPoint
        )
    }

    /// Commits one delayed stationary catch-up as a single SQLite mutation.
    /// iOS can postpone a background opportunity for many intervals; opening
    /// one transaction per restored timestamp would needlessly extend that
    /// short execution window and increase the chance of termination.
    @discardableResult
    func appendStationaryIntervals(
        _ intervalPoints: [LocationPoint]
    ) -> [LocationPoint] {
        commitStationaryBackfill(intervalPoints, clearingPendingWindow: false) ?? []
    }

    /// Reads the durable SQLite-scoped time range of local observations that
    /// were persisted while history was incomplete (deferred load, unbound
    /// staging, or pending iCloud-only snapshot).
    func pendingStationaryBackfillWindow() -> StationaryBackfillWindow? {
        guard !persistenceIsBlocked else { return nil }
        return readPendingStationaryBackfillWindow(from: fileURL)
    }

    func clearPendingStationaryBackfillWindow() {
        guard !persistenceIsBlocked,
              FileManager.default.fileExists(atPath: fileURL.path),
              readPendingStationaryBackfillWindow(from: fileURL) != nil else { return }
        try? persistIncremental(
            upserting: [],
            stateUpdate: (Key.pendingStationaryBackfillWindow, nil)
        ) {}
    }

    /// Atomically commits backfilled stationary intervals and (when requested)
    /// clears the pending SQLite backfill window in the same transaction.
    /// Returns `nil` when persistence fails or is blocked, preserving the
    /// durable backfill window for retry.
    @discardableResult
    func commitStationaryBackfill(
        _ intervalPoints: [LocationPoint],
        clearingPendingWindow: Bool
    ) -> [LocationPoint]? {
        guard !persistenceIsBlocked else { return nil }

        var batchIDs = Set<UUID>()
        var additions: [LocationPoint] = []
        additions.reserveCapacity(intervalPoints.count)
        for var point in intervalPoints.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard point.source == .stationaryInterval,
                  point.canBeWrittenToGPX,
                  pointIndexByID[point.id] == nil,
                  batchIDs.insert(point.id).inserted else {
                continue
            }
            point.needsUpload = storageMode.usesICloud
            additions.append(point)
        }
        let stateUpdate: (key: String, value: Data?)? = clearingPendingWindow
            ? (Key.pendingStationaryBackfillWindow, nil)
            : nil
        guard !additions.isEmpty else {
            guard clearingPendingWindow else { return [] }
            do {
                try persistIncremental(upserting: [], stateUpdate: stateUpdate) {}
                return []
            } catch {
                return nil
            }
        }

        let candidate = StationaryCarryForwardPolicy.canonicalized(
            Self.mergedChronological(points, additions)
        )
        let retainedIDs = Set(candidate.map(\.id))
        let committed = additions.filter { retainedIDs.contains($0.id) }
        guard !committed.isEmpty else {
            guard clearingPendingWindow else { return [] }
            do {
                try persistIncremental(upserting: [], stateUpdate: stateUpdate) {}
                return []
            } catch {
                return nil
            }
        }
        let discardedExistingIDs = Set(points.map(\.id)).subtracting(retainedIDs)

        do {
            try persistIncremental(
                upserting: committed,
                deleting: discardedExistingIDs,
                retractingStationary: Self.invalidatedStationaryPoints(
                    candidates: points.filter { discardedExistingIDs.contains($0.id) },
                    retainedPoints: candidate),
                stateUpdate: stateUpdate
            ) {
                self.replacePublishedPoints(candidate)
            }
            return committed
        } catch {
            return nil
        }
    }

    private func readPendingStationaryBackfillWindow(from url: URL) -> StationaryBackfillWindow? {
        guard url.pathExtension == "sqlite",
              FileManager.default.fileExists(atPath: url.path),
              let db = try? database(for: url),
              let data = try? db.stateData(forKey: Key.pendingStationaryBackfillWindow) else {
            return nil
        }
        return try? JSONDecoder().decode(StationaryBackfillWindow.self, from: data)
    }

    private static func encodeBackfillWindow(_ window: StationaryBackfillWindow?) -> Data? {
        guard let window else { return nil }
        return try? JSONEncoder().encode(window)
    }

    /// The ordinary live append stays incremental. Only a delayed observation
    /// with an existing later stationary chain needs a canonical snapshot.
    private func stationaryRetractionPlan(
        for observation: LocationPoint,
        replacing existing: LocationPoint? = nil
    ) -> (points: [LocationPoint], retracted: [LocationPoint])? {
        guard observation.source != .stationaryInterval else { return nil }
        var hasStationarySuccessor = false
        for candidate in points[lowerBound(for: observation.timestamp)..<points.endIndex] {
            if candidate.id == existing?.id { continue }
            if candidate.source == .stationaryInterval {
                hasStationarySuccessor = true
                break
            }
            if candidate.timestamp > observation.timestamp { break }
        }
        guard hasStationarySuccessor else { return nil }
        let previous = existing.map { replaced in points.filter { $0.id != replaced.id } } ?? points
        let canonical = StationaryCarryForwardPolicy.canonicalized(
            Self.mergedChronological(previous, [observation]))
        let retainedIDs = Set(canonical.map(\.id))
        let retracted = points.filter {
            $0.source == .stationaryInterval && !retainedIDs.contains($0.id)
        }
        return retracted.isEmpty ? nil : (canonical, retracted)
    }

    /// A cloud deletion or an iCloud-only cache eviction alone does not erase
    /// GPX history. Retract only estimates contradicted by retained observations.
    nonisolated private static func invalidatedStationaryPoints(
        candidates: [LocationPoint],
        retainedPoints: [LocationPoint]
    ) -> [LocationPoint] {
        let stationary = candidates.filter { $0.source == .stationaryInterval }
        guard !stationary.isEmpty else { return [] }
        let canonicalIDs = Set(StationaryCarryForwardPolicy.canonicalized(
            retainedPoints + stationary).map(\.id))
        return stationary.filter { !canonicalIDs.contains($0.id) }
    }

    private func commitAppendMutation(
        _ point: LocationPoint,
        appliesAutomaticLowPowerMerge: Bool = false,
        preservesLiveObservation: Bool = false,
        replacingObservationAt: Int? = nil,
        stationaryIntervals: [LocationPoint] = [],
        replaceableLocalPointID: UUID? = nil,
        restrictsInPlaceReplacementToLocalPoint: Bool = false
    ) -> LocalPointMutation? {
        guard point.canBeWrittenToGPX, !persistenceIsBlocked else {
            return nil
        }

        ensureTrackIndexUsesCurrentTimeZone()
        publishPendingTrackTimeZoneChangeIfNeeded()

        var point = point
        if !storageMode.usesICloud {
            point.needsUpload = false
        }

        if point.source != .stationaryInterval, !stationaryIntervals.isEmpty {
            return commitObservationAndStationaryIntervals(
                point, intervals: stationaryIntervals,
                appliesAutomaticLowPowerMerge: appliesAutomaticLowPowerMerge,
                preservesLiveObservation: preservesLiveObservation,
                replacingObservationAt: replacingObservationAt,
                replaceableLocalPointID: replaceableLocalPointID,
                restrictsInPlaceReplacementToLocalPoint: restrictsInPlaceReplacementToLocalPoint
            )
        }

        if point.source == .stationaryInterval {
            let candidate = StationaryCarryForwardPolicy.canonicalized(
                points + [point]
            )
            guard candidate.contains(where: { $0.id == point.id }) else {
                return nil
            }
            if candidate.count != points.count + 1 {
                // Keep the physical replica identical to the canonical
                // published snapshot. CloudKit may still retain an older
                // redundant synthetic record, but future pulls ignore it
                // instead of letting a hidden SQLite row break CAS recovery.
                let retainedIDs = Set(candidate.map(\.id))
                let discardedExistingIDs = Set(points.map(\.id))
                    .subtracting(retainedIDs)
                let committed = commitIncrementalMutation(
                    upserting: [point],
                    deleting: discardedExistingIDs,
                    retractingStationary: Self.invalidatedStationaryPoints(
                        candidates: points.filter { discardedExistingIDs.contains($0.id) },
                        retainedPoints: candidate)
                ) {
                    self.replacePublishedPoints(candidate)
                }
                return committed ? LocalPointMutation(committed: point, replaced: nil) : nil
            }
        }

        let comparisonIndex = replacingObservationAt ?? (appliesAutomaticLowPowerMerge
            ? latestPointIndex(notAfter: point.timestamp) : points.indices.last)
        if let comparisonIndex, !preservesLiveObservation {
            let last = points[comparisonIndex]
            let decision = appendDecision(
                for: point, comparedTo: last,
                appliesAutomaticLowPowerMerge: appliesAutomaticLowPowerMerge,
                explicitlyReplacingObservation: replacingObservationAt != nil,
                replaceableLocalPointID: replaceableLocalPointID,
                restrictsInPlaceReplacementToLocalPoint: restrictsInPlaceReplacementToLocalPoint
            )
            switch decision {
            case .append:
                break
            case .replace:
                // Keep the CloudKit record identity when a coarse point is
                // refined. A new UUID would leave the old cloud record behind
                // and the next sync would download it as a duplicate.
                let replacement = point.preservingIdentity(of: last)
                if let retraction = stationaryRetractionPlan(for: replacement, replacing: last) {
                    let committed = commitIncrementalMutation(
                        upserting: [replacement],
                        deleting: Set(retraction.retracted.map(\.id)),
                        markingKnownRemote: last.needsUpload ? [] : [last.id],
                        retractingStationary: retraction.retracted
                    ) {
                        self.replacePublishedPoints(retraction.points)
                    }
                    return committed ? LocalPointMutation(committed: replacement, replaced: last) : nil
                }
                let committed = commitIncrementalMutation(
                    upserting: [replacement],
                    markingKnownRemote: last.needsUpload ? [] : [last.id]
                ) {
                    let previous = self.points.remove(at: comparisonIndex)
                    let insertionIndex = self.insertionIndex(for: replacement)
                    self.points.insert(replacement, at: insertionIndex)
                    if comparisonIndex == self.points.index(before: self.points.endIndex),
                       insertionIndex == self.points.index(before: self.points.endIndex) {
                        self.pointIndexByID[replacement.id] = insertionIndex
                    } else {
                        self.rebuildPointIndex()
                    }
                    self.updateTrackIndex(replacing: previous, with: replacement)
                }
                return committed
                    ? LocalPointMutation(committed: replacement, replaced: last)
                    : nil
            case .discard:
                return nil
            }
        }

        if let retraction = stationaryRetractionPlan(for: point) {
            let committed = commitIncrementalMutation(
                upserting: [point],
                deleting: Set(retraction.retracted.map(\.id)),
                retractingStationary: retraction.retracted
            ) {
                self.replacePublishedPoints(retraction.points)
            }
            return committed ? LocalPointMutation(committed: point, replaced: nil) : nil
        }
        let committed = commitIncrementalMutation(upserting: [point]) {
            let insertionIndex = self.insertionIndex(for: point)
            self.points.insert(point, at: insertionIndex)
            if insertionIndex == self.points.index(before: self.points.endIndex) {
                self.pointIndexByID[point.id] = insertionIndex
            } else {
                self.rebuildPointIndex()
            }
            self.updateTrackIndex(replacing: nil, with: point)
        }
        return committed ? LocalPointMutation(committed: point, replaced: nil) : nil
    }

    private func appendDecision(
        for point: LocationPoint,
        comparedTo last: LocationPoint,
        appliesAutomaticLowPowerMerge: Bool,
        explicitlyReplacingObservation: Bool,
        replaceableLocalPointID: UUID? = nil,
        restrictsInPlaceReplacementToLocalPoint: Bool = false
    ) -> RecentPointStorageDecision {
        // A real observation at the exact inferred time supersedes the
        // estimate, even when both have identical coordinates and accuracy.
        if point.source != .stationaryInterval,
           last.source == .stationaryInterval, point.timestamp == last.timestamp {
            return .append
        }
        if explicitlyReplacingObservation { return .replace }
        let decision = appliesAutomaticLowPowerMerge
            ? LowPowerNearbyPointPolicy.storageDecision(for: point, comparedTo: last)
            : point.storageDecision(comparedTo: last)
        if decision == .replace,
           restrictsInPlaceReplacementToLocalPoint,
           last.id != replaceableLocalPointID {
            // Never reuse a synced/imported passive observation UUID from
            // another device; append a distinct local row instead.
            return .append
        }
        return decision
    }

    /// Only overdue observations take this snapshot path. The observation,
    /// inferred history, retractions and GPX journal commit together; a failed
    /// write cannot advance the anchor while losing its preceding intervals.
    private func commitObservationAndStationaryIntervals(
        _ point: LocationPoint,
        intervals: [LocationPoint],
        appliesAutomaticLowPowerMerge: Bool,
        preservesLiveObservation: Bool,
        replacingObservationAt: Int?,
        replaceableLocalPointID: UUID? = nil,
        restrictsInPlaceReplacementToLocalPoint: Bool = false
    ) -> LocalPointMutation? {
        let comparisonIndex = replacingObservationAt ?? (appliesAutomaticLowPowerMerge
            ? latestPointIndex(notAfter: point.timestamp) : points.indices.last)
        var mutation: LocalPointMutation? = LocalPointMutation(committed: point, replaced: nil)
        if let comparisonIndex, !preservesLiveObservation {
            let last = points[comparisonIndex]
            let decision = appendDecision(
                for: point, comparedTo: last,
                appliesAutomaticLowPowerMerge: appliesAutomaticLowPowerMerge,
                explicitlyReplacingObservation: replacingObservationAt != nil,
                replaceableLocalPointID: replaceableLocalPointID,
                restrictsInPlaceReplacementToLocalPoint: restrictsInPlaceReplacementToLocalPoint
            )
            switch decision {
            case .append:
                break
            case .replace:
                // The old timestamp substantiates due stationary history.
                // A later improvement must remain a separate observation.
                if last.timestamp == point.timestamp {
                    mutation = LocalPointMutation(
                        committed: point.preservingIdentity(of: last), replaced: last
                    )
                }
            case .discard:
                mutation = nil
            }
        }

        var incoming = mutation.map { [$0.committed] } ?? []
        var seenIDs = Set(points.map(\.id))
        seenIDs.insert(point.id)
        for var interval in intervals {
            guard interval.source == .stationaryInterval, interval.canBeWrittenToGPX,
                  interval.timestamp <= point.timestamp,
                  seenIDs.insert(interval.id).inserted else { continue }
            interval.needsUpload = storageMode.usesICloud
            incoming.append(interval)
        }
        guard !incoming.isEmpty else { return nil }
        let previous = mutation?.replaced.map { replaced in
            points.filter { $0.id != replaced.id }
        } ?? points
        // A deduplicated real delivery still closes its exact due tick. If
        // a real mutation exists, canonicalization supersedes the same-time estimate.
        let candidate = StationaryCarryForwardPolicy.canonicalized(
            Self.mergedChronological(previous, incoming.sorted(by: Self.chronologicalOrder))
        )
        let retainedIDs = Set(candidate.map(\.id))
        let upserts = incoming.filter { retainedIDs.contains($0.id) }
        guard !upserts.isEmpty else { return nil }
        let deletions = Set(points.map(\.id)).subtracting(retainedIDs)
        let retracted = Self.invalidatedStationaryPoints(
            candidates: points.filter { deletions.contains($0.id) }, retainedPoints: candidate
        )
        let knownRemote: Set<UUID>
        if let replaced = mutation?.replaced, !replaced.needsUpload {
            knownRemote = [replaced.id]
        } else {
            knownRemote = []
        }
        let committed = commitIncrementalMutation(
            upserting: upserts, deleting: deletions,
            markingKnownRemote: knownRemote, retractingStationary: retracted
        ) {
            self.replacePublishedPoints(candidate)
        }
        return committed ? mutation : nil
    }

    func mergeRemote(
        _ remotePoints: [LocationPoint],
        deletedRecordIDs: Set<UUID> = [],
        changeTokenData: Data? = nil,
        changeTokenEnvironment: String? = nil,
        isFullSnapshot: Bool = false,
        accountScope: String
    ) throws {
        try requireAccountScope(accountScope)
        var knownRemoteIDs = isFullSnapshot
            ? try database(for: fileURL).recordIDsKnownInCloud()
            : []
        if isFullSnapshot, !storageMode.retainsLocalCopy {
            knownRemoteIDs.formUnion(points.lazy.filter { !$0.needsUpload }.map(\.id))
        }
        let plan = Self.makeRemoteMergePlan(
            localPoints: points,
            remotePoints: remotePoints,
            deletedRecordIDs: deletedRecordIDs,
            knownRemoteIDs: knownRemoteIDs,
            isFullSnapshot: isFullSnapshot,
            calendar: calendar
        )
        let hasPointChanges = plan.preparedSnapshot != nil
        let hasPersistenceChanges = !plan.upserts.isEmpty || !plan.deletions.isEmpty
        guard hasPointChanges || hasPersistenceChanges || changeTokenData != nil else {
            return
        }
        try persistIncremental(
            upserting: plan.upserts,
            deleting: plan.deletions,
            retractingStationary: Self.invalidatedStationaryPoints(
                candidates: points.filter { plan.deletions.contains($0.id) },
                retainedPoints: plan.preparedSnapshot?.points ?? points),
            stateUpdate: changeTokenData.map {
                (
                    stateKey(
                        Key.cloudChangeToken,
                        environment: changeTokenEnvironment ?? "production"
                    ),
                    $0
                )
            }
        ) {
            if let preparedSnapshot = plan.preparedSnapshot {
                self.applyPreparedSnapshot(preparedSnapshot)
            }
        }
    }

    @discardableResult
    func mergeRemoteInBackground(
        _ remotePoints: [LocationPoint],
        deletedRecordIDs: Set<UUID> = [],
        additionalGPXMutations: [LocationPoint] = [],
        changeTokenData: Data? = nil,
        changeTokenEnvironment: String? = nil,
        isFullSnapshot: Bool = false,
        accountScope: String,
        concurrentMutationRetryCount: Int = 0
    ) async throws -> [LocationPoint] {
        try requireAccountScope(accountScope)
        remoteMergeInProgressCount += 1
        defer { remoteMergeInProgressCount -= 1 }
        let localPoints = points
        let databaseURL = fileURL
        let mode = storageMode
        let startingRevision = changeRevision
        let groupingCalendar = calendar
        let stateUpdate = changeTokenData.map {
            (
                stateKey(
                    Key.cloudChangeToken,
                    environment: changeTokenEnvironment ?? "production"
                ),
                $0
            )
        }
        let expectedStateValue = try stateUpdate.flatMap {
            try database(for: databaseURL).stateData(forKey: $0.0)
        }
        let expectedGenerationValue = try database(for: databaseURL).stateData(
            forKey: Key.localReplicaGeneration
        )
        do {
            let work = try await Task.detached(priority: .userInitiated) {
                let database = try LocationPointDatabase(url: databaseURL)
                var knownRemoteIDs = isFullSnapshot
                    ? try database.recordIDsKnownInCloud()
                    : []
                if isFullSnapshot, !mode.retainsLocalCopy {
                    knownRemoteIDs.formUnion(
                        localPoints.lazy.filter { !$0.needsUpload }.map(\.id)
                    )
                }
                // A foreground write can reach SQLite immediately before its
                // in-memory publication is observed by this detached merge.
                // Overlay the durable pending queue in both storage modes so
                // a stale cloud row cannot replace a local refinement. In
                // iCloud-only mode this still avoids treating the sparse
                // pending cache as the complete location history.
                let persistedPending = try database.loadPending(limit: Int.max)
                var publishedByID: [UUID: LocationPoint] = [:]
                let pendingDelta: [LocationPoint]
                if persistedPending.isEmpty {
                    pendingDelta = []
                } else {
                    publishedByID = Dictionary(
                        uniqueKeysWithValues: localPoints.map { ($0.id, $0) }
                    )
                    pendingDelta = persistedPending.filter {
                        publishedByID[$0.id] != $0
                    }
                }
                let planningLocalPoints: [LocationPoint]
                if pendingDelta.isEmpty {
                    planningLocalPoints = localPoints
                } else {
                    planningLocalPoints = StationaryCarryForwardPolicy.canonicalized(
                        Self.mergedLocal(localPoints + pendingDelta)
                    )
                }
                var plan = Self.makeRemoteMergePlan(
                    localPoints: planningLocalPoints,
                    remotePoints: remotePoints,
                    deletedRecordIDs: deletedRecordIDs,
                    knownRemoteIDs: knownRemoteIDs,
                    isFullSnapshot: isFullSnapshot,
                    calendar: groupingCalendar
                )
                var overlayIDs = Set(pendingDelta.map(\.id))
                if planningLocalPoints != localPoints {
                    let planningByID = Dictionary(
                        uniqueKeysWithValues: planningLocalPoints.map { ($0.id, $0) }
                    )
                    overlayIDs.formUnion(Set(publishedByID.keys)
                        .union(planningByID.keys)
                        .filter { publishedByID[$0] != planningByID[$0] })
                }
                if !overlayIDs.isEmpty {
                    plan = RemoteMergePlan(
                        upserts: plan.upserts,
                        deletions: plan.deletions,
                        reconciliationIDs: plan.reconciliationIDs.union(overlayIDs),
                        preparedSnapshot: plan.preparedSnapshot ?? (
                            planningLocalPoints != localPoints
                                ? Self.prepareSnapshot(
                                    for: planningLocalPoints,
                                    calendar: groupingCalendar
                                )
                                : nil
                        )
                    )
                }
                let storedPoints = try database.load(
                    recordIDs: plan.reconciliationIDs
                )
                let finalPoints = plan.preparedSnapshot?.points
                    ?? planningLocalPoints
                let persistencePlan = Self.makeRemotePersistencePlan(
                    finalPoints: finalPoints,
                    storedPoints: storedPoints,
                    reconciliationIDs: plan.reconciliationIDs,
                    knownRemoteRecordIDs: Set(
                        remotePoints.lazy
                            .filter(\.canBeWrittenToGPX)
                            .map(\.id)
                    ),
                    retainsLocalCopy: mode.retainsLocalCopy
                )
                return (plan, persistencePlan, storedPoints)
            }.value
            let plan = work.0
            let persistencePlan = work.1
            let storedPoints = work.2
            try requireAccountScope(accountScope)
            if changeRevision != startingRevision {
                // A location arrived while the large calculation was off-main.
                // Discard the stale plan before it touches SQLite, then rebuild
                // against the current state.
                guard concurrentMutationRetryCount
                        < Self.maximumConcurrentRemoteMergeRetries else {
                    throw AccountScopeError.concurrentLocalMutation
                }
                return try await mergeRemoteInBackground(
                    remotePoints,
                    deletedRecordIDs: deletedRecordIDs,
                    additionalGPXMutations: additionalGPXMutations,
                    changeTokenData: changeTokenData,
                    changeTokenEnvironment: changeTokenEnvironment,
                    isFullSnapshot: isFullSnapshot,
                    accountScope: accountScope,
                    concurrentMutationRetryCount:
                        concurrentMutationRetryCount + 1
                )
            }
            let hasPointChanges = plan.preparedSnapshot != nil
            let hasPersistenceChanges = !persistencePlan.upserts.isEmpty
                || !persistencePlan.deletions.isEmpty
            let priorByID = Dictionary(
                uniqueKeysWithValues: localPoints.map { ($0.id, $0) }
            )
            let priorStoredByID = Dictionary(
                uniqueKeysWithValues: storedPoints.map { ($0.id, $0) }
            )
            var finalGPXChanges = additionalGPXMutations
                .filter(\.canBeWrittenToGPX)
                .map { GPXMutationJournalChange(timestamp: $0.timestamp) }
            var gpxChangesByRecordID: [UUID: [GPXMutationJournalChange]] = [:]
            let persistedUpsertIDs = Set(persistencePlan.upserts.map(\.id))
            for point in plan.upserts where point.canBeWrittenToGPX {
                let previous = priorByID[point.id] ?? priorStoredByID[point.id]
                var changes: [GPXMutationJournalChange] = []
                // Cloud-only cold launches rebuild an intentionally sparse
                // replica. The full-snapshot file inspection already selects
                // missing GPX payloads; treating every remote row as new here
                // would rewrite years of otherwise complete files each launch.
                if !isFullSnapshot || mode.retainsLocalCopy || previous != nil {
                    changes.append(.init(timestamp: point.timestamp))
                }
                if let previous,
                   GPXExporter.semanticPointPayloads([previous])
                    != GPXExporter.semanticPointPayloads([point]) {
                    changes.append(.init(
                        timestamp: previous.timestamp,
                        supersededID: previous.id,
                        supersededPayload: GPXExporter
                            .semanticPointPayloads([previous]).first
                    ))
                }
                if persistedUpsertIDs.contains(point.id) {
                    gpxChangesByRecordID[point.id, default: []]
                        .append(contentsOf: changes)
                } else {
                    finalGPXChanges.append(contentsOf: changes)
                }
            }
            let priorPoints = priorStoredByID.merging(priorByID) { _, published in published }
            let retractedStationary = Self.invalidatedStationaryPoints(
                candidates: priorPoints.values.filter { plan.deletions.contains($0.id) },
                retainedPoints: plan.preparedSnapshot?.points ?? localPoints)
            for previous in retractedStationary {
                let change = GPXMutationJournalChange(
                    timestamp: previous.timestamp,
                    supersededID: previous.id,
                    supersededPayload: GPXExporter.semanticPointPayloads([previous]).first)
                if persistencePlan.deletions.contains(previous.id) {
                    gpxChangesByRecordID[previous.id, default: []].append(change)
                } else {
                    finalGPXChanges.append(change)
                }
            }
            // Cloud deletion alone preserves the GPX archive. A real
            // observation can, however, disprove an inferred stationary copy.
            finalGPXChanges = Self.compactedGPXJournalChanges(finalGPXChanges)
            guard hasPointChanges || hasPersistenceChanges
                    || changeTokenData != nil || !finalGPXChanges.isEmpty else {
                if isFullSnapshot {
                    completedFullSnapshotScopeForGPX = accountScope
                }
                return []
            }
            #if DEBUG
            let beforeBatchApply = remoteMergeBeforeBatchApplyForTesting
            remoteMergeBeforeBatchApplyForTesting = nil
            beforeBatchApply?()
            #endif
            let applied = try await Task.detached(priority: .userInitiated) {
                let database = try LocationPointDatabase(url: databaseURL)
                return try database.applyRemoteInBatches(
                    upserting: persistencePlan.upserts,
                    deleting: persistencePlan.deletions,
                    expectations: persistencePlan.expectations,
                    knownRemoteRecordIDs: persistencePlan.knownRemoteRecordIDs,
                    stateUpdate: stateUpdate,
                    expectedStateValue: expectedStateValue,
                    generationStateKey: Key.localReplicaGeneration,
                    expectedGenerationValue: expectedGenerationValue,
                    gpxMutationAccountScope: accountScope,
                    gpxMutationChangesByRecordID: gpxChangesByRecordID,
                    gpxMutationChanges: finalGPXChanges
                )
            }.value
            if !applied {
                try requireAccountScope(accountScope)
                let currentGenerationValue = try database(for: databaseURL)
                    .stateData(forKey: Key.localReplicaGeneration)
                guard currentGenerationValue == expectedGenerationValue else {
                    // A successful local clear advances the replica
                    // generation and removes its token. Keep the cleared
                    // state, then let CloudSync automatically issue a fresh
                    // full-zone replay instead of pausing indefinitely.
                    throw AccountScopeError.localReplicaChanged
                }
                // A row, token, or an earlier bounded batch changed after the
                // persistence plan was read. Re-read the physical replica and
                // rebuild both goal-state writes and CAS expectations. This is
                // also the automatic upgrade recovery path for legacy rows
                // that were hidden by canonicalization.
                guard concurrentMutationRetryCount
                        < Self.maximumConcurrentRemoteMergeRetries else {
                    throw AccountScopeError.localReplicaChanged
                }
                return try await mergeRemoteInBackground(
                    remotePoints,
                    deletedRecordIDs: deletedRecordIDs,
                    additionalGPXMutations: additionalGPXMutations,
                    changeTokenData: changeTokenData,
                    changeTokenEnvironment: changeTokenEnvironment,
                    isFullSnapshot: isFullSnapshot,
                    accountScope: accountScope,
                    concurrentMutationRetryCount:
                        concurrentMutationRetryCount + 1
                )
            }
            try requireAccountScope(accountScope)
            guard try database(for: databaseURL).stateData(
                forKey: Key.localReplicaGeneration
            ) == expectedGenerationValue else {
                // A clear may win immediately after the token transaction.
                // Never replay only this incremental page onto the cleared
                // replica; leave its token nil so the queued refresh performs
                // a complete CloudKit zone replay.
                throw AccountScopeError.localReplicaChanged
            }
            if changeRevision != startingRevision {
                // Conditional row writes preserved every concurrent local
                // mutation. Re-plan only the in-memory snapshot; replay is
                // idempotent and the already committed token cannot hide data.
                guard concurrentMutationRetryCount
                        < Self.maximumConcurrentRemoteMergeRetries else {
                    throw AccountScopeError.concurrentLocalMutation
                }
                return try await mergeRemoteInBackground(
                    remotePoints,
                    deletedRecordIDs: deletedRecordIDs,
                    additionalGPXMutations: additionalGPXMutations,
                    changeTokenData: changeTokenData,
                    changeTokenEnvironment: changeTokenEnvironment,
                    isFullSnapshot: isFullSnapshot,
                    accountScope: accountScope,
                    concurrentMutationRetryCount:
                        concurrentMutationRetryCount + 1
                )
            }
            if let preparedSnapshot = plan.preparedSnapshot {
                applyPreparedSnapshot(preparedSnapshot)
            }
            if isFullSnapshot {
                completedFullSnapshotScopeForGPX = accountScope
            }
            persistenceError = nil
            if isFullSnapshot {
                notifyHistoryReadyObservers(mergedPreReadyObservations: [])
            }
            return plan.upserts
        } catch AccountScopeError.changed {
            // The abandoned merge no longer owns the active replica. Preserve
            // its current storage status, including any real failure reported
            // after the account boundary, rather than showing a false disk error.
            throw AccountScopeError.changed
        } catch AccountScopeError.concurrentLocalMutation {
            // The SQLite replica remains valid and the local mutation is
            // durable. Let CloudSync schedule a bounded retry without showing a
            // false storage-failure banner on the location dashboard.
            persistenceError = nil
            throw AccountScopeError.concurrentLocalMutation
        } catch AccountScopeError.localReplicaChanged {
            persistenceError = nil
            throw AccountScopeError.localReplicaChanged
        } catch {
            persistenceError = L10n.format("保存本地轨迹失败：%@", error.localizedDescription)
            throw error
        }
    }

    nonisolated private static func makeRemoteMergePlan(
        localPoints: [LocationPoint],
        remotePoints: [LocationPoint],
        deletedRecordIDs: Set<UUID>,
        knownRemoteIDs: Set<UUID>,
        isFullSnapshot: Bool,
        calendar: Calendar
    ) -> RemoteMergePlan {
        if !isFullSnapshot && remotePoints.isEmpty && deletedRecordIDs.isEmpty {
            return RemoteMergePlan(
                upserts: [],
                deletions: [],
                reconciliationIDs: [],
                preparedSnapshot: nil
            )
        }
        let originalByID = Dictionary(uniqueKeysWithValues: localPoints.map { ($0.id, $0) })
        var byID = originalByID
        var upsertsByID: [UUID: LocationPoint] = [:]
        var effectiveDeletions: Set<UUID> = []
        var reconciliationIDs = deletedRecordIDs
        var allDeletions = deletedRecordIDs
        var normalizedRemoteByID: [UUID: LocationPoint] = [:]
        for var remotePoint in remotePoints where remotePoint.canBeWrittenToGPX {
            remotePoint.needsUpload = false
            normalizedRemoteByID[remotePoint.id] = remotePoint
        }
        if !isFullSnapshot && allDeletions.isEmpty && normalizedRemoteByID.isEmpty {
            return RemoteMergePlan(
                upserts: [],
                deletions: [],
                reconciliationIDs: [],
                preparedSnapshot: nil
            )
        }
        reconciliationIDs.formUnion(normalizedRemoteByID.keys)
        if isFullSnapshot {
            let remoteIDs = Set(normalizedRemoteByID.keys)
            allDeletions.formUnion(knownRemoteIDs.subtracting(remoteIDs))
        }
        allDeletions.subtract(normalizedRemoteByID.keys)
        reconciliationIDs.formUnion(allDeletions)
        for id in allDeletions {
            byID.removeValue(forKey: id)
            effectiveDeletions.insert(id)
        }
        for remotePoint in normalizedRemoteByID.values {
            if let local = byID[remotePoint.id], local.needsUpload,
               local.cloudPayloadVersion != remotePoint.cloudPayloadVersion,
               shouldUpload(local: local, over: remotePoint) {
                continue
            }
            guard byID[remotePoint.id] != remotePoint else { continue }
            byID[remotePoint.id] = remotePoint
            upsertsByID[remotePoint.id] = remotePoint
        }
        let canonicalPoints = StationaryCarryForwardPolicy.canonicalized(
            byID.values.sorted(by: chronologicalOrder)
        )
        let canonicalIDs = Set(canonicalPoints.map(\.id))
        let discardedIDs = Set(byID.keys).subtracting(canonicalIDs)
        for id in discardedIDs {
            byID.removeValue(forKey: id)
            upsertsByID.removeValue(forKey: id)
            effectiveDeletions.insert(id)
            reconciliationIDs.insert(id)
        }
        let upserts = upsertsByID.values.sorted(by: chronologicalOrder)
        let hasPublishedPointChanges = canonicalPoints != localPoints
        return RemoteMergePlan(
            upserts: upserts,
            deletions: effectiveDeletions,
            reconciliationIDs: reconciliationIDs,
            preparedSnapshot: hasPublishedPointChanges
                ? prepareSnapshot(for: canonicalPoints, calendar: calendar)
                : nil
        )
    }

    nonisolated private static func makeRemotePersistencePlan(
        finalPoints: [LocationPoint],
        storedPoints: [LocationPoint],
        reconciliationIDs: Set<UUID>,
        knownRemoteRecordIDs: Set<UUID>,
        retainsLocalCopy: Bool
    ) -> RemotePersistencePlan {
        let finalByID = Dictionary(
            uniqueKeysWithValues: finalPoints.map { ($0.id, $0) }
        )
        let storedByID = Dictionary(
            uniqueKeysWithValues: storedPoints.map { ($0.id, $0) }
        )
        var upserts: [LocationPoint] = []
        var deletions: Set<UUID> = []
        var expectations: [UUID: LocationPointRowExpectation] = [:]

        for id in reconciliationIDs {
            let stored = storedByID[id]
            let desired = finalByID[id].flatMap { point in
                retainsLocalCopy || point.needsUpload ? point : nil
            }
            let mustRecordRemoteExistence = desired?.needsUpload == true
                && knownRemoteRecordIDs.contains(id)
            guard stored != desired || mustRecordRemoteExistence else { continue }
            expectations[id] = stored.map(LocationPointRowExpectation.present)
                ?? .absent
            if let desired {
                upserts.append(desired)
            } else if stored != nil {
                deletions.insert(id)
            }
        }
        upserts.sort(by: chronologicalOrder)
        return RemotePersistencePlan(
            upserts: upserts,
            deletions: deletions,
            expectations: expectations,
            knownRemoteRecordIDs: knownRemoteRecordIDs
        )
    }

    nonisolated static func shouldUpload(
        local: LocationPoint,
        over remote: LocationPoint
    ) -> Bool {
        if local.source == .refinedGPS, remote.source != .refinedGPS { return true }
        if remote.source == .refinedGPS, local.source != .refinedGPS { return false }
        let localAccuracy = local.horizontalAccuracy > 0
            ? local.horizontalAccuracy
            : .infinity
        let remoteAccuracy = remote.horizontalAccuracy > 0
            ? remote.horizontalAccuracy
            : .infinity
        if localAccuracy != remoteAccuracy { return localAccuracy < remoteAccuracy }
        if local.timestamp != remote.timestamp { return local.timestamp > remote.timestamp }
        if local.latitude != remote.latitude { return local.latitude < remote.latitude }
        if local.longitude != remote.longitude { return local.longitude < remote.longitude }
        if (local.measuredHorizontalAccuracy == nil) != (remote.measuredHorizontalAccuracy == nil) {
            return local.measuredHorizontalAccuracy != nil
        }
        if (local.measuredAltitude == nil) != (remote.measuredAltitude == nil) {
            return local.measuredAltitude != nil
        }
        if local.altitude != remote.altitude { return local.altitude < remote.altitude }
        return local.source.rawValue < remote.source.rawValue
    }

    static func merged(
        localPoints: [LocationPoint],
        remotePoints: [LocationPoint]
    ) -> [LocationPoint] {
        var byID: [UUID: LocationPoint] = [:]
        for point in localPoints where point.canBeWrittenToGPX {
            if let existing = byID[point.id] {
                byID[point.id] = preferredDuplicate(existing, point)
            } else {
                byID[point.id] = point
            }
        }
        for var remotePoint in remotePoints {
            guard remotePoint.canBeWrittenToGPX else { continue }
            remotePoint.needsUpload = false

            if let localPoint = byID[remotePoint.id], localPoint.needsUpload {
                // An unsynced local edit is newer from this device's point of
                // view. Keep it pending so the next upload can resolve it.
                continue
            }
            byID[remotePoint.id] = remotePoint
        }
        return byID.values.sorted(by: chronologicalOrder)
    }

    nonisolated private static func mergedLocal(
        _ localPoints: [LocationPoint]
    ) -> [LocationPoint] {
        var byID: [UUID: LocationPoint] = [:]
        for point in localPoints where point.canBeWrittenToGPX {
            if let existing = byID[point.id] {
                byID[point.id] = preferredDuplicate(existing, point)
            } else {
                byID[point.id] = point
            }
        }
        return byID.values.sorted(by: chronologicalOrder)
    }

    nonisolated private static func preferredDuplicate(
        _ lhs: LocationPoint,
        _ rhs: LocationPoint
    ) -> LocationPoint {
        if lhs.needsUpload != rhs.needsUpload {
            return lhs.needsUpload ? lhs : rhs
        }
        if lhs.timestamp != rhs.timestamp {
            return lhs.timestamp > rhs.timestamp ? lhs : rhs
        }

        let lhsAccuracy = lhs.horizontalAccuracy.isFinite && lhs.horizontalAccuracy > 0
            ? lhs.horizontalAccuracy
            : .infinity
        let rhsAccuracy = rhs.horizontalAccuracy.isFinite && rhs.horizontalAccuracy > 0
            ? rhs.horizontalAccuracy
            : .infinity
        if lhsAccuracy != rhsAccuracy {
            return lhsAccuracy < rhsAccuracy ? lhs : rhs
        }
        if lhs.source.rawValue != rhs.source.rawValue {
            return lhs.source.rawValue < rhs.source.rawValue ? lhs : rhs
        }
        if lhs.latitude != rhs.latitude {
            return lhs.latitude < rhs.latitude ? lhs : rhs
        }
        if lhs.longitude != rhs.longitude {
            return lhs.longitude < rhs.longitude ? lhs : rhs
        }
        if (lhs.measuredHorizontalAccuracy == nil) != (rhs.measuredHorizontalAccuracy == nil) {
            return lhs.measuredHorizontalAccuracy == nil ? rhs : lhs
        }
        if (lhs.measuredAltitude == nil) != (rhs.measuredAltitude == nil) {
            return lhs.measuredAltitude == nil ? rhs : lhs
        }
        if lhs.altitude != rhs.altitude {
            return lhs.altitude < rhs.altitude ? lhs : rhs
        }
        return lhs
    }

    @discardableResult
    func importPoints(_ importedPoints: [LocationPoint]) throws -> Int {
        try importNewPoints(importedPoints).count
    }

    func importNewPoints(
        _ importedPoints: [LocationPoint],
        context: PointImportContext
    ) throws -> [LocationPoint] {
        try Task.checkCancellation()
        guard context == pointImportContext else {
            throw PointImportError.contextChanged
        }
        return try importNewPoints(importedPoints)
    }

    /// Imports only locations that are not already present and returns the
    /// exact rows committed to the local store. Callers use this result when
    /// marking GPX files dirty, so duplicates from a mixed import cannot make
    /// unrelated days appear to have changed.
    @discardableResult
    func importNewPoints(
        _ importedPoints: [LocationPoint]
    ) throws -> [LocationPoint] {
        guard !importedPoints.isEmpty else { return [] }
        guard !persistenceIsBlocked else {
            throw PointImportError.storageUnavailable(persistenceError ?? L10n.text("地点存储已暂停"))
        }
        guard !isLoadingHistory else {
            throw PointImportError.storageUnavailable(L10n.text("地点历史仍在载入，请稍后重试"))
        }

        var batchIDs = Set<UUID>()
        batchIDs.reserveCapacity(importedPoints.count)

        let sortedIncoming = importedPoints
            .filter(\.canBeWrittenToGPX)
            .sorted(by: { $0.timestamp < $1.timestamp })
        guard let firstIncoming = sortedIncoming.first,
              let lastIncoming = sortedIncoming.last else {
            return []
        }

        // Fractional seconds belong to the duplicate boundary, not just its
        // index. Rounding these bounds can omit an existing point within 2 s.
        let minWindow = firstIncoming.timestamp.addingTimeInterval(-2)
        let maxWindow = lastIncoming.timestamp.addingTimeInterval(2)
        let firstExistingInWindow = lowerBound(for: minWindow)
        let firstAfterWindow = upperBound(for: maxWindow)

        // Collect existing stationary carry-forward points in the window and
        // evaluate all incoming real observations before incoming stationary
        // estimates so no inferred stationary point can drop a real observation
        // in the same batch. Run a bounded fixed-point check so an existing
        // stationary point is excluded from proximity dedup if and only if
        // `StationaryCarryForwardPolicy.canonicalized` discards it.
        var existingStationaryTimestamps: Set<Date> = []
        var existingStationaryIDs: Set<UUID> = []
        for index in firstExistingInWindow..<firstAfterWindow {
            let point = points[index]
            if point.source == .stationaryInterval {
                existingStationaryTimestamps.insert(point.timestamp)
                existingStationaryIDs.insert(point.id)
            }
        }
        let hasIncomingStationary = sortedIncoming.contains { $0.source == .stationaryInterval }
        let hasAnyStationary = !existingStationaryIDs.isEmpty || hasIncomingStationary
        let orderedIncoming: [LocationPoint]
        if !hasAnyStationary {
            orderedIncoming = sortedIncoming
        } else {
            var existingSupersedingReal: [LocationPoint] = []
            var otherReal: [LocationPoint] = []
            var incomingStationary: [LocationPoint] = []
            for point in sortedIncoming {
                if point.source == .stationaryInterval {
                    incomingStationary.append(point)
                } else if existingStationaryTimestamps.contains(point.timestamp) {
                    existingSupersedingReal.append(point)
                } else {
                    otherReal.append(point)
                }
            }
            orderedIncoming = existingSupersedingReal + otherReal + incomingStationary
        }

        // Finite floating-point keys avoid overflowing Int for extreme dates.
        // Floor keeps a 2 s neighborhood within two buckets across epoch zero.
        // Each existing stationary point transitions strictly forward along an
        // acyclic lattice: neutral -> evicted -> pinned -> cycleEvicted,
        // guaranteeing termination while preventing a 2-cycle stationary point
        // (killed when kept, resurrected when evicted) from dropping real fixes.
        var evictedStationaryIDs: Set<UUID> = []
        var pinnedStationaryIDs: Set<UUID> = []
        var cycleEvictedStationaryIDs: Set<UUID> = []
        var additions: [LocationPoint] = []
        while true {
            var pointsBySecond: [TimeInterval: [LocationPoint]] = [:]
            pointsBySecond.reserveCapacity(max(0, firstAfterWindow - firstExistingInWindow) / 4 + 1)
            for index in firstExistingInWindow..<firstAfterWindow {
                let point = points[index]
                if evictedStationaryIDs.contains(point.id)
                    || cycleEvictedStationaryIDs.contains(point.id) {
                    continue
                }
                pointsBySecond[point.timestamp.timeIntervalSince1970.rounded(.down), default: []].append(point)
            }

            var passAdditions: [LocationPoint] = []
            passAdditions.reserveCapacity(importedPoints.count)
            var passBatchIDs: Set<UUID> = []
            var skippedDueToStationary = false

            for var point in orderedIncoming {
                guard pointIndexByID[point.id] == nil,
                      !passBatchIDs.contains(point.id) else { continue }

                let second = point.timestamp.timeIntervalSince1970.rounded(.down)
                // Never let a same-batch stationary estimate pollute pointsBySecond
                // when a real observation at the exact same timestamp is already present.
                if point.source == .stationaryInterval,
                   pointsBySecond[second]?.contains(where: {
                       $0.source != .stationaryInterval && $0.timestamp == point.timestamp
                   }) == true {
                    continue
                }
                var matchedNonStationary = false
                var matchedStationary = false
                for offset in -2...2 {
                    let nearbySecond = second + TimeInterval(offset)
                    guard let nearbyPoints = pointsBySecond[nearbySecond] else { continue }
                    for existing in nearbyPoints {
                        // A real observation at the exact same timestamp must
                        // supersede an inferred stationary carry-forward estimate
                        // rather than being dropped by proximity deduplication.
                        if point.source != .stationaryInterval,
                           existing.source == .stationaryInterval,
                           existing.timestamp == point.timestamp {
                            continue
                        }
                        if abs(existing.timestamp.timeIntervalSince(point.timestamp)) <= 2,
                           existing.distance(to: point) < 20 {
                            if existing.source == .stationaryInterval {
                                matchedStationary = true
                            } else {
                                matchedNonStationary = true
                                break
                            }
                        }
                    }
                    if matchedNonStationary { break }
                }
                if matchedNonStationary { continue }
                if matchedStationary {
                    skippedDueToStationary = true
                    continue
                }

                point.needsUpload = storageMode.usesICloud
                passAdditions.append(point)
                passBatchIDs.insert(point.id)
                if point.source != .stationaryInterval {
                    pointsBySecond[second]?.removeAll { existing in
                        existing.source == .stationaryInterval
                            && existing.timestamp == point.timestamp
                    }
                }
                pointsBySecond[second, default: []].append(point)
            }

            if hasAnyStationary {
                passAdditions.sort(by: Self.chronologicalOrder)
            }
            if !evictedStationaryIDs.isEmpty
                || !pinnedStationaryIDs.isEmpty
                || (skippedDueToStationary && !existingStationaryIDs.isEmpty) {
                let canonical = StationaryCarryForwardPolicy.canonicalized(
                    Self.mergedChronological(points, passAdditions)
                )
                let retainedIDs = Set(canonical.map(\.id))
                // 1. evicted -> pinned: if canonicalization still retains an
                // evicted stationary point, restore it to verify stability.
                let stillRetainedEvictions = evictedStationaryIDs.intersection(retainedIDs)
                if !stillRetainedEvictions.isEmpty {
                    evictedStationaryIDs.subtract(stillRetainedEvictions)
                    pinnedStationaryIDs.formUnion(stillRetainedEvictions)
                    continue
                }
                // 2. pinned -> cycleEvicted: if a restored (pinned) stationary
                // point is discarded again, it was in a 2-cycle (unable to
                // survive without the points it blocked); permanently evict it
                // so valid real observations are not dropped.
                let discardedPinned = pinnedStationaryIDs.subtracting(retainedIDs)
                if !discardedPinned.isEmpty {
                    pinnedStationaryIDs.subtract(discardedPinned)
                    cycleEvictedStationaryIDs.formUnion(discardedPinned)
                    continue
                }
                // 3. neutral -> evicted: evict newly invalidated stationary points.
                if skippedDueToStationary {
                    let newlyDiscardedExistingStationary = existingStationaryIDs
                        .subtracting(retainedIDs)
                        .subtracting(evictedStationaryIDs)
                        .subtracting(pinnedStationaryIDs)
                        .subtracting(cycleEvictedStationaryIDs)
                    if !newlyDiscardedExistingStationary.isEmpty {
                        evictedStationaryIDs.formUnion(newlyDiscardedExistingStationary)
                        continue
                    }
                }
            }
            additions = passAdditions
            break
        }

        guard !additions.isEmpty else { return [] }
        let candidate = StationaryCarryForwardPolicy.canonicalized(
            Self.mergedChronological(points, additions)
        )
        let retainedIDs = Set(candidate.map(\.id))
        let committed = additions.filter { retainedIDs.contains($0.id) }
        guard !committed.isEmpty else { return [] }
        let discardedExistingIDs = Set(points.map(\.id))
            .subtracting(retainedIDs)
        do {
            try persistIncremental(
                upserting: committed,
                deleting: discardedExistingIDs,
                retractingStationary: Self.invalidatedStationaryPoints(
                    candidates: points.filter { discardedExistingIDs.contains($0.id) },
                    retainedPoints: candidate)
            ) {
                self.replacePublishedPoints(candidate)
            }
            return committed
        } catch {
            throw PointImportError.storageUnavailable(
                persistenceError ?? error.localizedDescription
            )
        }
    }

    func migrationPoints(fromCloudAccountScope scope: String) throws -> [LocationPoint] {
        guard Self.isValidAccountScope(scope) else {
            throw AccountScopeError.changed
        }
        return try readPoints(from: scopedFileURL(for: scope))
    }

    func cloudChangeTokenData(
        accountScope: String,
        environment: String
    ) throws -> Data? {
        try requireAccountScope(accountScope)
        // iCloud-only intentionally does not retain a full local replica. It
        // must replay the zone from the beginning after every cold launch.
        guard storageMode.retainsLocalCopy else { return nil }
        return try database(for: fileURL).stateData(
            forKey: stateKey(Key.cloudChangeToken, environment: environment)
        )
    }

    /// A local clear replaces this generation in the same SQLite transaction
    /// that erases the cloud token. An in-memory paginated pull must belong to
    /// this exact replica before it may be resumed or merged.
    func cloudLocalReplicaGenerationData(accountScope: String) throws -> Data? {
        try requireAccountScope(accountScope)
        return try database(for: fileURL).stateData(
            forKey: Key.localReplicaGeneration
        )
    }

    func clearCloudChangeToken(
        accountScope: String,
        environment: String
    ) throws {
        try requireAccountScope(accountScope)
        guard storageMode.retainsLocalCopy else { return }
        try database(for: fileURL).apply(
            upserting: [],
            deleting: [],
            markingUploaded: [],
            stateUpdate: (
                stateKey(Key.cloudChangeToken, environment: environment),
                nil
            )
        )
    }

    func hasCompletedLegacyCloudMigration(
        accountScope: String,
        environment: String
    ) throws -> Bool {
        try requireAccountScope(accountScope)
        return try database(for: fileURL).stateData(
            forKey: stateKey(Key.legacyCloudMigration, environment: environment)
        ) == Data([1])
    }

    func hasPendingRecoverySkipLegacyDefaultZoneImport(
        accountScope: String,
        environment: String
    ) throws -> Bool {
        try requireAccountScope(accountScope)
        return try database(for: fileURL).stateData(
            forKey: stateKey(
                Key.skipLegacyDefaultZoneImportOnRecovery,
                environment: environment
            )
        ) == Data([1])
    }

    func markLegacyCloudMigrationCompleted(
        accountScope: String,
        environment: String
    ) throws {
        try requireAccountScope(accountScope)
        try database(for: fileURL).updateStateKeys([
            (
                stateKey(Key.legacyCloudMigration, environment: environment),
                Data([1])
            ),
            (
                stateKey(
                    Key.skipLegacyDefaultZoneImportOnRecovery,
                    environment: environment
                ),
                nil
            )
        ])
    }

    func hasEstablishedCloudZone(
        accountScope: String,
        environment: String
    ) throws -> Bool {
        try requireAccountScope(accountScope)
        return try database(for: fileURL).stateData(
            forKey: stateKey(Key.cloudZoneEstablished, environment: environment)
        ) == Data([1])
    }

    func markCloudZoneEstablished(
        accountScope: String,
        environment: String
    ) throws {
        try requireAccountScope(accountScope)
        try database(for: fileURL).apply(
            upserting: [],
            deleting: [],
            markingUploaded: [],
            stateUpdate: (
                stateKey(Key.cloudZoneEstablished, environment: environment),
                Data([1])
            )
        )
    }

    func clearCloudZoneRecoveryState(
        accountScope: String,
        environment: String,
        skipLegacyDefaultZoneImport: Bool = true,
        requeueLocalPointsForUpload: Bool = false
    ) throws {
        try requireAccountScope(accountScope)
        guard storageMode.usesICloud,
              fileURL.standardizedFileURL == scopedFileURL(for: accountScope).standardizedFileURL else {
            throw AccountScopeError.changed
        }
        let stateUpdates: [(key: String, value: Data?)] = [
            (stateKey(Key.cloudZoneEstablished, environment: environment), nil),
            (stateKey(Key.legacyCloudMigration, environment: environment), nil),
            (stateKey(Key.cloudChangeToken, environment: environment), nil),
            (
                stateKey(
                    Key.skipLegacyDefaultZoneImportOnRecovery,
                    environment: environment
                ),
                skipLegacyDefaultZoneImport ? Data([1]) : nil
            )
        ]
        guard requeueLocalPointsForUpload else {
            try database(for: fileURL).updateStateKeys(stateUpdates)
            return
        }
        guard !persistenceIsBlocked else {
            throw AccountScopeError.localCacheUnavailable(
                persistenceError ?? L10n.text("地点存储已暂停")
            )
        }
        guard !isLoadingHistory else {
            throw AccountScopeError.localCacheUnavailable(
                L10n.text("地点历史仍在载入，请稍后重试")
            )
        }
        // In iCloud-only mode, previously synced points live in memory without
        // SQLite rows. Persist them as pending so keep-local recovery cannot
        // lose them against an already-recreated cloud zone.
        let pointsToRequeue: [LocationPoint] = storageMode.retainsLocalCopy
            ? []
            : points.compactMap { point in
                guard !point.needsUpload, point.canBeWrittenToGPX else { return nil }
                var updated = point
                updated.needsUpload = true
                return updated
            }
        try database(for: fileURL).prepareKeepLocalZoneRecovery(
            upserting: pointsToRequeue,
            stateUpdates: stateUpdates,
            generationStateUpdate: (
                Key.localReplicaGeneration,
                Data(UUID().uuidString.utf8)
            )
        )
        completedFullSnapshotScopeForGPX = nil
        destinationWriteRevision &+= 1
        historyContextGeneration &+= 1
        if points.contains(where: { !$0.needsUpload }) {
            let requeued = points.map { point -> LocationPoint in
                guard !point.needsUpload else { return point }
                var updated = point
                updated.needsUpload = true
                return updated
            }
            replacePublishedPoints(requeued)
        }
        persistenceError = nil
    }

    func clearCurrentCloudAccountCacheForZoneRecovery(
        accountScope: String,
        environment: String,
        skipLegacyDefaultZoneImport: Bool = true
    ) throws {
        try requireAccountScope(accountScope)
        guard storageMode.usesICloud,
              fileURL.standardizedFileURL == scopedFileURL(for: accountScope).standardizedFileURL else {
            throw AccountScopeError.changed
        }
        guard !persistenceIsBlocked else {
            throw AccountScopeError.localCacheUnavailable(
                persistenceError ?? L10n.text("地点存储已暂停")
            )
        }
        guard !isLoadingHistory else {
            throw AccountScopeError.localCacheUnavailable(
                L10n.text("地点历史仍在载入，请稍后重试")
            )
        }

        // Remove only a legacy JSON recovery copy strictly belonging to this
        // account scope. Never touch other accounts' stores, locations-local,
        // legacy locations.json, staging files, or LocalHistoryBackups.
        let scopedJSON = fileURL.deletingPathExtension()
            .appendingPathExtension("json")
        if scopedJSON.standardizedFileURL != legacyFileURL.standardizedFileURL,
           FileManager.default.fileExists(atPath: scopedJSON.path) {
            try FileManager.default.removeItem(at: scopedJSON)
        }

        let database = try database(for: fileURL)
        var keysToDelete = [
            stateKey(Key.cloudZoneEstablished, environment: environment),
            stateKey(Key.legacyCloudMigration, environment: environment),
            stateKey(Key.cloudChangeToken, environment: environment),
            Key.pendingStationaryBackfillWindow
        ]
        var stateValuesToSet: [(key: String, value: Data)] = []
        if skipLegacyDefaultZoneImport {
            stateValuesToSet.append((
                stateKey(
                    Key.skipLegacyDefaultZoneImportOnRecovery,
                    environment: environment
                ),
                Data([1])
            ))
        } else {
            keysToDelete.append(
                stateKey(
                    Key.skipLegacyDefaultZoneImportOnRecovery,
                    environment: environment
                )
            )
        }
        try database.deleteAllPointsAndState(
            keys: keysToDelete,
            settingStateValues: stateValuesToSet,
            generationStateUpdate: (
                Key.localReplicaGeneration,
                Data(UUID().uuidString.utf8)
            )
        )
        completedFullSnapshotScopeForGPX = nil
        destinationWriteRevision &+= 1
        historyContextGeneration &+= 1
        replacePublishedPoints([])
        persistenceError = nil
    }

    func pendingUpload(
        limit: Int = 200,
        accountScope: String
    ) throws -> [LocationPoint] {
        try requireAccountScope(accountScope)
        guard limit > 0 else { return [] }
        return try database(for: fileURL).loadPending(limit: limit)
    }

    func pendingUploadEntries(
        limit: Int = 200,
        accountScope: String
    ) throws -> [PendingLocationUpload] {
        try requireAccountScope(accountScope)
        guard limit > 0 else { return [] }
        return try database(for: fileURL).loadPendingEntries(limit: limit)
    }

    func pendingUploadEntriesInBackground(
        limit: Int = 200,
        accountScope: String
    ) async throws -> [PendingLocationUpload] {
        try requireAccountScope(accountScope)
        guard limit > 0 else { return [] }
        let databaseURL = fileURL
        let pending = try await Task.detached(priority: .userInitiated) {
            try LocationPointDatabase(url: databaseURL)
                .loadPendingEntriesPrioritizingLatest(limit: limit)
        }.value
        try requireAccountScope(accountScope)
        return pending
    }

    func pendingUploadInBackground(
        limit: Int = 200,
        accountScope: String
    ) async throws -> [LocationPoint] {
        try requireAccountScope(accountScope)
        guard limit > 0 else { return [] }
        let databaseURL = fileURL
        let pending = try await Task.detached(priority: .userInitiated) {
            try LocationPointDatabase(url: databaseURL).loadPending(limit: limit)
        }.value
        try requireAccountScope(accountScope)
        return pending
    }

    func markUploaded(
        snapshots: [LocationPoint],
        accountScope: String
    ) throws {
        try requireAccountScope(accountScope)
        let groupingCalendar = calendar
        ensureTrackIndexUsesCurrentTimeZone(using: groupingCalendar)
        publishPendingTrackTimeZoneChangeIfNeeded()
        var acknowledgedIDs: Set<UUID> = []
        var acknowledgedIndices: [Int] = []
        for snapshot in snapshots {
            guard let index = pointIndexByID[snapshot.id],
                  points[index].needsUpload,
                  points[index].cloudPayloadVersion == snapshot.cloudPayloadVersion else {
                continue
            }
            if acknowledgedIDs.insert(snapshot.id).inserted {
                acknowledgedIndices.append(index)
            }
        }
        guard !acknowledgedIDs.isEmpty else { return }
        let persistedIDs = storageMode.retainsLocalCopy ? acknowledgedIDs : []
        let deletedIDs = storageMode.retainsLocalCopy ? [] : acknowledgedIDs
        try persistIncremental(
            deleting: deletedIDs,
            markingUploaded: persistedIDs
        ) {
            var affectedDays: Set<Date> = []
            for index in acknowledgedIndices {
                self.points[index].needsUpload = false
                affectedDays.insert(
                    groupingCalendar.startOfDay(
                        for: self.points[index].timestamp
                    )
                )
            }
            self.cachedPendingUploadCount = max(
                0,
                self.cachedPendingUploadCount - acknowledgedIndices.count
            )
            self.cachedHasPendingUpload = self.cachedPendingUploadCount > 0
            self.refreshCachedDays(affectedDays)
            self.changeRevision &+= 1
        }
    }

    static func applyingUploadAcknowledgements(
        localPoints: [LocationPoint],
        uploadedSnapshots: [LocationPoint]
    ) -> [LocationPoint] {
        guard !uploadedSnapshots.isEmpty else { return localPoints }

        var uploadedVersionsByID: [UUID: CloudPayloadVersion] = [:]
        for snapshot in uploadedSnapshots {
            uploadedVersionsByID[snapshot.id] = snapshot.cloudPayloadVersion
        }

        return localPoints.map { point in
            guard point.needsUpload,
                  uploadedVersionsByID[point.id] == point.cloudPayloadVersion else {
                return point
            }
            var acknowledged = point
            acknowledged.needsUpload = false
            return acknowledged
        }
    }

    func nearestPoint(to date: Date, maximumInterval: TimeInterval) -> LocationPoint? {
        LocationPoint.nearest(to: date, in: points, maximumInterval: maximumInterval)
    }

    @discardableResult
    func removeAll() -> Bool {
        guard !persistenceIsBlocked, !isLoadingHistory else { return false }
        do {
            try removeRetainedHistoryCopiesBeforeClear()
            let database = try database(for: fileURL)
            try database.deleteAllPointsAndState(keys: [
                stateKey(Key.cloudChangeToken, environment: "development"),
                stateKey(Key.cloudChangeToken, environment: "production")
            ], generationStateUpdate: (
                Key.localReplicaGeneration,
                Data(UUID().uuidString.utf8)
            ))
            historyContextGeneration &+= 1
            replacePublishedPoints([])
            persistenceError = nil
            return true
        } catch {
            persistenceError = L10n.format("清除本机地点失败：%@", error.localizedDescription)
            return false
        }
    }

    private func removeRetainedHistoryCopiesBeforeClear() throws {
        // JSON files are migration/recovery copies, not the active SQLite
        // database. Remove them before the transactional clear so a crash can
        // never leave a readable pre-clear copy after reporting success.
        let currentJSON = fileURL.deletingPathExtension()
            .appendingPathExtension("json")
        for copyURL in Set([currentJSON, legacyFileURL])
        where FileManager.default.fileExists(atPath: copyURL.path) {
            try FileManager.default.removeItem(at: copyURL)
        }

        let currentQuarantinePrefix = fileURL.lastPathComponent + ".quarantine-"
        for item in try FileManager.default.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: nil
        ) where item.lastPathComponent.hasPrefix(currentQuarantinePrefix) {
            try FileManager.default.removeItem(at: item)
        }

        for retainedStore in try locationStoreURLs(in: baseURL)
        where retainedStore.standardizedFileURL != fileURL.standardizedFileURL {
            try removeStorage(at: retainedStore)
        }
        let localHistoryBackupsDir = baseURL.appendingPathComponent(
            Self.localHistoryBackupsDirectoryName,
            isDirectory: true
        )
        if FileManager.default.fileExists(atPath: localHistoryBackupsDir.path) {
            try FileManager.default.removeItem(at: localHistoryBackupsDir)
        }

        // An interrupted v1 directory migration can leave a full, readable
        // duplicate in the sibling legacy/active directory. Restrict
        // cleanup to files whose exact prefix belongs to the location store.
        let siblingName: String? = switch baseURL.lastPathComponent {
        case AppIdentity.storageFolderName where AppIdentity.storageFolderName != "ShutterMap":
            "ShutterMap"
        case "ShutterMap" where AppIdentity.storageFolderName != "ShutterMap":
            AppIdentity.storageFolderName
        default: nil
        }
        guard let siblingName else { return }
        let sibling = baseURL.deletingLastPathComponent()
            .appendingPathComponent(siblingName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: sibling.path) else { return }

        for siblingStore in try locationStoreURLs(in: sibling) {
            try removeStorage(at: siblingStore)
        }
        let siblingHistoryBackupsDir = sibling.appendingPathComponent(
            Self.localHistoryBackupsDirectoryName,
            isDirectory: true
        )
        if FileManager.default.fileExists(atPath: siblingHistoryBackupsDir.path) {
            try FileManager.default.removeItem(at: siblingHistoryBackupsDir)
        }
    }

    private func locationStoreURLs(in directory: URL) throws -> Set<URL> {
        var stores: Set<URL> = []
        for item in try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) {
            let name = item.lastPathComponent
            guard name.hasPrefix("locations") else { continue }
            if name.hasSuffix(".sqlite") {
                stores.insert(item)
            } else if name.hasSuffix(".json") {
                stores.insert(
                    item.deletingPathExtension().appendingPathExtension("sqlite")
                )
            } else if let range = name.range(of: ".sqlite") {
                stores.insert(
                    directory.appendingPathComponent(String(name[..<range.upperBound]))
                )
            }
        }
        return stores
    }

    /// Returns true when the store is in `.localAndICloud` without a confirmed
    /// CloudKit account scope and unloaded persisted history exists on disk
    /// (scoped account stores, legacy v1 JSON, other staging generations, or an
    /// existing local-only store that switching to `.localOnly` would overwrite).
    /// A brand-new user with zero persisted history can still switch offline.
    func requiresCloudAccountBindingBeforeStorageModeSwitch(
        to newMode: LocationStorageMode
    ) -> Bool {
        guard storageMode == .localAndICloud,
              newMode != storageMode,
              activeCloudAccountScope == nil else {
            return false
        }
        return hasUnloadedPersistedHistoryForStorageModeSwitch(to: newMode)
    }

    private func hasPersistedHistory(
        sqliteURL: URL?,
        jsonURL: URL?
    ) -> Bool {
        if let sqliteURL {
            if LocationPointDatabase.hasPendingRecoveryArtifacts(for: sqliteURL) {
                // Fail closed when an interrupted recovery left staging files
                // beside this store (the primary .sqlite may have been removed
                // immediately before installing .recovery-ready).
                return true
            }
            if FileManager.default.fileExists(atPath: sqliteURL.path) {
                do {
                    let probe = try LocationPointDatabase.probePersistedHistoryReadOnly(
                        at: sqliteURL,
                        legacyJSONMigrationKey: Key.legacyJSONMigration
                    )
                    if probe.hasLocationPoints {
                        return true
                    }
                    if let jsonURL,
                       FileManager.default.fileExists(atPath: jsonURL.path),
                       !probe.hasLegacyJSONMigrationMarker {
                        return !(try decodeJSONPoints(from: jsonURL)).isEmpty
                    }
                    return false
                } catch {
                    // Fail closed on an unreadable/corrupt/locked store rather
                    // than silently overwriting or abandoning recoverable history.
                    return true
                }
            }
        }
        if let jsonURL, FileManager.default.fileExists(atPath: jsonURL.path) {
            do {
                return !(try decodeJSONPoints(from: jsonURL)).isEmpty
            } catch {
                return true
            }
        }
        return false
    }

    private func hasPersistedLocalOnlyHistory() -> Bool {
        let localJSON = localOnlyFileURL
            .deletingPathExtension()
            .appendingPathExtension("json")
        return hasPersistedHistory(
            sqliteURL: localOnlyFileURL,
            jsonURL: localJSON
        )
    }

    private func hasUnloadedPersistedHistoryForStorageModeSwitch(
        to newMode: LocationStorageMode
    ) -> Bool {
        let currentPath = fileURL.standardizedFileURL.path

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return true
        }

        // Group candidate stores by stem so a retained legacy JSON backup
        // beside an already-migrated SQLite store is only inspected when its
        // SQLite sibling has not recorded `Key.legacyJSONMigration`, and
        // interrupted recovery sidecars are recognized even if the primary
        // .sqlite file was temporarily removed mid-recovery.
        var sqliteByStem: [String: URL] = [:]
        var jsonByStem: [String: URL] = [:]
        let recoverySuffixes = [".sqlite.recovery-in-progress", ".sqlite.recovery-ready"]
        for item in entries {
            let name = item.lastPathComponent
            guard name.hasPrefix("locations") else { continue }
            var matchedStem: String?
            var matchedSQLiteURL: URL?
            var matchedJSONURL: URL?
            if let recoverySuffix = recoverySuffixes.first(where: { name.hasSuffix($0) }) {
                let stem = String(name.dropLast(recoverySuffix.count))
                matchedStem = stem
                matchedSQLiteURL = baseURL.appendingPathComponent(stem + ".sqlite")
            } else {
                let ext = item.pathExtension
                guard ext == "sqlite" || ext == "json" else { continue }
                let stem = item.deletingPathExtension().lastPathComponent
                matchedStem = stem
                if ext == "sqlite" { matchedSQLiteURL = item }
                else { matchedJSONURL = item }
            }
            guard let stem = matchedStem else { continue }

            if name == "locations.json" {
                // Version 1 unscoped locations.json is only eligible for
                // account migration before any CloudKit scope has ever been
                // recorded (`lastKnownCloudAccountScope == nil`). Once a scope
                // exists, the retained file is an inactive backup and must not
                // block offline mode switches.
                if lastKnownCloudAccountScope == nil {
                    jsonByStem[stem] = item
                }
                continue
            }
            if stem == "locations-local" {
                if newMode == .localOnly {
                    let isLoadedInitialUnboundInstall =
                        fileURL.lastPathComponent == Self.initialUnboundStagingFilename
                        && lastKnownCloudAccountScope == nil
                        && !points.isEmpty
                        && !LocationPointDatabase.hasPendingRecoveryArtifacts(
                            for: localOnlyFileURL
                        )
                    if !isLoadedInitialUnboundInstall {
                        if let matchedSQLiteURL { sqliteByStem[stem] = matchedSQLiteURL }
                        if let matchedJSONURL { jsonByStem[stem] = matchedJSONURL }
                    }
                }
                continue
            }
            if stem.hasPrefix("locations-staging-") {
                if let matchedSQLiteURL, matchedSQLiteURL.standardizedFileURL.path != currentPath {
                    sqliteByStem[stem] = matchedSQLiteURL
                }
                if let matchedJSONURL, matchedJSONURL.standardizedFileURL.path != currentPath {
                    jsonByStem[stem] = matchedJSONURL
                }
                continue
            }
            if stem.hasPrefix("locations-") {
                let suffix = String(stem.dropFirst("locations-".count))
                if Self.isValidAccountScope(suffix) {
                    if let matchedSQLiteURL { sqliteByStem[stem] = matchedSQLiteURL }
                    if let matchedJSONURL { jsonByStem[stem] = matchedJSONURL }
                }
            }
        }

        let stems = Set(sqliteByStem.keys).union(jsonByStem.keys)
        for stem in stems {
            let sqliteURL = sqliteByStem[stem].flatMap {
                $0.standardizedFileURL.path == currentPath ? nil : $0
            }
            let jsonURL = jsonByStem[stem].flatMap {
                $0.standardizedFileURL.path == currentPath ? nil : $0
            }
            if hasPersistedHistory(sqliteURL: sqliteURL, jsonURL: jsonURL) {
                return true
            }
        }
        return false
    }

    func setStorageMode(_ newMode: LocationStorageMode) throws {
        guard newMode != storageMode else { return }
        // An unreadable history is not an empty snapshot. Switching modes
        // must not clear the block and later overwrite the retained database.
        guard !persistenceIsBlocked else {
            throw AccountScopeError.localCacheUnavailable(
                persistenceError ?? L10n.text("地点存储已暂停")
            )
        }
        guard !isLoadingHistory else {
            throw AccountScopeError.localCacheUnavailable(
                L10n.text("地点历史仍在载入，请稍后重试")
            )
        }
        guard !requiresCloudAccountBindingBeforeStorageModeSwitch(to: newMode) else {
            throw AccountScopeError.localCacheUnavailable(
                L10n.text("尚未完成 iCloud 账户确认，请等待同步准备完成或联网后再更改保存位置。")
            )
        }
        if storageMode.usesICloud, newMode == .localOnly,
           points.isEmpty, hasPersistedLocalOnlyHistory() {
            throw AccountScopeError.localCacheUnavailable(
                L10n.text("当前 iCloud 账户暂无已加载的轨迹记录，为避免覆盖本机已有历史记录，已取消更改保存位置。")
            )
        }

        let normalized: [LocationPoint]
        let destination: URL
        if newMode == .localOnly {
            normalized = points.map { point in
                var localPoint = point
                localPoint.needsUpload = false
                return localPoint
            }
            destination = localOnlyFileURL
        } else if storageMode == .localOnly {
            normalized = points.map { point in
                var pendingPoint = point
                pendingPoint.needsUpload = true
                return pendingPoint
            }
            if lastKnownCloudAccountScope == nil,
               !Self.hasAnyEstablishedCloudAccountStore(in: baseURL) {
                destination = baseURL.appendingPathComponent(
                    Self.initialUnboundStagingFilename
                )
            } else {
                destination = Self.makeStagingFileURL(
                    in: baseURL,
                    accountScopeHint: nil
                )
            }
        } else {
            normalized = points
            destination = fileURL
        }

        let persisted = newMode.retainsLocalCopy
            ? normalized
            : normalized.filter(\.needsUpload)
        let sourceJournalScope = gpxJournalScope ?? Self.stagingGPXJournalScope
        let destinationJournalScope = newMode == .localOnly
            ? "local" : activeCloudAccountScope ?? Self.stagingGPXJournalScope
        var transferredGPXChanges = destination != fileURL
            || destinationJournalScope != sourceJournalScope
            ? try gpxMutationChanges(from: fileURL, accountScope: sourceJournalScope)
            : []
        if newMode == .localOnly, destination != fileURL {
            // A correction may already be exported and acknowledged in the
            // cloud destination while the retained local archive still has
            // its old payload. Journal actual same-ID replacements before
            // overwriting that local snapshot, in the same write transaction.
            let legacyJSON = destination.deletingPathExtension().appendingPathExtension("json")
            var previousPoints: [LocationPoint]
            if FileManager.default.fileExists(atPath: destination.path) {
                let previousDatabase = try database(for: destination)
                previousPoints = try previousDatabase.loadAll()
                if try previousDatabase.stateData(forKey: Key.legacyJSONMigration) == nil {
                    previousPoints += try decodeJSONPoints(from: legacyJSON)
                }
            } else {
                previousPoints = try decodeJSONPoints(from: legacyJSON)
            }
            // Legacy JSON may contain more than one payload for a UUID. Keep
            // each exact former payload without assuming identifier uniqueness.
            let previousByID = Dictionary(grouping: previousPoints, by: \.id)
            let normalizedIDs = Set(normalized.map(\.id))
            let displacedLocalPoints = previousPoints.filter { !normalizedIDs.contains($0.id) }
            if !displacedLocalPoints.isEmpty {
                // Preserve independent local-only history as a recoverable GPX
                // snapshot before replacing locations-local.sqlite so switching
                // from a cloud account to Local Only never silently destroys it.
                try archiveDisplacedLocalOnlyBackup(previousPoints: previousPoints)
            }
            for current in normalized where current.canBeWrittenToGPX {
                let currentPayload = GPXExporter.semanticPointPayloads([current])
                for previous in previousByID[current.id] ?? [] {
                    guard GPXExporter.semanticPointPayloads([previous]) != currentPayload else { continue }
                    transferredGPXChanges.append(.init(timestamp: current.timestamp))
                    transferredGPXChanges.append(.init(
                        timestamp: previous.timestamp,
                        supersededID: previous.id,
                        supersededPayload: GPXExporter.semanticPointPayloads([previous]).first
                    ))
                }
            }
            transferredGPXChanges = Self.compactedGPXJournalChanges(transferredGPXChanges)
        }
        let preparesDestructiveCloudCompaction = storageMode == .localAndICloud
            && newMode == .iCloudOnly
        let transitionMarkerURL = baseURL.appendingPathComponent(
            Self.storageModeTransitionMarkerFileName,
            isDirectory: false
        )
        if preparesDestructiveCloudCompaction {
            try Data(Self.localAndICloudToICloudOnlyTransitionMarker.utf8)
                .write(to: transitionMarkerURL, options: .atomic)
        }
        do {
            try writeAndReport(
                persisted,
                to: destination,
                // This snapshot replaces the local destination. Retain its
                // legacy JSON as recovery material without importing it again
                // on the next launch and resurrecting omitted old records.
                stateUpdate: newMode == .localOnly
                    ? (Key.legacyJSONMigration, Data([1])) : nil,
                gpxMutationAccountScope: destinationJournalScope,
                gpxMutationChanges: transferredGPXChanges,
                deduplicatingGPXMutations: true
            )
            // Keep the source journal until its own GPX work is acknowledged.
            // The settings mode is committed by the caller after this returns;
            // acknowledging the source here could lose retry information if
            // the process exits between the two durable commits. A retained
            // source may be replayed later, but exact-payload removal is idempotent.
        } catch {
            if preparesDestructiveCloudCompaction {
                try? FileManager.default.removeItem(at: transitionMarkerURL)
            }
            throw error
        }

        if !preparesDestructiveCloudCompaction,
           FileManager.default.fileExists(atPath: transitionMarkerURL.path) {
            // A previous local+cloud -> iCloud-only transaction may have
            // committed successfully while its marker cleanup was deferred.
            // Once a later transition has durably written its own destination,
            // that old forward-recovery instruction must not override the
            // user's newer choice on the next launch.
            do {
                try FileManager.default.removeItem(at: transitionMarkerURL)
            } catch {
                persistenceError = L10n.format(
                    "保存本地轨迹失败：%@",
                    error.localizedDescription
                )
                throw AccountScopeError.localCacheUnavailable(
                    error.localizedDescription
                )
            }
        }

        var storageModeCommitIsDurable = true
        if preparesDestructiveCloudCompaction {
            // This is phase two. The marker remains when UserDefaults cannot
            // confirm persistence, so launch recovery still forces iCloud-only
            // semantics and therefore a full CloudKit zone replay.
            defaults.set(
                newMode.rawValue,
                forKey: LocationStorageMode.defaultsKey
            )
            storageModeCommitIsDurable = defaults.synchronize()
        }

        let previousFileURL = fileURL
        storageMode = newMode
        currentDatabase = nil
        fileURL = destination
        replacePublishedPoints(normalized)
        persistenceError = nil
        persistenceIsBlocked = false
        if newMode == .localOnly {
            activeCloudAccountScope = nil
            if previousFileURL.lastPathComponent == Self.initialUnboundStagingFilename,
               previousFileURL.standardizedFileURL != destination.standardizedFileURL {
                try? removeStorage(at: previousFileURL)
            }
        }
        if !newMode.retainsLocalCopy {
            removeAbandonedMigrationReplicas(for: nil)
        }
        if preparesDestructiveCloudCompaction, storageModeCommitIsDurable {
            try? FileManager.default.removeItem(at: transitionMarkerURL)
        }
    }

    private var legacyFileURL: URL {
        baseURL.appendingPathComponent("locations.json")
    }

    private var localOnlyFileURL: URL {
        baseURL.appendingPathComponent("locations-local.sqlite")
    }

    private func scopedFileURL(for scope: String) -> URL {
        baseURL.appendingPathComponent("locations-\(scope).sqlite")
    }

    private static let initialUnboundStagingFilename = "locations-staging-initial.sqlite"
    private static let localHistoryBackupsDirectoryName = "LocalHistoryBackups"
    private static let maximumLocalHistoryBackups = 10

    private static func hasAnyEstablishedCloudAccountStore(in directory: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return true
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name == "locations.json" { return true }
            guard name.hasPrefix("locations-") else { continue }
            let stem: String
            if let range = name.range(of: ".sqlite") {
                stem = String(name[..<range.lowerBound])
            } else if name.hasSuffix(".json") {
                stem = String(name.dropLast(".json".count))
            } else {
                stem = entry.deletingPathExtension().lastPathComponent
            }
            if stem.hasPrefix("locations-staging-") {
                let normalizedSQLiteURL = directory.appendingPathComponent(stem + ".sqlite")
                if stagingAccountScopeHint(from: normalizedSQLiteURL) != nil { return true }
                if stem.hasPrefix("locations-staging-unbound-") { return true }
            } else if stem.hasPrefix("locations-"),
                      stem != "locations-local",
                      isValidAccountScope(String(stem.dropFirst("locations-".count))) {
                return true
            }
        }
        return false
    }

    private func archiveDisplacedLocalOnlyBackup(previousPoints: [LocationPoint]) throws {
        let backupsDir = baseURL.appendingPathComponent(
            Self.localHistoryBackupsDirectoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let backupURL = backupsDir.appendingPathComponent(
            "locations-local-backup-\(stamp)-\(shortID).gpx"
        )
        let gpx = GPXExporter.string(
            points: previousPoints,
            name: "ShutterMap Local History Backup",
            preservingPointIdentifiers: true
        )
        try Data(gpx.utf8).write(to: backupURL, options: .atomic)
        pruneExcessLocalHistoryBackups(
            in: backupsDir,
            keepingMostRecent: Self.maximumLocalHistoryBackups,
            preserving: backupURL
        )
    }

    private func pruneExcessLocalHistoryBackups(
        in backupsDir: URL,
        keepingMostRecent limit: Int,
        preserving newestURL: URL
    ) {
        guard limit > 0,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: backupsDir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }
        let newestPath = newestURL.standardizedFileURL.path
        let existing = entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("locations-local-backup-")
                && url.pathExtension == "gpx"
                && url.standardizedFileURL.path != newestPath
        }
        let maxRetainedExisting = max(0, limit - 1)
        guard existing.count > maxRetainedExisting else { return }
        let sorted = existing.sorted { lhs, rhs in
            let lhsValues = try? lhs.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let rhsValues = try? rhs.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let lhsDate = lhsValues?.contentModificationDate ?? lhsValues?.creationDate ?? .distantPast
            let rhsDate = rhsValues?.contentModificationDate ?? rhsValues?.creationDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for obsolete in sorted.dropFirst(maxRetainedExisting) {
            try? FileManager.default.removeItem(at: obsolete)
        }
    }

    private static func makeStagingFileURL(
        in directory: URL,
        accountScopeHint: String?
    ) -> URL {
        let hint = accountScopeHint
            .flatMap { isValidAccountScope($0) ? $0.lowercased() : nil }
            ?? "unbound"
        return directory.appendingPathComponent(
            "locations-staging-\(hint)-\(UUID().uuidString).sqlite"
        )
    }

    private static func stagingAccountScopeHint(from url: URL) -> String? {
        let prefix = "locations-staging-"
        let name = url.lastPathComponent
        let supportedSuffixes = [".sqlite", ".json"]
        guard name.hasPrefix(prefix),
              let suffix = supportedSuffixes.first(where: name.hasSuffix) else {
            return nil
        }

        let payloadStart = name.index(name.startIndex, offsetBy: prefix.count)
        let payloadEnd = name.index(name.endIndex, offsetBy: -suffix.count)
        let payload = name[payloadStart..<payloadEnd]
        guard let separator = payload.firstIndex(of: "-") else {
            return nil
        }

        let scope = String(payload[..<separator]).lowercased()
        let generationStart = payload.index(after: separator)
        let generation = String(payload[generationStart...])
        guard isValidAccountScope(scope), UUID(uuidString: generation) != nil else {
            return nil
        }
        return scope
    }

    private func claimCurrentStaging(for scope: String) throws -> URL {
        let normalizedScope = scope.lowercased()
        guard Self.stagingAccountScopeHint(from: fileURL) != normalizedScope else {
            return fileURL
        }

        let claimedURL = Self.makeStagingFileURL(
            in: baseURL,
            accountScopeHint: normalizedScope
        )
        do {
            var maintenanceLease: LocationPointDatabase.StorageMaintenanceLease?
            if FileManager.default.fileExists(atPath: fileURL.path) {
                maintenanceLease = try database(for: fileURL)
                    .checkpointAndCloseForMove()
            }
            currentDatabase = nil
            defer { maintenanceLease?.finish() }
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try moveStorage(from: fileURL, to: claimedURL)
            }
            fileURL = claimedURL
            return claimedURL
        } catch {
            persistenceError = L10n.format("保存本地轨迹失败：%@", error.localizedDescription)
            throw AccountScopeError.localCacheUnavailable(error.localizedDescription)
        }
    }

    private func recoverableStagingFileURLs(
        matching scope: String,
        excluding excludedURL: URL?
    ) throws -> [URL] {
        let excludedPath = excludedURL?.standardizedFileURL.path
        let normalizedScope = scope.lowercased()
        let candidates = try FileManager.default.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { candidate in
            candidate.standardizedFileURL.path != excludedPath
                && Self.stagingAccountScopeHint(from: candidate) == normalizedScope
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        // A migrated JSON staging generation is deliberately retained as a
        // backup. Prefer its SQLite successor so one generation is recovered
        // only once.
        var preferredByStem: [String: URL] = [:]
        for candidate in candidates {
            let stem = candidate.deletingPathExtension().lastPathComponent
            if preferredByStem[stem]?.pathExtension == "sqlite" { continue }
            preferredByStem[stem] = candidate
        }
        return preferredByStem.values.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
    }

    private static func isValidAccountScope(_ scope: String) -> Bool {
        scope.count == 64 && scope.allSatisfy { $0.isHexDigit }
    }

    private func requireAccountScope(_ expectedScope: String) throws {
        guard activeCloudAccountScope == expectedScope else {
            throw AccountScopeError.changed
        }
    }

    private func commitLocalMutation(_ candidate: [LocationPoint]) -> Bool {
        guard !persistenceIsBlocked else { return false }
        do {
            try commit(candidate)
            return true
        } catch {
            return false
        }
    }

    private func commit(_ candidate: [LocationPoint]) throws {
        let normalized = StationaryCarryForwardPolicy.canonicalized(
            candidate.filter(\.canBeWrittenToGPX)
        )
        try writeAndReport(pointsForLocalPersistence(normalized), to: fileURL)
        replacePublishedPoints(normalized)
        persistenceError = nil
    }

    private func pointsForLocalPersistence(
        _ candidate: [LocationPoint]
    ) -> [LocationPoint] {
        let eligible = candidate.filter(\.canBeWrittenToGPX)
        return storageMode.retainsLocalCopy
            ? eligible
            : eligible.filter(\.needsUpload)
    }

    private func readPoints(from url: URL) throws -> [LocationPoint] {
        if url.pathExtension == "sqlite" {
            let legacyJSON = url.deletingPathExtension().appendingPathExtension("json")
            let databaseExisted = FileManager.default.fileExists(atPath: url.path)
                || LocationPointDatabase.hasPendingRecoveryArtifacts(for: url)
            let legacyExists = FileManager.default.fileExists(atPath: legacyJSON.path)
            let initialMigration: [LocationPoint]? = if !databaseExisted && legacyExists {
                try decodeJSONPoints(from: legacyJSON)
            } else {
                nil
            }
            let database = try database(for: url)
            if legacyExists,
               try database.stateData(forKey: Key.legacyJSONMigration) == nil {
                let migrated = try initialMigration ?? decodeJSONPoints(from: legacyJSON)
                do {
                    try database.importLegacyIfNeeded(
                        migrated,
                        completionStateKey: Key.legacyJSONMigration
                    )
                    let verified = try database.loadAll()
                    guard Set(migrated.map(\.id)).isSubset(of: Set(verified.map(\.id))) else {
                        throw AccountScopeError.localCacheUnavailable(
                            L10n.text("无法验证已保存的地点")
                        )
                    }
                    return try Self.removeVeryCoarseHistory(
                        from: verified,
                        database: database
                    )
                } catch {
                    let importError = error
                    currentDatabase = nil
                    // Remove only a database created by this failed import.
                    // A pre-existing SQLite/WAL group may contain history not
                    // present in the retained JSON recovery copy.
                    if !databaseExisted {
                        do {
                            try removeStorage(at: url)
                        } catch {
                            throw AccountScopeError.localCacheUnavailable(
                                L10n.text("无法安全清理本机地点")
                            )
                        }
                    }
                    throw importError
                }
            }
            return try Self.removeVeryCoarseHistory(
                from: database.loadAll(),
                database: database
            )
        }
        return try decodeJSONPoints(from: url)
    }

    private func gpxMutationChanges(
        from url: URL,
        accountScope: String
    ) throws -> [GPXMutationJournalChange] {
        let sqliteURL = url.pathExtension == "json"
            ? url.deletingPathExtension().appendingPathExtension("sqlite") : url
        guard FileManager.default.fileExists(atPath: sqliteURL.path) else { return [] }
        return try database(for: sqliteURL).pendingGPXMutations(accountScope: accountScope)
            .map(GPXMutationJournalChange.init(pendingMutation:))
    }

    private func write(
        _ points: [LocationPoint],
        to url: URL,
        stateUpdate: (key: String, value: Data?)? = nil,
        gpxMutationAccountScope: String? = nil,
        gpxMutationChanges: [GPXMutationJournalChange] = [],
        deduplicatingGPXMutations: Bool = false
    ) throws {
        if url.pathExtension == "sqlite" {
            try database(for: url).replaceAll(
                with: points,
                stateUpdate: stateUpdate,
                gpxMutationAccountScope: gpxMutationAccountScope,
                gpxMutationChanges: gpxMutationChanges,
                deduplicatingGPXMutations: deduplicatingGPXMutations
            )
        } else {
            let data = try encoder.encode(points)
            try data.write(to: url, options: [.atomic])
        }
    }

    private func writeAndReport(
        _ points: [LocationPoint],
        to url: URL,
        stateUpdate: (key: String, value: Data?)? = nil,
        gpxMutationAccountScope: String? = nil,
        gpxMutationChanges: [GPXMutationJournalChange] = [],
        deduplicatingGPXMutations: Bool = false
    ) throws {
        do {
            try write(
                points,
                to: url,
                stateUpdate: stateUpdate,
                gpxMutationAccountScope: gpxMutationAccountScope,
                gpxMutationChanges: gpxMutationChanges,
                deduplicatingGPXMutations: deduplicatingGPXMutations
            )
            if Self.stagingAccountScopeHint(from: url) == nil,
               !url.lastPathComponent.hasPrefix("locations-staging-"),
               !url.lastPathComponent.hasPrefix("locations-migrating-") {
                destinationWriteRevision &+= 1
            }
        } catch {
            persistenceError = L10n.format("保存本地轨迹失败：%@", error.localizedDescription)
            throw error
        }
    }

    private func decodeJSONPoints(from url: URL) throws -> [LocationPoint] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try decoder.decode([LocationPoint].self, from: Data(contentsOf: url))
            .filter(\.canBeWrittenToGPX)
            .sorted(by: Self.chronologicalOrder)
    }

    nonisolated private static func decodeLegacyJSONPoints(
        from url: URL
    ) throws -> [LocationPoint] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([LocationPoint].self, from: Data(contentsOf: url))
            .filter(\.canBeWrittenToGPX)
            .sorted(by: chronologicalOrder)
    }

    nonisolated private static func loadLocalHistoryAndMigrateIfNeeded(
        from sqliteURL: URL
    ) throws -> [LocationPoint] {
        let legacyJSON = sqliteURL
            .deletingPathExtension()
            .appendingPathExtension("json")
        let databaseExisted = FileManager.default.fileExists(atPath: sqliteURL.path)
        let legacyExists = FileManager.default.fileExists(atPath: legacyJSON.path)
        let initialMigration: [LocationPoint]? = if !databaseExisted && legacyExists {
            try decodeLegacyJSONPoints(from: legacyJSON)
        } else {
            nil
        }
        do {
            let database = try LocationPointDatabase(url: sqliteURL)
            if legacyExists,
               try database.stateData(forKey: Key.legacyJSONMigration) == nil {
                let migrated = try initialMigration
                    ?? decodeLegacyJSONPoints(from: legacyJSON)
                try database.importLegacyIfNeeded(
                    migrated,
                    completionStateKey: Key.legacyJSONMigration
                )
                let verified = try database.loadAll()
                guard Set(migrated.map(\.id)).isSubset(of: Set(verified.map(\.id))) else {
                    throw AccountScopeError.localCacheUnavailable(
                        L10n.text("无法验证已保存的地点")
                    )
                }
                return try removeVeryCoarseHistory(
                    from: verified,
                    database: database
                )
            }
            return try removeVeryCoarseHistory(
                from: database.loadAll(),
                database: database
            )
        } catch {
            // Keep every SQLite/WAL file on failure. A foreground location may
            // have created or updated it while this background migration was
            // decoding the recovery JSON, so deletion is never safe here.
            throw error
        }
    }

    nonisolated private static func chronologicalOrder(
        _ lhs: LocationPoint,
        _ rhs: LocationPoint
    ) -> Bool {
        if lhs.timestamp == rhs.timestamp {
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return lhs.timestamp < rhs.timestamp
    }

    /// Removes legacy coarse rows from the active local replica before they
    /// can be displayed, matched to photos, or uploaded. Cloud snapshots apply
    /// the same filter, so an old server copy cannot reintroduce a map spike.
    nonisolated private static func removeVeryCoarseHistory(
        from points: [LocationPoint],
        database: LocationPointDatabase
    ) throws -> [LocationPoint] {
        let eligible = points.filter(\.canBeWrittenToGPX)
        let retained = StationaryCarryForwardPolicy.canonicalized(eligible)
        let retainedIDs = Set(retained.map(\.id))
        let removedIDs = Set(points.map(\.id)).subtracting(retainedIDs)
        if !removedIDs.isEmpty {
            let name = database.url.deletingPathExtension().lastPathComponent
            let journalScope: String
            if name == "locations-local" {
                journalScope = "local"
            } else if name.hasPrefix("locations-staging-") {
                journalScope = stagingGPXJournalScope
            } else {
                journalScope = String(name.dropFirst("locations-".count))
            }
            let retracted = invalidatedStationaryPoints(
                candidates: eligible.filter { removedIDs.contains($0.id) },
                retainedPoints: retained)
            try database.apply(
                upserting: [], deleting: removedIDs, markingUploaded: [],
                gpxMutationAccountScope: journalScope,
                gpxMutationChanges: retracted.map {
                    .init(timestamp: $0.timestamp, supersededID: $0.id,
                          supersededPayload: GPXExporter.semanticPointPayloads([$0]).first)
                })
        }
        return retained
    }

    private func stateKey(_ base: String, environment: String) -> String {
        "\(base).\(environment)"
    }

    private func insertionIndex(for point: LocationPoint) -> Int {
        var lower = points.startIndex
        var upper = points.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if Self.chronologicalOrder(points[middle], point) {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func lowerBound(for date: Date) -> Int {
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
        return lower
    }

    private func upperBound(for date: Date) -> Int {
        var lower = points.startIndex
        var upper = points.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if points[middle].timestamp <= date {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private static func mergedChronological(
        _ existing: [LocationPoint],
        _ additions: [LocationPoint]
    ) -> [LocationPoint] {
        guard !existing.isEmpty else { return additions }
        guard !additions.isEmpty else { return existing }
        var merged: [LocationPoint] = []
        merged.reserveCapacity(existing.count + additions.count)

        var lhsIndex = 0
        var rhsIndex = 0
        while lhsIndex < existing.count && rhsIndex < additions.count {
            if chronologicalOrder(existing[lhsIndex], additions[rhsIndex]) {
                merged.append(existing[lhsIndex])
                lhsIndex += 1
            } else {
                merged.append(additions[rhsIndex])
                rhsIndex += 1
            }
        }
        if lhsIndex < existing.count {
            merged.append(contentsOf: existing[lhsIndex...])
        }
        if rhsIndex < additions.count {
            merged.append(contentsOf: additions[rhsIndex...])
        }
        return merged
    }

    private func replacePublishedPoints(_ newPoints: [LocationPoint]) {
        let groupingCalendar = calendar
        _ = stageTrackTimeZoneChangeIfNeeded(using: groupingCalendar)
        points = StationaryCarryForwardPolicy.canonicalized(
            newPoints.filter(\.canBeWrittenToGPX)
        )
        rebuildTrackIndex(using: groupingCalendar)
        publishPendingTrackTimeZoneChangeIfNeeded()
        changeRevision &+= 1
    }

    nonisolated private static func prepareSnapshot(
        for points: [LocationPoint],
        calendar: Calendar,
        destinationWriteRevision: UInt64 = 0
    ) -> PreparedPointSnapshot {
        let points = StationaryCarryForwardPolicy.canonicalized(
            points.filter(\.canBeWrittenToGPX)
        )
        let grouped = Dictionary(grouping: points) {
            calendar.startOfDay(for: $0.timestamp)
        }
        let dayTracks = grouped
            .map { DayTrack(day: $0.key, chronologicalPoints: $0.value) }
            .sorted { $0.day > $1.day }
        var pointIndexByID: [UUID: Int] = [:]
        pointIndexByID.reserveCapacity(points.count)
        for (index, point) in points.enumerated() {
            pointIndexByID[point.id] = index
        }
        return PreparedPointSnapshot(
            points: points,
            dayTracks: dayTracks,
            trackIndexByDay: Dictionary(
                uniqueKeysWithValues: dayTracks.enumerated().map { ($0.element.day, $0.offset) }
            ),
            pointIndexByID: pointIndexByID,
            pendingUploadCount: points.lazy.filter(\.needsUpload).count,
            timeZoneIdentifier: calendar.timeZone.identifier,
            destinationWriteRevision: destinationWriteRevision
        )
    }

    private func applyPreparedSnapshot(_ snapshot: PreparedPointSnapshot) {
        _ = stageTrackTimeZoneChangeIfNeeded(
            to: snapshot.timeZoneIdentifier
        )
        points = snapshot.points
        cachedDayTracks = snapshot.dayTracks
        cachedTrackIndexByDay = snapshot.trackIndexByDay
        pointIndexByID = snapshot.pointIndexByID
        cachedLastPoint = snapshot.points.last
        cachedPendingUploadCount = snapshot.pendingUploadCount
        cachedHasPendingUpload = snapshot.pendingUploadCount > 0
        indexedTimeZoneIdentifier = snapshot.timeZoneIdentifier
        ensureTrackIndexUsesCurrentTimeZone(using: calendar)
        publishPendingTrackTimeZoneChangeIfNeeded()
        changeRevision &+= 1
    }

    private func rebuildPointIndex() {
        var rebuilt: [UUID: Int] = [:]
        rebuilt.reserveCapacity(points.count)
        for (index, point) in points.enumerated() {
            rebuilt[point.id] = index
        }
        pointIndexByID = rebuilt
    }

    private func refreshCachedDays(_ days: Set<Date>) {
        guard !days.isEmpty else { return }
        for day in days {
            guard let trackIndex = cachedTrackIndexByDay[day] else { continue }
            let track = cachedDayTracks[trackIndex]
            let refreshed = track.points.compactMap { point -> LocationPoint? in
                guard let index = pointIndexByID[point.id] else { return nil }
                return points[index]
            }
            if refreshed.isEmpty {
                cachedDayTracks.remove(at: trackIndex)
                rebuildDayTrackIndex()
            } else {
                cachedDayTracks[trackIndex].points = refreshed
                // Upload acknowledgement only changes `needsUpload`, which is
                // not rendered. Keep the stable ID so the map does not rebuild
                // its geometry or reset the camera after every cloud upload.
            }
        }
    }

    private func updateTrackIndex(
        replacing oldPoint: LocationPoint?,
        with newPoint: LocationPoint?
    ) {
        let groupingCalendar = calendar
        if stageTrackTimeZoneChangeIfNeeded(using: groupingCalendar) {
            rebuildTrackIndex(using: groupingCalendar)
            publishPendingTrackTimeZoneChangeIfNeeded()
            changeRevision &+= 1
            return
        }

        var affectedDays: Set<Date> = []
        if let oldPoint {
            affectedDays.insert(
                groupingCalendar.startOfDay(for: oldPoint.timestamp)
            )
        }
        if let newPoint {
            affectedDays.insert(
                groupingCalendar.startOfDay(for: newPoint.timestamp)
            )
        }

        for day in affectedDays {
            var trackIndex = cachedTrackIndexByDay[day]
            if trackIndex == nil,
               let newPoint,
               groupingCalendar.startOfDay(for: newPoint.timestamp) == day {
                let insertionIndex = dayTrackInsertionIndex(for: day)
                cachedDayTracks.insert(
                    DayTrack(day: day, chronologicalPoints: []),
                    at: insertionIndex
                )
                rebuildDayTrackIndex()
                trackIndex = insertionIndex
            }
            guard let trackIndex else { continue }
            if let oldPoint {
                cachedDayTracks[trackIndex].points.removeAll { $0.id == oldPoint.id }
            }
            if let newPoint,
               groupingCalendar.startOfDay(for: newPoint.timestamp) == day {
                var lower = cachedDayTracks[trackIndex].points.startIndex
                var upper = cachedDayTracks[trackIndex].points.endIndex
                while lower < upper {
                    let middle = lower + (upper - lower) / 2
                    if Self.chronologicalOrder(
                        cachedDayTracks[trackIndex].points[middle],
                        newPoint
                    ) {
                        lower = middle + 1
                    } else {
                        upper = middle
                    }
                }
                cachedDayTracks[trackIndex].points.insert(newPoint, at: lower)
            }
            if cachedDayTracks[trackIndex].points.isEmpty {
                cachedDayTracks.remove(at: trackIndex)
                rebuildDayTrackIndex()
            } else {
                cachedDayTracks[trackIndex].renderID = UUID()
            }
        }
        cachedLastPoint = points.last
        if oldPoint?.needsUpload == true {
            cachedPendingUploadCount = max(0, cachedPendingUploadCount - 1)
        }
        if newPoint?.needsUpload == true {
            cachedPendingUploadCount += 1
        }
        cachedHasPendingUpload = cachedPendingUploadCount > 0
        indexedTimeZoneIdentifier = groupingCalendar.timeZone.identifier
        changeRevision &+= 1
    }

    private func dayTrackInsertionIndex(for day: Date) -> Int {
        var lower = cachedDayTracks.startIndex
        var upper = cachedDayTracks.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if cachedDayTracks[middle].day > day {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func rebuildDayTrackIndex() {
        var rebuilt: [Date: Int] = [:]
        rebuilt.reserveCapacity(cachedDayTracks.count)
        for (index, track) in cachedDayTracks.enumerated() {
            rebuilt[track.day] = index
        }
        cachedTrackIndexByDay = rebuilt
    }

    @discardableResult
    private func commitIncrementalMutation(
        upserting: [LocationPoint] = [],
        deleting: Set<UUID> = [],
        markingUploaded: Set<UUID> = [],
        markingKnownRemote: Set<UUID> = [],
        retractingStationary: [LocationPoint] = [],
        publish: () -> Void
    ) -> Bool {
        guard !persistenceIsBlocked else { return false }
        do {
            try persistIncremental(
                upserting: upserting,
                deleting: deleting,
                markingUploaded: markingUploaded,
                markingKnownRemote: markingKnownRemote,
                retractingStationary: retractingStationary,
                recordsPendingStationaryBackfill: true,
                publish: publish
            )
            return true
        } catch {
            return false
        }
    }

    private func persistIncremental(
        upserting: [LocationPoint] = [],
        deleting: Set<UUID> = [],
        markingUploaded: Set<UUID> = [],
        markingKnownRemote: Set<UUID> = [],
        retractingStationary: [LocationPoint] = [],
        stateUpdate: (key: String, value: Data?)? = nil,
        recordsPendingStationaryBackfill: Bool = false,
        publish: () -> Void
    ) throws {
        guard !persistenceIsBlocked else {
            throw AccountScopeError.localCacheUnavailable(
                persistenceError ?? L10n.text("地点存储已暂停")
            )
        }
        do {
            let database = try database(for: fileURL)
            var effectiveStateUpdate = stateUpdate
            if recordsPendingStationaryBackfill, effectiveStateUpdate == nil, !hasCompleteHistoryForGPX {
                let localUpserts = upserting.filter {
                    $0.source.isLocalDeviceObservation && $0.canBeWrittenToGPX
                }
                if !localUpserts.isEmpty {
                    var window = (try? database.stateData(
                        forKey: Key.pendingStationaryBackfillWindow
                    )).flatMap {
                        try? JSONDecoder().decode(StationaryBackfillWindow.self, from: $0)
                    }
                    for localPoint in localUpserts {
                        window = window?.merged(with: localPoint.timestamp)
                            ?? StationaryBackfillWindow(
                                earliest: localPoint.timestamp,
                                latest: localPoint.timestamp
                            )
                    }
                    if let encoded = Self.encodeBackfillWindow(window) {
                        effectiveStateUpdate = (Key.pendingStationaryBackfillWindow, encoded)
                    }
                }
            }
            let locallyPersisted = pointsForLocalPersistence(upserting)
            let omittedIDs = Set(upserting.map(\.id))
                .subtracting(locallyPersisted.map(\.id))
            var gpxMutationChanges = upserting
                .filter(\.canBeWrittenToGPX)
                .map { GPXMutationJournalChange(timestamp: $0.timestamp) }
            // The point index describes the pre-commit snapshot. Inspect only
            // upserted identities instead of rebuilding a full-history map for
            // every live location callback.
            for point in upserting {
                guard let previousIndex = pointIndexByID[point.id] else { continue }
                let previous = points[previousIndex]
                if GPXExporter.semanticPointPayloads([previous])
                    != GPXExporter.semanticPointPayloads([point]) {
                    gpxMutationChanges.append(.init(
                        timestamp: previous.timestamp,
                        supersededID: previous.id,
                        supersededPayload: GPXExporter
                            .semanticPointPayloads([previous]).first
                    ))
                }
            }
            for previous in retractingStationary
                where previous.source == .stationaryInterval && deleting.contains(previous.id) {
                gpxMutationChanges.append(.init(
                    timestamp: previous.timestamp,
                    supersededID: previous.id,
                    supersededPayload: GPXExporter.semanticPointPayloads([previous]).first))
            }
            try database.apply(
                upserting: locallyPersisted,
                deleting: deleting.union(omittedIDs),
                markingUploaded: markingUploaded,
                markingKnownRemote: markingKnownRemote,
                stateUpdate: effectiveStateUpdate,
                // A refinement can arrive after local history enters staging
                // but before account resolution. Keep its exact former GPX
                // payload with that generation; public export stays unbound.
                gpxMutationAccountScope: gpxJournalScope ?? Self.stagingGPXJournalScope,
                gpxMutationChanges: Self.compactedGPXJournalChanges(
                    gpxMutationChanges
                )
            )
            publish()
            persistenceError = nil
        } catch {
            persistenceError = L10n.format("保存本地轨迹失败：%@", error.localizedDescription)
            throw error
        }
    }

    private static func compactedGPXJournalChanges(
        _ changes: [GPXMutationJournalChange]
    ) -> [GPXMutationJournalChange] {
        let ordinaryTimes = DailyGPXPlan.compactedMutationTimestamps(
            Set(changes.filter { $0.supersededPayload == nil }.map(\.timestamp))
        )
        // A replaced legacy GPX row may lack a stable UUID. Never compact its
        // exact fingerprint away with an unrelated point in the same bucket.
        return ordinaryTimes.map { .init(timestamp: $0) }
            + changes.filter { $0.supersededPayload != nil }
    }

    private func moveStorage(from source: URL, to destination: URL) throws {
        // claimCurrentStaging checkpoints and closes SQLite first. The main
        // database can then be renamed atomically. Remove every obsolete
        // sidecar before that irreversible rename, while the complete source
        // main database is still available if cleanup fails.
        let sourcePrefix = source.lastPathComponent + ".quarantine-"
        let directoryItems = try FileManager.default.contentsOfDirectory(
            at: source.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )
        try removeStorageArtifacts(
            for: source,
            includingMain: false,
            includingLegacyJSON: true,
            includingQuarantine: false
        )

        try FileManager.default.moveItem(at: source, to: destination)
        // Main rename is the commit point. Switch the live path immediately;
        // no best-effort artifact handling below may send future writes back
        // to the now-missing source path.
        fileURL = destination

        // Preserve damaged originals when possible. Failure only leaves the
        // quarantine at the source name; it never invalidates the committed
        // main-database move or causes a second database to be created there.
        for item in directoryItems where item.lastPathComponent.hasPrefix(sourcePrefix) {
            let suffix = item.lastPathComponent.dropFirst(source.lastPathComponent.count)
            let movedName = destination.lastPathComponent + suffix
            let movedURL = destination.deletingLastPathComponent()
                .appendingPathComponent(movedName, isDirectory: true)
            do {
                try FileManager.default.moveItem(at: item, to: movedURL)
            } catch {
                continue
            }
        }
    }

    private func database(for url: URL) throws -> LocationPointDatabase {
        if let currentDatabase,
           currentDatabase.url.standardizedFileURL == url.standardizedFileURL {
            return currentDatabase
        }
        let opened = try LocationPointDatabase(url: url)
        if url.standardizedFileURL == fileURL.standardizedFileURL {
            currentDatabase = opened
        }
        return opened
    }

    private func removeAbandonedMigrationReplicas(for scope: String?) {
        let prefix = scope.map { "locations-migrating-\($0.lowercased())-" }
            ?? "locations-migrating-"
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        var stores: Set<URL> = []
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix(prefix),
                  let range = name.range(of: ".sqlite") else { continue }
            stores.insert(
                baseURL.appendingPathComponent(String(name[..<range.upperBound]))
            )
        }
        for storeURL in stores {
            try? removeStorage(at: storeURL)
        }
    }

    private func removeStorage(at url: URL) throws {
        let sqliteURL = url.pathExtension == "json"
            ? url.deletingPathExtension().appendingPathExtension("sqlite")
            : url
        let maintenanceLease: LocationPointDatabase.StorageMaintenanceLease
        if let currentDatabase,
           currentDatabase.url.standardizedFileURL == sqliteURL.standardizedFileURL {
            maintenanceLease = try currentDatabase.checkpointAndCloseForMove()
            self.currentDatabase = nil
        } else {
            maintenanceLease = try LocationPointDatabase
                .beginExclusiveStorageMaintenance(at: sqliteURL)
        }
        defer { maintenanceLease.finish() }

        try removeStorageArtifacts(
            for: sqliteURL,
            includingMain: true,
            includingLegacyJSON: true,
            includingQuarantine: true
        )
    }

    private func removeStorageArtifacts(
        for sqliteURL: URL,
        includingMain: Bool,
        includingLegacyJSON: Bool,
        includingQuarantine: Bool
    ) throws {
        var fixedURLs = [
            URL(fileURLWithPath: sqliteURL.path + "-wal"),
            URL(fileURLWithPath: sqliteURL.path + "-shm"),
            URL(fileURLWithPath: sqliteURL.path + "-journal"),
            URL(fileURLWithPath: sqliteURL.path + ".backup-1"),
            URL(fileURLWithPath: sqliteURL.path + ".backup-2"),
            URL(fileURLWithPath: sqliteURL.path + ".backup-generation"),
            URL(fileURLWithPath: sqliteURL.path + ".backup-reset-pending"),
            URL(fileURLWithPath: sqliteURL.path + ".recovery-ready"),
            URL(fileURLWithPath: sqliteURL.path + ".recovery-in-progress")
        ]
        if includingMain { fixedURLs.insert(sqliteURL, at: 0) }
        if includingLegacyJSON {
            fixedURLs.append(
                sqliteURL.deletingPathExtension().appendingPathExtension("json")
            )
        }
        for item in fixedURLs where FileManager.default.fileExists(atPath: item.path) {
            try FileManager.default.removeItem(at: item)
            guard !FileManager.default.fileExists(atPath: item.path) else {
                throw AccountScopeError.localCacheUnavailable(
                    L10n.text("无法安全清理本机地点")
                )
            }
        }

        let directory = sqliteURL.deletingLastPathComponent()
        let temporaryPrefix = sqliteURL.lastPathComponent + ".backup-new-"
        let quarantinePrefix = sqliteURL.lastPathComponent + ".quarantine-"
        for item in try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) where item.lastPathComponent.hasPrefix(temporaryPrefix)
            || (includingQuarantine
                && item.lastPathComponent.hasPrefix(quarantinePrefix)) {
            try FileManager.default.removeItem(at: item)
            guard !FileManager.default.fileExists(atPath: item.path) else {
                throw AccountScopeError.localCacheUnavailable(
                    L10n.text("无法安全清理本机地点")
                )
            }
        }
    }
}
