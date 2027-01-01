import Foundation
import SQLite3
import Darwin

struct PendingLocationUpload: Sendable {
    let point: LocationPoint
    let hasRemoteRecord: Bool
}

struct PendingGPXMutation: Sendable, Equatable {
    let sequence: Int64
    let timestamp: Date
    let supersededID: UUID?
    let supersededPayload: String?
}

struct GPXMutationJournalChange: Sendable, Hashable {
    let timestamp: Date
    let supersededID: UUID?
    let supersededPayload: String?

    init(timestamp: Date, supersededID: UUID? = nil, supersededPayload: String? = nil) {
        self.timestamp = timestamp
        self.supersededID = supersededID
        self.supersededPayload = supersededPayload
    }

    init(pendingMutation: PendingGPXMutation) {
        timestamp = pendingMutation.timestamp
        supersededID = pendingMutation.supersededID
        supersededPayload = pendingMutation.supersededPayload
    }
}

enum LocationPointRowExpectation: Sendable {
    case absent
    case present(LocationPoint)
}

/// Small, dependency-free persistence layer for the location history.
///
/// Each mutation is a transaction against one row (or one bounded batch), so
/// recording a new point does not become slower as the history grows. A store
/// instance is intentionally short-lived; SQLite WAL handles crash recovery
/// and multiple app scenes safely.
final class LocationPointDatabase {
    private struct RemoteExpectationMismatch: Error {}

    enum DatabaseError: LocalizedError {
        case open(String)
        case execute(String)
        case prepare(String)
        case bind(String)
        case step(String)
        case integrity(String)
        case recovery(String)
        case backup(String)

        var errorDescription: String? {
            switch self {
            case .open(let message): L10n.format("无法打开地点数据库：%@", message)
            case .execute(let message): L10n.format("无法更新地点数据库：%@", message)
            case .prepare(let message): L10n.format("无法准备地点数据库：%@", message)
            case .bind(let message): L10n.format("无法写入地点数据库：%@", message)
            case .step(let message): L10n.format("无法读取地点数据库：%@", message)
            case .integrity(let message): L10n.format("地点数据库完整性检查失败：%@", message)
            case .recovery(let message): L10n.format("无法安全恢复地点数据库：%@", message)
            case .backup(let message): L10n.format("无法备份地点数据库：%@", message)
            }
        }
    }

    private final class MaintenanceCoordinator: @unchecked Sendable {
        let lock = NSLock()
        var activeConnections: [String: Int] = [:]
        var blockedPaths: Set<String> = []
    }

    final class StorageMaintenanceLease: @unchecked Sendable {
        private let path: String
        private let stateLock = NSLock()
        private var isFinished = false

        fileprivate init(path: String) {
            self.path = path
        }

        func finish() {
            stateLock.lock()
            guard !isFinished else {
                stateLock.unlock()
                return
            }
            isFinished = true
            stateLock.unlock()
            LocationPointDatabase.endExclusiveStorageMaintenance(path: path)
        }

        deinit {
            finish()
        }
    }

    private enum BackupAfterCommit {
        case routine
        case resetHistory
    }

    private struct RollingBackupJob: Sendable {
        let databasePath: String
        let force: Bool
    }

    private struct BackupResetJob: Sendable {
        let databasePath: String
        let generation: Data
    }

    // An older build can update the Unix column without clearing the optional
    // reference value. Match and sort that row by its current Unix timestamp.
    private static let validTimestampReferenceSQL = """
        CASE WHEN timestamp_reference + \(Date.timeIntervalBetween1970AndReferenceDate) = timestamp
             THEN timestamp_reference END
        """

    private static let transient = unsafeBitCast(
        -1,
        to: sqlite3_destructor_type.self
    )
    private static let maintenanceCoordinator = MaintenanceCoordinator()
    private static let rollingBackupQueue = DispatchQueue(
        label: AppIdentity.namespace + ".location-backup",
        qos: .utility
    )
    private static let rollingBackupInterval: TimeInterval = 24 * 60 * 60
    private static let backupGenerationStateKey =
        "local.rolling-backup-generation.v1"

    let url: URL
    private var database: OpaquePointer?
    private var registeredConnectionPath: String?
    private var maintenanceReady = false
    private(set) var didRecoverFromBackup = false

    init(url: URL, enablesRollingBackups: Bool = true) throws {
        self.url = url
        let connectionPath = url.standardizedFileURL.path

        Self.maintenanceCoordinator.lock.lock()
        do {
            defer { Self.maintenanceCoordinator.lock.unlock() }
            guard !Self.maintenanceCoordinator.blockedPaths.contains(connectionPath) else {
                throw DatabaseError.open(L10n.text("地点数据库正在进行排他维护"))
            }
            try Self.removeAbandonedBackupTemps(at: url)
            try Self.completeInterruptedRecoveryIfNeeded(at: url)
            do {
                try openConnection()
                try validateIntegrity()
            } catch {
                closeHandleOnly()
                guard Self.isIntegrityFailure(error) else { throw error }
                guard Self.maintenanceCoordinator.activeConnections[connectionPath, default: 0] == 0 else {
                    throw DatabaseError.recovery(L10n.text(
                        "数据库正在被其他任务使用，已保留原文件并暂停自动恢复"
                    ))
                }
                guard try Self.restoreLatestValidBackup(at: url) else {
                    throw DatabaseError.recovery(L10n.text(
                        "未找到通过完整性检查的滚动备份，原数据库及 WAL 文件均未修改"
                    ))
                }
                didRecoverFromBackup = true
                try openConnection()
                try validateIntegrity()
            }
            try reconcileBackupResetBarrierWithOpenDatabase()
            Self.maintenanceCoordinator.activeConnections[connectionPath, default: 0] += 1
            registeredConnectionPath = connectionPath
        } catch {
            closeHandleOnly()
            throw error
        }

        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("""
                CREATE TABLE IF NOT EXISTS location_points (
                    id TEXT PRIMARY KEY NOT NULL,
                    timestamp REAL NOT NULL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL,
                    altitude REAL NOT NULL,
                    accuracy REAL NOT NULL,
                    source TEXT NOT NULL,
                    needs_upload INTEGER NOT NULL CHECK(needs_upload IN (0, 1)),
                    has_remote_record INTEGER NOT NULL DEFAULT 0
                        CHECK(has_remote_record IN (0, 1)),
                    missing_measurements INTEGER NOT NULL DEFAULT 0 CHECK(missing_measurements BETWEEN 0 AND 3)
                )
                """)
            if try userVersion() < 2 {
                try transaction {
                    if try !hasColumn("has_remote_record", in: "location_points") {
                        try execute("""
                            ALTER TABLE location_points
                            ADD COLUMN has_remote_record INTEGER NOT NULL DEFAULT 0
                            CHECK(has_remote_record IN (0, 1))
                            """)
                    }
                    // Use user_version rather than column existence as the
                    // migration checkpoint. If the app stopped after ALTER in
                    // an older build, this repair still runs on the next launch.
                    // Version 1 retained needs_upload=false only after CloudKit
                    // acknowledgement, so these rows are known remote records.
                    try execute("""
                        UPDATE location_points
                        SET has_remote_record = 1
                        WHERE needs_upload = 0
                        """)
                    try execute("PRAGMA user_version=2")
                }
            }
            // Numeric columns in existing databases are NOT NULL. Keep their
            // representation, including genuine zeroes, and record absence separately.
            if try !hasColumn("missing_measurements", in: "location_points") {
                try transaction {
                    guard try !hasColumn("missing_measurements", in: "location_points") else { return }
                    try execute("""
                        ALTER TABLE location_points ADD COLUMN missing_measurements INTEGER NOT NULL
                        DEFAULT 0 CHECK(missing_measurements BETWEEN 0 AND 3)
                        """)
                }
            }
            try execute("""
                CREATE INDEX IF NOT EXISTS location_points_timestamp
                ON location_points(timestamp, id)
                """)
            try execute("""
                CREATE INDEX IF NOT EXISTS location_points_pending
                ON location_points(needs_upload, timestamp)
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS sync_state (
                    key TEXT PRIMARY KEY NOT NULL,
                    value BLOB NOT NULL
                )
                """)
            // Keep GPX work in the same durable transaction as the locations
            // and CloudKit checkpoint. A process death after COMMIT can then
            // replay the export without re-downloading an advanced token.
            try execute("""
                CREATE TABLE IF NOT EXISTS gpx_mutation_journal (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    account_scope TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    superseded_id TEXT,
                    superseded_payload TEXT
                )
                """)
            if try !hasColumn("superseded_payload", in: "gpx_mutation_journal") {
                try execute("""
                    ALTER TABLE gpx_mutation_journal
                    ADD COLUMN superseded_payload TEXT
                    """)
            }
            if try !hasColumn("superseded_id", in: "gpx_mutation_journal") {
                try execute("""
                    ALTER TABLE gpx_mutation_journal
                    ADD COLUMN superseded_id TEXT
                    """)
            }
            // Unix seconds remain the indexed, backwards-compatible timestamp.
            // Near the Date reference epoch, conversion to Unix seconds can lose
            // fractional bits. Save those only for rows that need them.
            for table in ["location_points", "gpx_mutation_journal"] {
                if try !hasColumn("timestamp_reference", in: table) {
                    try transaction {
                        guard try !hasColumn("timestamp_reference", in: table) else { return }
                        try execute("ALTER TABLE \(table) ADD COLUMN timestamp_reference REAL")
                    }
                }
            }
            try execute("""
                CREATE INDEX IF NOT EXISTS gpx_mutation_journal_scope_sequence
                ON gpx_mutation_journal(account_scope, sequence)
                """)
            if enablesRollingBackups {
                maintenanceReady = true
                if Self.pendingBackupResetGeneration(at: url) != nil {
                    Self.enqueueRollingBackup(
                        RollingBackupJob(databasePath: url.path, force: true)
                    )
                } else {
                    scheduleRollingBackupIfNeeded()
                }
            }
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func loadAll() throws -> [LocationPoint] {
        try load(sql: """
            SELECT id, timestamp, latitude, longitude, altitude, accuracy,
                   source, needs_upload, missing_measurements, timestamp_reference
            FROM location_points
            ORDER BY timestamp ASC,
                     COALESCE(\(Self.validTimestampReferenceSQL), timestamp - \(Date.timeIntervalBetween1970AndReferenceDate)) ASC, id ASC
            """)
    }

    /// Reads only the physical rows involved in one remote reconciliation.
    /// Small incremental pages reuse one indexed statement; a large snapshot
    /// is faster as one ordered scan than as tens of thousands of point reads.
    func load(recordIDs: Set<UUID>) throws -> [LocationPoint] {
        guard !recordIDs.isEmpty else { return [] }
        if recordIDs.count > 512 {
            return try loadAll().filter { recordIDs.contains($0.id) }
        }
        let statement = try prepare("""
            SELECT id, timestamp, latitude, longitude, altitude, accuracy,
                   source, needs_upload, missing_measurements, timestamp_reference
            FROM location_points WHERE id = ?
            """)
        defer { sqlite3_finalize(statement) }
        var output: [LocationPoint] = []
        output.reserveCapacity(recordIDs.count)
        for id in recordIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(id.uuidString, at: 1, to: statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                output.append(try decodePoint(from: statement))
            case SQLITE_DONE:
                continue
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
        return output
    }

    func loadPending(limit: Int) throws -> [LocationPoint] {
        try loadPendingEntries(limit: limit).map(\.point)
    }

    func loadPendingEntries(limit: Int) throws -> [PendingLocationUpload] {
        guard limit > 0 else { return [] }
        let statement = try prepare("""
            SELECT id, timestamp, latitude, longitude, altitude, accuracy,
                   source, needs_upload, missing_measurements, timestamp_reference, has_remote_record
            FROM location_points
            WHERE needs_upload = 1
            ORDER BY timestamp ASC,
                     COALESCE(\(Self.validTimestampReferenceSQL), timestamp - \(Date.timeIntervalBetween1970AndReferenceDate)) ASC, id ASC
            LIMIT \(limit)
            """)
        defer { sqlite3_finalize(statement) }
        var output: [PendingLocationUpload] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                output.append(PendingLocationUpload(
                    point: try decodePoint(from: statement),
                    hasRemoteRecord: sqlite3_column_int(statement, 10) != 0
                ))
            case SQLITE_DONE:
                return output
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    /// Keeps the upload queue fair without making a newly recorded location
    /// wait behind an arbitrarily large offline backlog. Each bounded batch
    /// contains the newest pending row plus the oldest rows that still need to
    /// drain. Exact payload acknowledgements make a two-query race harmless.
    func loadPendingEntriesPrioritizingLatest(
        limit: Int
    ) throws -> [PendingLocationUpload] {
        guard limit > 0 else { return [] }
        let oldest = try loadPendingEntries(limit: limit)
        guard oldest.count == limit else {
            // Fewer rows than the cap means the ordinary query already
            // contains the newest pending row as well.
            return oldest
        }

        let statement = try prepare("""
            SELECT id, timestamp, latitude, longitude, altitude, accuracy,
                   source, needs_upload, missing_measurements, timestamp_reference, has_remote_record
            FROM location_points
            WHERE needs_upload = 1
            ORDER BY timestamp DESC,
                     COALESCE(\(Self.validTimestampReferenceSQL), timestamp - \(Date.timeIntervalBetween1970AndReferenceDate)) DESC, id DESC
            LIMIT 1
            """)
        defer { sqlite3_finalize(statement) }

        let newest: PendingLocationUpload?
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            newest = PendingLocationUpload(
                point: try decodePoint(from: statement),
                hasRemoteRecord: sqlite3_column_int(statement, 10) != 0
            )
        case SQLITE_DONE:
            newest = nil
        default:
            throw DatabaseError.step(lastErrorMessage)
        }
        guard let newest else { return oldest }
        if oldest.contains(where: {
            $0.point.cloudPayloadVersion == newest.point.cloudPayloadVersion
        }) {
            return oldest
        }

        let fairOldest = oldest.lazy
            .filter { $0.point.id != newest.point.id }
            .prefix(max(0, limit - 1))
        return [newest] + Array(fairOldest)
    }

    @discardableResult
    func checkpointAndCloseForMove() throws -> StorageMaintenanceLease {
        guard let database else { throw DatabaseError.open(L10n.text("数据库已经关闭")) }
        let lease = try Self.beginExclusiveStorageMaintenance(
            at: url,
            expectedActiveConnections: 1
        )
        var succeeded = false
        defer {
            if !succeeded { lease.finish() }
        }
        var logFrameCount: Int32 = 0
        var checkpointedFrameCount: Int32 = 0
        let checkpointResult = sqlite3_wal_checkpoint_v2(
            database,
            nil,
            SQLITE_CHECKPOINT_TRUNCATE,
            &logFrameCount,
            &checkpointedFrameCount
        )
        guard checkpointResult == SQLITE_OK,
              logFrameCount == checkpointedFrameCount else {
            throw DatabaseError.execute(L10n.format(
                "数据库仍在使用中，无法安全移动（%lld/%lld）",
                Int64(checkpointedFrameCount),
                Int64(logFrameCount)
            ))
        }
        let closeResult = sqlite3_close(database)
        guard closeResult == SQLITE_OK else {
            throw DatabaseError.execute(L10n.format(
                "无法安全关闭地点数据库（SQLite %lld）",
                Int64(closeResult)
            ))
        }
        self.database = nil
        maintenanceReady = false
        unregisterConnection()
        succeeded = true
        return lease
    }

    static func beginExclusiveStorageMaintenance(
        at url: URL
    ) throws -> StorageMaintenanceLease {
        try beginExclusiveStorageMaintenance(
            at: url,
            expectedActiveConnections: 0
        )
    }

    private func load(sql: String) throws -> [LocationPoint] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }

        var output: [LocationPoint] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                output.append(try decodePoint(from: statement))
            case SQLITE_DONE:
                return output
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    func replaceAll(
        with points: [LocationPoint],
        stateUpdate: (key: String, value: Data?)? = nil,
        gpxMutationAccountScope: String? = nil,
        gpxMutationChanges: [GPXMutationJournalChange] = [],
        deduplicatingGPXMutations: Bool = false
    ) throws {
        try transaction(backupAfterCommit: .resetHistory) {
            // A full rewrite may retain an offline refinement of an already
            // uploaded UUID. Preserve that identity's deletion protection
            // only from rows still present in this same physical database.
            let retainedRemoteIDs = try remoteIDsRetainedByReplacement(points)
            try execute("DELETE FROM location_points")
            try upsertWithoutTransaction(points)
            try markKnownRemoteWithoutTransaction(recordIDs: retainedRemoteIDs)
            if let stateUpdate {
                try updateStateWithoutTransaction(
                    key: stateUpdate.key,
                    value: stateUpdate.value
                )
            }
            if let gpxMutationAccountScope {
                let journalChanges: [GPXMutationJournalChange]
                if deduplicatingGPXMutations {
                    // Retrying a cross-database copy may find its first commit
                    // already present. Deduplicate only imports: ordinary new
                    // events still need fresh sequences so an older file writer
                    // cannot acknowledge a later mutation for the same day.
                    var knownChanges = Set(try pendingGPXMutations(
                        accountScope: gpxMutationAccountScope
                    ).map(GPXMutationJournalChange.init(pendingMutation:)))
                    journalChanges = gpxMutationChanges.filter {
                        knownChanges.insert($0).inserted
                    }
                } else {
                    journalChanges = gpxMutationChanges
                }
                try appendGPXMutationsWithoutTransaction(
                    journalChanges,
                    accountScope: gpxMutationAccountScope
                )
            }
        }
    }

    /// Imports a retained JSON recovery copy without ever deleting or
    /// overwriting rows already written by the live recorder. Bounded,
    /// idempotent transactions let foreground location writes interleave with
    /// a very large one-time migration; the completion marker is written only
    /// after every batch has committed.
    func importLegacyIfNeeded(
        _ points: [LocationPoint],
        completionStateKey: String,
        batchSize: Int = 500
    ) throws {
        guard try stateData(forKey: completionStateKey) == nil else { return }
        let size = max(1, batchSize)
        var start = points.startIndex
        while start < points.endIndex {
            let end = min(start + size, points.endIndex)
            try transaction {
                try insertIfAbsentWithoutTransaction(Array(points[start..<end]))
            }
            start = end
        }
        try transaction {
            try updateStateWithoutTransaction(
                key: completionStateKey,
                value: Data([1])
            )
        }
    }

    func apply(
        upserting points: [LocationPoint],
        deleting recordIDs: Set<UUID>,
        markingUploaded uploadedIDs: Set<UUID>,
        markingKnownRemote knownRemoteIDs: Set<UUID> = [],
        stateUpdate: (key: String, value: Data?)? = nil,
        gpxMutationAccountScope: String? = nil,
        gpxMutationChanges: [GPXMutationJournalChange] = []
    ) throws {
        try transaction {
            try upsertWithoutTransaction(points)
            try deleteWithoutTransaction(recordIDs: recordIDs)
            try markUploadedWithoutTransaction(recordIDs: uploadedIDs)
            try markKnownRemoteWithoutTransaction(recordIDs: knownRemoteIDs)
            if let stateUpdate {
                try updateStateWithoutTransaction(
                    key: stateUpdate.key,
                    value: stateUpdate.value
                )
            }
            if let gpxMutationAccountScope {
                try appendGPXMutationsWithoutTransaction(
                    gpxMutationChanges,
                    accountScope: gpxMutationAccountScope
                )
            }
        }
    }

    /// Applies a potentially large remote change set away from MainActor.
    /// Mutations are bounded so realtime recording is never locked behind one
    /// huge transaction. Each row uses compare-and-swap against the snapshot
    /// used to build the merge plan; a location refined during sync therefore
    /// wins instead of being overwritten by stale remote work. The token is
    /// committed only after every data batch succeeds.
    func applyRemoteInBatches(
        upserting points: [LocationPoint],
        deleting recordIDs: Set<UUID>,
        expectations: [UUID: LocationPointRowExpectation],
        knownRemoteRecordIDs: Set<UUID> = [],
        stateUpdate: (key: String, value: Data?)?,
        expectedStateValue: Data?,
        generationStateKey: String,
        expectedGenerationValue: Data?,
        gpxMutationAccountScope: String? = nil,
        gpxMutationChangesByRecordID: [UUID: [GPXMutationJournalChange]] = [:],
        gpxMutationChanges: [GPXMutationJournalChange] = [],
        batchSize: Int = 500
    ) throws -> Bool {
        let size = max(1, batchSize)
        var pointStart = points.startIndex
        while pointStart < points.endIndex {
            let pointEnd = min(pointStart + size, points.endIndex)
            do {
                try transaction {
                    guard try stateData(forKey: generationStateKey)
                            == expectedGenerationValue else {
                        throw RemoteExpectationMismatch()
                    }
                    guard try conditionalRemoteUpsertWithoutTransaction(
                        Array(points[pointStart..<pointEnd]),
                        expectations: expectations,
                        knownRemoteRecordIDs: knownRemoteRecordIDs
                    ) else {
                        throw RemoteExpectationMismatch()
                    }
                    if let gpxMutationAccountScope {
                        try appendGPXMutationsWithoutTransaction(
                            points[pointStart..<pointEnd].flatMap {
                                gpxMutationChangesByRecordID[$0.id] ?? []
                            },
                            accountScope: gpxMutationAccountScope
                        )
                    }
                }
            } catch is RemoteExpectationMismatch {
                return false
            }
            pointStart = pointEnd
        }

        let deletions = Array(recordIDs)
        var deletionStart = deletions.startIndex
        while deletionStart < deletions.endIndex {
            let deletionEnd = min(deletionStart + size, deletions.endIndex)
            do {
                try transaction {
                    guard try stateData(forKey: generationStateKey)
                            == expectedGenerationValue else {
                        throw RemoteExpectationMismatch()
                    }
                    guard try conditionalRemoteDeleteWithoutTransaction(
                        Array(deletions[deletionStart..<deletionEnd]),
                        expectations: expectations
                    ) else {
                        throw RemoteExpectationMismatch()
                    }
                    if let gpxMutationAccountScope {
                        try appendGPXMutationsWithoutTransaction(
                            deletions[deletionStart..<deletionEnd].flatMap {
                                gpxMutationChangesByRecordID[$0] ?? []
                            },
                            accountScope: gpxMutationAccountScope
                        )
                    }
                }
            } catch is RemoteExpectationMismatch {
                return false
            }
            deletionStart = deletionEnd
        }

        var finalStateMatched = true
        try transaction {
            guard try stateData(forKey: generationStateKey)
                    == expectedGenerationValue else {
                finalStateMatched = false
                return
            }
            if let stateUpdate {
                finalStateMatched = try compareAndSwapStateWithoutTransaction(
                    key: stateUpdate.key,
                    expectedValue: expectedStateValue,
                    newValue: stateUpdate.value
                )
            }
            if finalStateMatched, let gpxMutationAccountScope {
                try appendGPXMutationsWithoutTransaction(
                    gpxMutationChanges,
                    accountScope: gpxMutationAccountScope
                )
            }
        }
        guard finalStateMatched else { return false }
        return true
    }

    func pendingGPXMutations(accountScope: String) throws -> [PendingGPXMutation] {
        let statement = try prepare("""
            SELECT sequence, timestamp, superseded_id, superseded_payload, timestamp_reference
            FROM gpx_mutation_journal
            WHERE account_scope = ? ORDER BY sequence ASC
            """)
        defer { sqlite3_finalize(statement) }
        try bind(accountScope, at: 1, to: statement)
        var entries: [PendingGPXMutation] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                entries.append(PendingGPXMutation(
                    sequence: sqlite3_column_int64(statement, 0),
                    timestamp: decodedTimestamp(from: statement, referenceColumn: 4),
                    supersededID: sqlite3_column_text(statement, 2).flatMap {
                        UUID(uuidString: String(cString: $0))
                    },
                    supersededPayload: sqlite3_column_text(statement, 3).map {
                        String(cString: $0)
                    }
                ))
            case SQLITE_DONE:
                return entries
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    /// Acknowledge only entries observed before an export started. New writes
    /// for the same day get a greater sequence and remain pending.
    func acknowledgeGPXMutations(
        accountScope: String,
        sequences: Set<Int64>
    ) throws {
        guard !sequences.isEmpty else { return }
        try transaction {
            let statement = try prepare("""
                DELETE FROM gpx_mutation_journal
                WHERE account_scope = ? AND sequence = ?
                """)
            defer { sqlite3_finalize(statement) }
            for sequence in sequences {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                try bind(accountScope, at: 1, to: statement)
                guard sqlite3_bind_int64(statement, 2, sequence) == SQLITE_OK else {
                    throw DatabaseError.bind(lastErrorMessage)
                }
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw DatabaseError.step(lastErrorMessage)
                }
            }
        }
    }

    private func appendGPXMutationsWithoutTransaction(
        _ changes: [GPXMutationJournalChange],
        accountScope: String
    ) throws {
        guard !changes.isEmpty else { return }
        let statement = try prepare("""
            INSERT INTO gpx_mutation_journal(account_scope, timestamp, superseded_id, superseded_payload, timestamp_reference)
            VALUES (?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        for change in changes where change.timestamp.timeIntervalSince1970.isFinite {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(accountScope, at: 1, to: statement)
            guard sqlite3_bind_double(statement, 2, change.timestamp.timeIntervalSince1970) == SQLITE_OK else {
                throw DatabaseError.bind(lastErrorMessage)
            }
            try bindTimestampReference(change.timestamp, at: 5, to: statement)
            if let supersededID = change.supersededID {
                try bind(supersededID.uuidString, at: 3, to: statement)
            } else if sqlite3_bind_null(statement, 3) != SQLITE_OK {
                throw DatabaseError.bind(lastErrorMessage)
            }
            if let supersededPayload = change.supersededPayload {
                try bind(supersededPayload, at: 4, to: statement)
            } else if sqlite3_bind_null(statement, 4) != SQLITE_OK {
                throw DatabaseError.bind(lastErrorMessage)
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    func stateData(forKey key: String) throws -> Data? {
        let statement = try prepare("SELECT value FROM sync_state WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        try bind(key, at: 1, to: statement)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            let byteCount = Int(sqlite3_column_bytes(statement, 0))
            guard byteCount > 0,
                  let bytes = sqlite3_column_blob(statement, 0) else {
                return Data()
            }
            return Data(bytes: bytes, count: byteCount)
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.step(lastErrorMessage)
        }
    }

    func recordIDsKnownInCloud() throws -> Set<UUID> {
        let statement = try prepare("""
            SELECT id FROM location_points WHERE has_remote_record = 1
            """)
        defer { sqlite3_finalize(statement) }
        var output: Set<UUID> = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let idText = sqlite3_column_text(statement, 0),
                      let id = UUID(uuidString: String(cString: idText)) else {
                    throw DatabaseError.step(L10n.text("数据库中存在无法识别的远端记录"))
                }
                output.insert(id)
            case SQLITE_DONE:
                return output
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    func deleteAllPointsAndState(
        keys: [String],
        settingStateValues: [(key: String, value: Data)] = [],
        generationStateUpdate: (key: String, value: Data)
    ) throws {
        // A successful user-requested clear must not leave an independently
        // readable pre-clear snapshot behind. Block new connections and queued
        // backup work, wait for any in-flight snapshot to finish, then remove
        // every recovery copy before crossing the database COMMIT boundary.
        // If this cleanup cannot be made durable, leave the live database
        // untouched and report failure to the caller.
        let maintenanceLease = try Self.beginExclusiveStorageMaintenance(
            at: url,
            expectedActiveConnections: 1
        )
        defer { maintenanceLease.finish() }
        try Self.removeSensitiveHistoryCopiesBeforeClear(at: url)

        try transaction(backupAfterCommit: .resetHistory) {
            try execute("DELETE FROM location_points")
            // A clear also removes retry work and exact old-point fingerprints.
            // Otherwise a later GPX pass could resurrect a pre-clear day.
            try execute("DELETE FROM gpx_mutation_journal")
            for key in keys {
                try updateStateWithoutTransaction(key: key, value: nil)
            }
            for state in settingStateValues {
                try updateStateWithoutTransaction(
                    key: state.key,
                    value: state.value
                )
            }
            try updateStateWithoutTransaction(
                key: generationStateUpdate.key,
                value: generationStateUpdate.value
            )
        }
    }

    func updateStateKeys(_ updates: [(key: String, value: Data?)]) throws {
        guard !updates.isEmpty else { return }
        try transaction {
            for update in updates {
                try updateStateWithoutTransaction(
                    key: update.key,
                    value: update.value
                )
            }
        }
    }

    func prepareKeepLocalZoneRecovery(
        upserting pointsToRequeue: [LocationPoint],
        stateUpdates: [(key: String, value: Data?)],
        generationStateUpdate: (key: String, value: Data)
    ) throws {
        try transaction {
            if !pointsToRequeue.isEmpty {
                try upsertWithoutTransaction(pointsToRequeue)
            }
            try execute("""
                UPDATE location_points
                SET needs_upload = 1, has_remote_record = 0
                """)
            for update in stateUpdates {
                try updateStateWithoutTransaction(
                    key: update.key,
                    value: update.value
                )
            }
            try updateStateWithoutTransaction(
                key: generationStateUpdate.key,
                value: generationStateUpdate.value
            )
        }
    }

    func deleteStateKeys(_ keys: [String]) throws {
        guard !keys.isEmpty else { return }
        try updateStateKeys(keys.map { ($0, nil) })
    }

    func upsert(_ points: [LocationPoint]) throws {
        guard !points.isEmpty else { return }
        try transaction {
            try upsertWithoutTransaction(points)
        }
    }

    func delete(recordIDs: Set<UUID>) throws {
        guard !recordIDs.isEmpty else { return }
        try transaction {
            try deleteWithoutTransaction(recordIDs: recordIDs)
        }
    }

    func markUploaded(recordIDs: Set<UUID>) throws {
        guard !recordIDs.isEmpty else { return }
        try transaction {
            try markUploadedWithoutTransaction(recordIDs: recordIDs)
        }
    }

    func verifyIntegrity() throws {
        try validateIntegrity()
    }

    func createRollingBackupNow() throws {
        try Self.createRollingBackupSnapshot(
            at: url,
            force: true
        )
    }

    static func rollingBackupURLs(for databaseURL: URL) -> [URL] {
        [
            URL(fileURLWithPath: databaseURL.path + ".backup-1"),
            URL(fileURLWithPath: databaseURL.path + ".backup-2")
        ]
    }

    private func deleteWithoutTransaction(recordIDs: Set<UUID>) throws {
        guard !recordIDs.isEmpty else { return }
        let statement = try prepare("DELETE FROM location_points WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        for id in recordIDs {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(id.uuidString, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func markUploadedWithoutTransaction(recordIDs: Set<UUID>) throws {
        guard !recordIDs.isEmpty else { return }
        let statement = try prepare("""
            UPDATE location_points
            SET needs_upload = 0, has_remote_record = 1
            WHERE id = ?
            """)
        defer { sqlite3_finalize(statement) }
        for id in recordIDs {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(id.uuidString, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func markKnownRemoteWithoutTransaction(recordIDs: Set<UUID>) throws {
        guard !recordIDs.isEmpty else { return }
        let statement = try prepare("""
            UPDATE location_points SET has_remote_record = 1 WHERE id = ?
            """)
        defer { sqlite3_finalize(statement) }
        for id in recordIDs {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(id.uuidString, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func remoteIDsRetainedByReplacement(_ points: [LocationPoint]) throws -> Set<UUID> {
        // Synced rows will be marked remote by the ordinary upsert. Only
        // pending rows need their previous flag, so compaction never loads
        // the IDs of years of otherwise discarded synced history.
        let statement = try prepare("""
            SELECT 1 FROM location_points WHERE id = ? AND has_remote_record = 1
            """)
        defer { sqlite3_finalize(statement) }
        var output: Set<UUID> = []
        for point in points where point.needsUpload && !output.contains(point.id) {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(point.id.uuidString, at: 1, to: statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                output.insert(point.id)
            case SQLITE_DONE:
                break
            default:
                throw DatabaseError.step(lastErrorMessage)
            }
        }
        return output
    }

    private func updateStateWithoutTransaction(key: String, value: Data?) throws {
        if let value {
            let statement = try prepare("""
                INSERT INTO sync_state (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """)
            defer { sqlite3_finalize(statement) }
            try bind(key, at: 1, to: statement)
            let result = value.withUnsafeBytes { bytes in
                sqlite3_bind_blob(
                    statement,
                    2,
                    bytes.baseAddress,
                    Int32(bytes.count),
                    Self.transient
                )
            }
            guard result == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        } else {
            let statement = try prepare("DELETE FROM sync_state WHERE key = ?")
            defer { sqlite3_finalize(statement) }
            try bind(key, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func upsertWithoutTransaction(_ points: [LocationPoint]) throws {
        let statement = try prepare("""
            INSERT INTO location_points (
                id, timestamp, latitude, longitude, altitude, accuracy,
                source, needs_upload, has_remote_record, missing_measurements, timestamp_reference
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                timestamp = excluded.timestamp,
                timestamp_reference = excluded.timestamp_reference,
                latitude = excluded.latitude,
                longitude = excluded.longitude,
                altitude = excluded.altitude,
                accuracy = excluded.accuracy,
                missing_measurements = excluded.missing_measurements,
                source = excluded.source,
                needs_upload = excluded.needs_upload,
                has_remote_record = CASE
                    WHEN excluded.needs_upload = 0 THEN 1
                    ELSE location_points.has_remote_record
                END
            """)
        defer { sqlite3_finalize(statement) }

        for point in points {
            guard point.hasValidCoordinate,
                  point.timestamp.timeIntervalSince1970.isFinite,
                  point.altitude.isFinite,
                  point.horizontalAccuracy.isFinite,
                  point.horizontalAccuracy >= 0 else {
                throw DatabaseError.bind(L10n.text("地点记录包含无效的时间、坐标或精度"))
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(point.id.uuidString, at: 1, to: statement)
            sqlite3_bind_double(statement, 2, point.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(statement, 3, point.latitude)
            sqlite3_bind_double(statement, 4, point.longitude)
            sqlite3_bind_double(statement, 5, point.altitude)
            sqlite3_bind_double(statement, 6, point.horizontalAccuracy)
            try bind(point.source.rawValue, at: 7, to: statement)
            sqlite3_bind_int(statement, 8, point.needsUpload ? 1 : 0)
            sqlite3_bind_int(statement, 9, point.needsUpload ? 0 : 1)
            sqlite3_bind_int(statement, 10, Int32(point.missingMeasurements.rawValue))
            try bindTimestampReference(point.timestamp, at: 11, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func insertIfAbsentWithoutTransaction(
        _ points: [LocationPoint]
    ) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO location_points (
                id, timestamp, latitude, longitude, altitude, accuracy,
                source, needs_upload, has_remote_record, missing_measurements, timestamp_reference
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }

        for point in points {
            guard point.hasValidCoordinate,
                  point.timestamp.timeIntervalSince1970.isFinite,
                  point.altitude.isFinite,
                  point.horizontalAccuracy.isFinite,
                  point.horizontalAccuracy >= 0 else {
                throw DatabaseError.bind(L10n.text("地点记录包含无效的时间、坐标或精度"))
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(point.id.uuidString, at: 1, to: statement)
            sqlite3_bind_double(statement, 2, point.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(statement, 3, point.latitude)
            sqlite3_bind_double(statement, 4, point.longitude)
            sqlite3_bind_double(statement, 5, point.altitude)
            sqlite3_bind_double(statement, 6, point.horizontalAccuracy)
            try bind(point.source.rawValue, at: 7, to: statement)
            sqlite3_bind_int(statement, 8, point.needsUpload ? 1 : 0)
            sqlite3_bind_int(statement, 9, point.needsUpload ? 0 : 1)
            sqlite3_bind_int(statement, 10, Int32(point.missingMeasurements.rawValue))
            try bindTimestampReference(point.timestamp, at: 11, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
        }
    }

    private func conditionalRemoteUpsertWithoutTransaction(
        _ points: [LocationPoint],
        expectations: [UUID: LocationPointRowExpectation],
        knownRemoteRecordIDs: Set<UUID>
    ) throws -> Bool {
        let insert = try prepare("""
            INSERT OR IGNORE INTO location_points (
                id, timestamp, latitude, longitude, altitude, accuracy,
                source, needs_upload, has_remote_record, missing_measurements, timestamp_reference
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(insert) }
        let update = try prepare("""
            UPDATE location_points SET
                timestamp = ?, latitude = ?, longitude = ?, altitude = ?,
                accuracy = ?, source = ?, needs_upload = ?, missing_measurements = ?,
                has_remote_record = CASE
                    WHEN ? = 1 THEN 1
                    ELSE has_remote_record
                END,
                timestamp_reference = ?
            WHERE id = ? AND timestamp = ? AND latitude = ?
                AND longitude = ? AND altitude = ? AND accuracy = ?
                AND source = ? AND needs_upload = ? AND missing_measurements = ?
                AND \(Self.validTimestampReferenceSQL) IS ?
            """)
        defer { sqlite3_finalize(update) }

        for point in points {
            guard let expectation = expectations[point.id] else { continue }
            let hasKnownRemoteRecord = !point.needsUpload
                || knownRemoteRecordIDs.contains(point.id)
            switch expectation {
            case .absent:
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                try bind(point.id.uuidString, at: 1, to: insert)
                sqlite3_bind_double(insert, 2, point.timestamp.timeIntervalSince1970)
                sqlite3_bind_double(insert, 3, point.latitude)
                sqlite3_bind_double(insert, 4, point.longitude)
                sqlite3_bind_double(insert, 5, point.altitude)
                sqlite3_bind_double(insert, 6, point.horizontalAccuracy)
                try bind(point.source.rawValue, at: 7, to: insert)
                sqlite3_bind_int(insert, 8, point.needsUpload ? 1 : 0)
                sqlite3_bind_int(insert, 9, hasKnownRemoteRecord ? 1 : 0)
                sqlite3_bind_int(insert, 10, Int32(point.missingMeasurements.rawValue))
                try bindTimestampReference(point.timestamp, at: 11, to: insert)
                guard sqlite3_step(insert) == SQLITE_DONE else {
                    throw DatabaseError.execute(lastErrorMessage)
                }
                if sqlite3_changes(database) == 0,
                   try storedPoint(id: point.id) != point {
                    return false
                }
            case .present(let expected):
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                sqlite3_bind_double(update, 1, point.timestamp.timeIntervalSince1970)
                sqlite3_bind_double(update, 2, point.latitude)
                sqlite3_bind_double(update, 3, point.longitude)
                sqlite3_bind_double(update, 4, point.altitude)
                sqlite3_bind_double(update, 5, point.horizontalAccuracy)
                try bind(point.source.rawValue, at: 6, to: update)
                sqlite3_bind_int(update, 7, point.needsUpload ? 1 : 0)
                sqlite3_bind_int(update, 8, Int32(point.missingMeasurements.rawValue))
                sqlite3_bind_int(update, 9, hasKnownRemoteRecord ? 1 : 0)
                try bindTimestampReference(point.timestamp, at: 10, to: update)
                try bind(point.id.uuidString, at: 11, to: update)
                try bindExpectedRow(expected, to: update, startingAt: 12)
                guard sqlite3_step(update) == SQLITE_DONE else {
                    throw DatabaseError.execute(lastErrorMessage)
                }
                if sqlite3_changes(database) == 0,
                   try storedPoint(id: point.id) != point {
                    return false
                }
            }
        }
        return true
    }

    private func conditionalRemoteDeleteWithoutTransaction(
        _ recordIDs: [UUID],
        expectations: [UUID: LocationPointRowExpectation]
    ) throws -> Bool {
        let statement = try prepare("""
            DELETE FROM location_points
            WHERE id = ? AND timestamp = ? AND latitude = ?
                AND longitude = ? AND altitude = ? AND accuracy = ?
                AND source = ? AND needs_upload = ? AND missing_measurements = ?
                AND \(Self.validTimestampReferenceSQL) IS ?
            """)
        defer { sqlite3_finalize(statement) }
        for id in recordIDs {
            guard let expectation = expectations[id] else { continue }
            guard case .present(let expected) = expectation else {
                if try storedPoint(id: id) != nil {
                    return false
                }
                continue
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(id.uuidString, at: 1, to: statement)
            try bindExpectedRow(expected, to: statement, startingAt: 2)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
            if sqlite3_changes(database) == 0,
               try storedPoint(id: id) != nil {
                return false
            }
        }
        return true
    }

    private func storedPoint(id: UUID) throws -> LocationPoint? {
        let statement = try prepare("""
            SELECT id, timestamp, latitude, longitude, altitude, accuracy,
                   source, needs_upload, missing_measurements, timestamp_reference
            FROM location_points WHERE id = ?
            """)
        defer { sqlite3_finalize(statement) }
        try bind(id.uuidString, at: 1, to: statement)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return try decodePoint(from: statement)
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.step(lastErrorMessage)
        }
    }

    private func compareAndSwapStateWithoutTransaction(
        key: String,
        expectedValue: Data?,
        newValue: Data?
    ) throws -> Bool {
        if let newValue {
            let statement: OpaquePointer
            if let expectedValue {
                statement = try prepare("""
                    UPDATE sync_state SET value = ?
                    WHERE key = ? AND value = ?
                    """)
                try bind(newValue, at: 1, to: statement)
                try bind(key, at: 2, to: statement)
                try bind(expectedValue, at: 3, to: statement)
            } else {
                statement = try prepare("""
                    INSERT OR IGNORE INTO sync_state (key, value) VALUES (?, ?)
                    """)
                try bind(key, at: 1, to: statement)
                try bind(newValue, at: 2, to: statement)
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.execute(lastErrorMessage)
            }
            if sqlite3_changes(database) > 0 { return true }
            return try stateData(forKey: key) == newValue
        }

        guard let expectedValue else {
            return try stateData(forKey: key) == nil
        }
        let statement = try prepare("DELETE FROM sync_state WHERE key = ? AND value = ?")
        defer { sqlite3_finalize(statement) }
        try bind(key, at: 1, to: statement)
        try bind(expectedValue, at: 2, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.execute(lastErrorMessage)
        }
        if sqlite3_changes(database) > 0 { return true }
        return try stateData(forKey: key) == nil
    }

    private func bindExpectedRow(
        _ point: LocationPoint,
        to statement: OpaquePointer,
        startingAt index: Int32
    ) throws {
        sqlite3_bind_double(statement, index, point.timestamp.timeIntervalSince1970)
        sqlite3_bind_double(statement, index + 1, point.latitude)
        sqlite3_bind_double(statement, index + 2, point.longitude)
        sqlite3_bind_double(statement, index + 3, point.altitude)
        sqlite3_bind_double(statement, index + 4, point.horizontalAccuracy)
        try bind(point.source.rawValue, at: index + 5, to: statement)
        sqlite3_bind_int(statement, index + 6, point.needsUpload ? 1 : 0)
        sqlite3_bind_int(statement, index + 7, Int32(point.missingMeasurements.rawValue))
        try bindTimestampReference(point.timestamp, at: index + 8, to: statement)
    }

    private func openConnection() throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.format("SQLite 错误 %lld", Int64(result))
            if let handle { sqlite3_close(handle) }
            if Self.isCorruptionCode(result) {
                throw DatabaseError.integrity(message)
            }
            throw DatabaseError.open(message)
        }
        database = handle
        // Install the busy handler before integrity/schema work. A background
        // CloudKit connection may be reading while the recorder is writing.
        sqlite3_busy_timeout(handle, 5_000)
    }

    private func validateIntegrity() throws {
        guard let database else { throw DatabaseError.open(L10n.text("数据库已经关闭")) }
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(
            database,
            "PRAGMA quick_check",
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            if Self.isCorruptionCode(prepareResult) {
                throw DatabaseError.integrity(lastErrorMessage)
            }
            throw DatabaseError.prepare(lastErrorMessage)
        }
        defer { sqlite3_finalize(statement) }

        var receivedOK = false
        var problems: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let text = sqlite3_column_text(statement, 0) else {
                    problems.append(L10n.text("完整性检查返回空结果"))
                    continue
                }
                let message = String(cString: text)
                if message == "ok" {
                    receivedOK = true
                } else {
                    problems.append(message)
                }
            case SQLITE_DONE:
                guard receivedOK, problems.isEmpty else {
                    throw DatabaseError.integrity(
                        problems.isEmpty
                            ? L10n.text("未返回有效结果")
                            : ListFormatter.localizedString(byJoining: problems)
                    )
                }
                return
            default:
                let code = sqlite3_errcode(database)
                if Self.isCorruptionCode(code) {
                    throw DatabaseError.integrity(lastErrorMessage)
                }
                throw DatabaseError.step(lastErrorMessage)
            }
        }
    }

    private func reconcileBackupResetBarrierWithOpenDatabase() throws {
        let pendingURL = Self.pendingBackupResetURL(for: url)
        let stableURL = Self.backupGenerationURL(for: url)
        let pendingGeneration = try Self.readGenerationSidecar(at: pendingURL)
        let stableGeneration = try Self.readGenerationSidecar(at: stableURL)
        guard pendingGeneration != nil || stableGeneration != nil else { return }

        let storedGeneration = try stateData(
            forKey: Self.backupGenerationStateKey
        )
        if let pendingGeneration {
            if storedGeneration == pendingGeneration {
                // The clear/replace transaction committed. Publish its
                // generation before any old backup can be considered again;
                // the pending marker remains until a matching snapshot exists.
                try Self.writeDurableGeneration(pendingGeneration, to: stableURL)
                try Self.removeBackups(
                    at: url,
                    notMatching: pendingGeneration
                )
            } else if storedGeneration == stableGeneration {
                // The process stopped before the reset transaction committed.
                // The old database and its backup generation are still valid.
                try Self.removeItemIfPresent(at: pendingURL)
            } else {
                throw DatabaseError.recovery(L10n.text(
                    "清空地点的数据库代际无法确认，已停止自动恢复"
                ))
            }
            return
        }

        guard storedGeneration == stableGeneration else {
            throw DatabaseError.recovery(L10n.text(
                "数据库与滚动备份代际不一致，已停止自动恢复"
            ))
        }
    }

    private func scheduleRollingBackupIfNeeded() {
        guard maintenanceReady else { return }
        let newestURL = Self.rollingBackupURLs(for: url)[0]
        if let modificationDate = try? FileManager.default.attributesOfItem(
            atPath: newestURL.path
        )[.modificationDate] as? Date,
           Date().timeIntervalSince(modificationDate) < Self.rollingBackupInterval {
            return
        }
        let databaseURL = url
        if Self.databaseGroupSize(at: databaseURL) <= 1_048_576 {
            try? Self.createRollingBackupSnapshot(
                at: databaseURL,
                force: false
            )
        } else {
            Self.enqueueRollingBackup(
                RollingBackupJob(databasePath: databaseURL.path, force: false)
            )
        }
    }

    private func resetRollingBackupsAndSchedule(
        generation: Data
    ) throws {
        let databaseURL = url
        Self.maintenanceCoordinator.lock.lock()
        do {
            try Self.writeDurableGeneration(
                generation,
                to: Self.backupGenerationURL(for: databaseURL)
            )
            try Self.removeBackups(at: databaseURL, notMatching: generation)
            try Self.synchronizeDirectory(containing: databaseURL)
            Self.maintenanceCoordinator.lock.unlock()
        } catch {
            Self.maintenanceCoordinator.lock.unlock()
            throw error
        }
        Self.enqueueRollingBackup(
            RollingBackupJob(databasePath: databaseURL.path, force: true)
        )
    }

    private static func enqueueRollingBackup(_ job: RollingBackupJob) {
        rollingBackupQueue.async {
            try? createRollingBackupSnapshot(
                at: URL(fileURLWithPath: job.databasePath),
                force: job.force
            )
        }
    }

    private static func enqueueBackupResetMaintenance(_ job: BackupResetJob) {
        rollingBackupQueue.async {
            let databaseURL = URL(fileURLWithPath: job.databasePath)
            maintenanceCoordinator.lock.lock()
            do {
                guard !maintenanceCoordinator.blockedPaths.contains(
                    databaseURL.standardizedFileURL.path
                ) else {
                    maintenanceCoordinator.lock.unlock()
                    return
                }
                try writeDurableGeneration(
                    job.generation,
                    to: backupGenerationURL(for: databaseURL)
                )
                try removeBackups(
                    at: databaseURL,
                    notMatching: job.generation
                )
                try synchronizeDirectory(containing: databaseURL)
                maintenanceCoordinator.lock.unlock()
            } catch {
                maintenanceCoordinator.lock.unlock()
                return
            }
            try? createRollingBackupSnapshot(
                at: databaseURL,
                force: true
            )
        }
    }

    private static func createRollingBackupSnapshot(
        at databaseURL: URL,
        force: Bool
    ) throws {
        maintenanceCoordinator.lock.lock()
        defer { maintenanceCoordinator.lock.unlock() }

        let databasePath = databaseURL.standardizedFileURL.path
        guard !maintenanceCoordinator.blockedPaths.contains(databasePath) else {
            return
        }

        let backups = rollingBackupURLs(for: databaseURL)
        if !force,
           let modificationDate = try? FileManager.default.attributesOfItem(
               atPath: backups[0].path
           )[.modificationDate] as? Date,
           Date().timeIntervalSince(modificationDate) < Self.rollingBackupInterval {
            return
        }

        let temporaryURL = URL(
            fileURLWithPath: databaseURL.path + ".backup-new-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        var sourceDatabase: OpaquePointer?
        let sourceOpenResult = sqlite3_open_v2(
            databaseURL.path,
            &sourceDatabase,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard sourceOpenResult == SQLITE_OK, let sourceDatabase else {
            let message = sourceDatabase.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.format("SQLite 错误 %lld", Int64(sourceOpenResult))
            if let sourceDatabase { sqlite3_close(sourceDatabase) }
            throw DatabaseError.backup(message)
        }
        sqlite3_busy_timeout(sourceDatabase, 5_000)
        defer { sqlite3_close(sourceDatabase) }

        if !force, !databaseContainsLocationPoints(sourceDatabase) {
            return
        }

        var destinationDatabase: OpaquePointer?
        let openResult = sqlite3_open_v2(
            temporaryURL.path,
            &destinationDatabase,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let destinationDatabase else {
            let message = destinationDatabase.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.format("SQLite 错误 %lld", Int64(openResult))
            if let destinationDatabase { sqlite3_close(destinationDatabase) }
            throw DatabaseError.backup(message)
        }
        sqlite3_busy_timeout(destinationDatabase, 5_000)

        guard let backup = sqlite3_backup_init(
            destinationDatabase,
            "main",
            sourceDatabase,
            "main"
        ) else {
            let message = String(cString: sqlite3_errmsg(destinationDatabase))
            sqlite3_close(destinationDatabase)
            throw DatabaseError.backup(message)
        }

        var stepResult = sqlite3_backup_step(backup, -1)
        var retryCount = 0
        while (stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED),
              retryCount < 3 {
            retryCount += 1
            sqlite3_sleep(50)
            stepResult = sqlite3_backup_step(backup, -1)
        }
        let finishResult = sqlite3_backup_finish(backup)
        let closeResult = sqlite3_close(destinationDatabase)
        guard stepResult == SQLITE_DONE,
              finishResult == SQLITE_OK,
              closeResult == SQLITE_OK else {
            throw DatabaseError.backup(L10n.format(
                "SQLite 快照失败（step %lld，finish %lld，close %lld）",
                Int64(stepResult),
                Int64(finishResult),
                Int64(closeResult)
            ))
        }
        let requiredGeneration = try requiredBackupGeneration(at: databaseURL)
        if let validationError = databaseSnapshotValidationError(
            at: temporaryURL,
            expectedGeneration: requiredGeneration
        ) {
            throw DatabaseError.backup(L10n.format(
                "新快照未通过完整性检查：%@",
                validationError
            ))
        }

        try removeItemIfPresent(at: backups[1])
        if FileManager.default.fileExists(atPath: backups[0].path) {
            try FileManager.default.moveItem(at: backups[0], to: backups[1])
        }
        try FileManager.default.moveItem(at: temporaryURL, to: backups[0])
        if let requiredGeneration {
            try removeBackups(
                at: databaseURL,
                notMatching: requiredGeneration
            )
        }
        try completeBackupResetIfPossible(at: databaseURL)
    }

    private static func removeBackups(
        at databaseURL: URL,
        notMatching expectedGeneration: Data
    ) throws {
        for backupURL in rollingBackupURLs(for: databaseURL)
        where FileManager.default.fileExists(atPath: backupURL.path) {
            if !isValidDatabaseSnapshot(
                at: backupURL,
                expectedGeneration: expectedGeneration
            ) {
                try removeItemIfPresent(at: backupURL)
            }
        }
    }

    private static func completeBackupResetIfPossible(
        at databaseURL: URL
    ) throws {
        guard let pendingGeneration = try readGenerationSidecar(
            at: pendingBackupResetURL(for: databaseURL)
        ) else { return }
        guard try readGenerationSidecar(
            at: backupGenerationURL(for: databaseURL)
        ) == pendingGeneration,
        rollingBackupURLs(for: databaseURL).contains(where: {
            isValidDatabaseSnapshot(
                at: $0,
                expectedGeneration: pendingGeneration
            )
        }) else { return }
        try removeItemIfPresent(at: pendingBackupResetURL(for: databaseURL))
    }

    private static func databaseContainsLocationPoints(
        _ database: OpaquePointer
    ) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT 1 FROM location_points LIMIT 1",
            -1,
            &statement,
            nil
        ) == SQLITE_OK,
        let statement else { return false }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func databaseGroupSize(at databaseURL: URL) -> Int64 {
        databaseGroupURLs(for: databaseURL).reduce(0) { result, itemURL in
            let size = (try? FileManager.default.attributesOfItem(
                atPath: itemURL.path
            )[.size] as? NSNumber)?.int64Value ?? 0
            return result + size
        }
    }

    private static func isIntegrityFailure(_ error: Error) -> Bool {
        guard let databaseError = error as? DatabaseError else { return false }
        if case .integrity = databaseError { return true }
        return false
    }

    private static func isCorruptionCode(_ code: Int32) -> Bool {
        let primaryCode = code & 0xFF
        return primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB
    }

    private static func recoveryReadyURL(for databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".recovery-ready")
    }

    private static func recoveryMarkerURL(for databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".recovery-in-progress")
    }

    private static func backupGenerationURL(for databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".backup-generation")
    }

    private static func pendingBackupResetURL(for databaseURL: URL) -> URL {
        URL(fileURLWithPath: databaseURL.path + ".backup-reset-pending")
    }

    private static func pendingBackupResetGeneration(
        at databaseURL: URL
    ) -> Data? {
        try? readGenerationSidecar(
            at: pendingBackupResetURL(for: databaseURL)
        )
    }

    private static func requiredBackupGeneration(
        at databaseURL: URL
    ) throws -> Data? {
        if let pending = try readGenerationSidecar(
            at: pendingBackupResetURL(for: databaseURL)
        ) {
            return pending
        }
        return try readGenerationSidecar(
            at: backupGenerationURL(for: databaseURL)
        )
    }

    private static func readGenerationSidecar(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard let value = String(data: data, encoding: .utf8),
              UUID(uuidString: value) != nil else {
            throw DatabaseError.recovery(L10n.text("数据库备份代际标记损坏"))
        }
        return data
    }

    private static func writeDurableGeneration(
        _ generation: Data,
        to url: URL
    ) throws {
        try generation.write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try synchronizeDirectory(containing: url)
    }

    private static func synchronizeDirectory(containing url: URL) throws {
        let directoryPath = url.deletingLastPathComponent().path
        let directoryDescriptor = Darwin.open(directoryPath, O_RDONLY)
        guard directoryDescriptor >= 0 else {
            throw DatabaseError.recovery(L10n.format(
                "无法同步数据库标记目录：%@",
                String(cString: strerror(errno))
            ))
        }
        defer { Darwin.close(directoryDescriptor) }
        guard Darwin.fsync(directoryDescriptor) == 0 else {
            throw DatabaseError.recovery(L10n.format(
                "无法持久化数据库标记目录：%@",
                String(cString: strerror(errno))
            ))
        }
    }

    private static func removeItemIfPresent(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw DatabaseError.recovery(L10n.format(
                "无法清理数据库文件：%@",
                url.lastPathComponent
            ))
        }
    }

    private static func databaseGroupURLs(for databaseURL: URL) -> [URL] {
        [
            databaseURL,
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm")
        ]
    }

    private static func removeAbandonedBackupTemps(at databaseURL: URL) throws {
        let directory = databaseURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let prefix = databaseURL.lastPathComponent + ".backup-new-"
        for item in try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) where item.lastPathComponent.hasPrefix(prefix) {
            try removeItemIfPresent(at: item)
        }
    }

    private static func removeSensitiveHistoryCopiesBeforeClear(
        at databaseURL: URL
    ) throws {
        let fixedURLs = rollingBackupURLs(for: databaseURL) + [
            recoveryReadyURL(for: databaseURL),
            recoveryMarkerURL(for: databaseURL),
            pendingBackupResetURL(for: databaseURL)
        ]
        for item in fixedURLs {
            try removeItemIfPresent(at: item)
        }

        let directory = databaseURL.deletingLastPathComponent()
        let temporaryPrefix = databaseURL.lastPathComponent + ".backup-new-"
        let quarantinePrefix = databaseURL.lastPathComponent + ".quarantine-"
        if FileManager.default.fileExists(atPath: directory.path) {
            for item in try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) where item.lastPathComponent.hasPrefix(temporaryPrefix)
                || item.lastPathComponent.hasPrefix(quarantinePrefix) {
                try removeItemIfPresent(at: item)
            }
        }
        try synchronizeDirectory(containing: databaseURL)
    }

    private static func completeInterruptedRecoveryIfNeeded(
        at databaseURL: URL
    ) throws {
        let markerURL = recoveryMarkerURL(for: databaseURL)
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return }
        let readyURL = recoveryReadyURL(for: databaseURL)
        let requiredGeneration = try requiredBackupGeneration(at: databaseURL)

        if FileManager.default.fileExists(atPath: databaseURL.path),
           isValidDatabaseSnapshot(
               at: databaseURL,
               expectedGeneration: requiredGeneration
           ) {
            try removeItemIfPresent(at: readyURL)
            try removeItemIfPresent(at: markerURL)
            return
        }

        if !isValidDatabaseSnapshot(
            at: readyURL,
            expectedGeneration: requiredGeneration
        ) {
            guard let backupURL = try latestValidBackup(for: databaseURL) else {
                throw DatabaseError.recovery(L10n.text(
                    "上次恢复被中断，且滚动备份已不可用；隔离副本仍然保留"
                ))
            }
            try removeItemIfPresent(at: readyURL)
            try FileManager.default.copyItem(at: backupURL, to: readyURL)
        }
        try installRecoverySnapshot(
            from: readyURL,
            at: databaseURL,
            expectedGeneration: requiredGeneration
        )
        try removeItemIfPresent(at: markerURL)
    }

    private static func restoreLatestValidBackup(
        at databaseURL: URL
    ) throws -> Bool {
        let requiredGeneration = try requiredBackupGeneration(at: databaseURL)
        guard let backupURL = try latestValidBackup(for: databaseURL) else { return false }
        let readyURL = recoveryReadyURL(for: databaseURL)
        let markerURL = recoveryMarkerURL(for: databaseURL)
        try removeItemIfPresent(at: readyURL)
        try FileManager.default.copyItem(at: backupURL, to: readyURL)
        guard isValidDatabaseSnapshot(
            at: readyURL,
            expectedGeneration: requiredGeneration
        ) else {
            try removeItemIfPresent(at: readyURL)
            return false
        }

        try quarantineDatabaseGroup(at: databaseURL)
        try writeDurableGeneration(
            Data(UUID().uuidString.utf8),
            to: markerURL
        )
        try installRecoverySnapshot(
            from: readyURL,
            at: databaseURL,
            expectedGeneration: requiredGeneration
        )
        try removeItemIfPresent(at: markerURL)
        return true
    }

    private static func latestValidBackup(for databaseURL: URL) throws -> URL? {
        let requiredGeneration = try requiredBackupGeneration(at: databaseURL)
        return rollingBackupURLs(for: databaseURL)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { lhs, rhs in
                let lhsDate = (try? FileManager.default.attributesOfItem(
                    atPath: lhs.path
                )[.modificationDate] as? Date) ?? .distantPast
                let rhsDate = (try? FileManager.default.attributesOfItem(
                    atPath: rhs.path
                )[.modificationDate] as? Date) ?? .distantPast
                return lhsDate > rhsDate
            }
            .first {
                isValidDatabaseSnapshot(
                    at: $0,
                    expectedGeneration: requiredGeneration
                )
            }
    }

    private static func quarantineDatabaseGroup(at databaseURL: URL) throws {
        let existing = databaseGroupURLs(for: databaseURL).filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        guard !existing.isEmpty else { return }
        let quarantineURL = databaseURL.deletingLastPathComponent()
            .appendingPathComponent(
                databaseURL.lastPathComponent + ".quarantine-" + UUID().uuidString,
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: quarantineURL,
            withIntermediateDirectories: false
        )
        for sourceURL in existing {
            let destinationURL = quarantineURL.appendingPathComponent(
                sourceURL.lastPathComponent
            )
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            guard let sourceSize = try FileManager.default.attributesOfItem(
                atPath: sourceURL.path
            )[.size] as? NSNumber,
            let destinationSize = try FileManager.default.attributesOfItem(
                atPath: destinationURL.path
            )[.size] as? NSNumber,
            sourceSize == destinationSize else {
                throw DatabaseError.recovery(L10n.text("损坏文件隔离副本校验失败"))
            }
        }
    }

    private static func installRecoverySnapshot(
        from readyURL: URL,
        at databaseURL: URL,
        expectedGeneration: Data?
    ) throws {
        guard isValidDatabaseSnapshot(
            at: readyURL,
            expectedGeneration: expectedGeneration
        ) else {
            throw DatabaseError.recovery(L10n.text("待恢复快照未通过完整性检查"))
        }
        for groupURL in databaseGroupURLs(for: databaseURL) {
            try removeItemIfPresent(at: groupURL)
        }
        for groupURL in databaseGroupURLs(for: databaseURL) {
            guard !FileManager.default.fileExists(atPath: groupURL.path) else {
                throw DatabaseError.recovery(L10n.format(
                    "旧数据库文件仍在使用：%@",
                    groupURL.lastPathComponent
                ))
            }
        }
        try FileManager.default.moveItem(at: readyURL, to: databaseURL)
        let sidecars = [
            URL(fileURLWithPath: databaseURL.path + "-wal"),
            URL(fileURLWithPath: databaseURL.path + "-shm")
        ]
        guard sidecars.allSatisfy({
            !FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw DatabaseError.recovery(L10n.text("恢复时检测到残留 WAL/SHM 文件"))
        }
        guard isValidDatabaseSnapshot(
            at: databaseURL,
            expectedGeneration: expectedGeneration
        ) else {
            throw DatabaseError.recovery(L10n.text("恢复后的数据库未通过完整性检查"))
        }
    }

    private static func isValidDatabaseSnapshot(
        at snapshotURL: URL,
        expectedGeneration: Data? = nil
    ) -> Bool {
        databaseSnapshotValidationError(
            at: snapshotURL,
            expectedGeneration: expectedGeneration
        ) == nil
    }

    private static func databaseSnapshotValidationError(
        at snapshotURL: URL,
        expectedGeneration: Data? = nil
    ) -> String? {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else {
            return L10n.text("文件不存在")
        }
        var handle: OpaquePointer?
        // A backup inherits the source database's WAL-mode header. Validate it
        // as an immutable, self-contained snapshot so SQLite never tries to
        // create `-wal`/`-shm` files beside a read-only backup.
        let immutableURI = snapshotURL.absoluteString + "?immutable=1"
        let openResult = sqlite3_open_v2(
            immutableURI,
            &handle,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI,
            nil
        )
        guard openResult == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? "SQLite \(openResult)"
            if let handle { sqlite3_close(handle) }
            return L10n.format("无法打开：%@", message)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 2_000)

        var checkStatement: OpaquePointer?
        let checkPrepareResult = sqlite3_prepare_v2(
            handle,
            "PRAGMA quick_check",
            -1,
            &checkStatement,
            nil
        )
        guard checkPrepareResult == SQLITE_OK, let checkStatement else {
            return L10n.format(
                "无法准备 quick_check：%@",
                String(cString: sqlite3_errmsg(handle))
            )
        }
        defer { sqlite3_finalize(checkStatement) }
        let firstCheckResult = sqlite3_step(checkStatement)
        guard firstCheckResult == SQLITE_ROW,
              let checkText = sqlite3_column_text(checkStatement, 0) else {
            return L10n.format(
                "quick_check 无有效结果：SQLite %lld",
                Int64(firstCheckResult)
            )
        }
        let checkMessage = String(cString: checkText)
        guard checkMessage == "ok" else {
            return L10n.format("quick_check：%@", checkMessage)
        }
        let finalCheckResult = sqlite3_step(checkStatement)
        guard finalCheckResult == SQLITE_DONE else {
            return L10n.format(
                "quick_check 未结束：SQLite %lld",
                Int64(finalCheckResult)
            )
        }

        var schemaStatement: OpaquePointer?
        let schemaPrepareResult = sqlite3_prepare_v2(
            handle,
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='location_points'",
            -1,
            &schemaStatement,
            nil
        )
        guard schemaPrepareResult == SQLITE_OK, let schemaStatement else {
            return L10n.format(
                "无法读取表结构：%@",
                String(cString: sqlite3_errmsg(handle))
            )
        }
        defer { sqlite3_finalize(schemaStatement) }
        guard sqlite3_step(schemaStatement) == SQLITE_ROW else {
            return L10n.text("缺少 location_points 表")
        }

        if let expectedGeneration {
            var generationStatement: OpaquePointer?
            let generationPrepareResult = sqlite3_prepare_v2(
                handle,
                "SELECT value FROM sync_state WHERE key = ?",
                -1,
                &generationStatement,
                nil
            )
            guard generationPrepareResult == SQLITE_OK,
                  let generationStatement else {
                return L10n.format(
                    "无法读取备份代际：%@",
                    String(cString: sqlite3_errmsg(handle))
                )
            }
            defer { sqlite3_finalize(generationStatement) }
            guard sqlite3_bind_text(
                generationStatement,
                1,
                backupGenerationStateKey,
                -1,
                transient
            ) == SQLITE_OK,
            sqlite3_step(generationStatement) == SQLITE_ROW else {
                return L10n.text("备份缺少清空代际")
            }
            let count = Int(sqlite3_column_bytes(generationStatement, 0))
            guard let bytes = sqlite3_column_blob(generationStatement, 0) else {
                return L10n.text("备份代际为空")
            }
            let generation = Data(bytes: bytes, count: count)
            guard generation == expectedGeneration else {
                return L10n.text("备份代际不匹配")
            }
        }
        return nil
    }

    private func transaction(
        backupAfterCommit: BackupAfterCommit = .routine,
        _ body: () throws -> Void
    ) throws {
        let resetGeneration: Data?
        switch backupAfterCommit {
        case .routine:
            resetGeneration = nil
        case .resetHistory where maintenanceReady:
            let generation = Data(UUID().uuidString.utf8)
            // This marker is durable before BEGIN. If the process is killed
            // after COMMIT but before old backups are removed, recovery rejects
            // every snapshot that does not contain the same generation.
            try Self.writeDurableGeneration(
                generation,
                to: Self.pendingBackupResetURL(for: url)
            )
            resetGeneration = generation
        case .resetHistory:
            resetGeneration = nil
        }

        do {
            try execute("BEGIN IMMEDIATE TRANSACTION")
        } catch {
            let beginError = error
            if resetGeneration != nil {
                try Self.removeItemIfPresent(
                    at: Self.pendingBackupResetURL(for: url)
                )
                try Self.synchronizeDirectory(containing: url)
            }
            throw beginError
        }
        var reachedCommit = false
        do {
            try body()
            if let resetGeneration {
                try updateStateWithoutTransaction(
                    key: Self.backupGenerationStateKey,
                    value: resetGeneration
                )
            }
            reachedCommit = true
            try execute("COMMIT")
        } catch {
            var rollbackSucceeded = false
            do {
                try execute("ROLLBACK")
                rollbackSucceeded = true
            } catch {
                rollbackSucceeded = false
            }
            if let resetGeneration, !reachedCommit, rollbackSucceeded {
                // Only remove the pre-BEGIN pending barrier when the failure
                // occurred strictly before COMMIT, ROLLBACK succeeded, and the
                // database does not hold the uncommitted reset generation.
                // When COMMIT itself fails, keep the barrier fail-closed.
                if let currentGeneration = try? stateData(
                    forKey: Self.backupGenerationStateKey
                ), currentGeneration == resetGeneration {
                    // Leave the pending barrier intact.
                } else if (try? stateData(
                    forKey: Self.backupGenerationStateKey
                )) != resetGeneration {
                    try? Self.removeItemIfPresent(
                        at: Self.pendingBackupResetURL(for: url)
                    )
                    try? Self.synchronizeDirectory(containing: url)
                }
            }
            throw error
        }

        // COMMIT is the irreversible data boundary. Backup maintenance must
        // never turn a successfully persisted clear/replace into a reported
        // mutation failure, which would leave UI memory behind the database.
        guard maintenanceReady else { return }
        switch backupAfterCommit {
        case .routine:
            scheduleRollingBackupIfNeeded()
        case .resetHistory:
            guard let resetGeneration else { return }
            do {
                try resetRollingBackupsAndSchedule(
                    generation: resetGeneration
                )
            } catch {
                // The pre-COMMIT pending marker remains durable and rejects
                // every old generation. Retry cleanup/snapshot asynchronously;
                // launch-time reconciliation provides a second recovery path.
                Self.enqueueBackupResetMaintenance(BackupResetJob(
                    databasePath: url.path,
                    generation: resetGeneration
                ))
            }
        }
    }

    private func bindTimestampReference(_ date: Date, at index: Int32, to statement: OpaquePointer) throws {
        let legacyDate = Date(timeIntervalSince1970: date.timeIntervalSince1970)
        let result = legacyDate == date
            ? sqlite3_bind_null(statement, index)
            : sqlite3_bind_double(statement, index, date.timeIntervalSinceReferenceDate)
        guard result == SQLITE_OK else { throw DatabaseError.bind(lastErrorMessage) }
    }

    private func decodedTimestamp(from statement: OpaquePointer, referenceColumn: Int32) -> Date {
        let unix = sqlite3_column_double(statement, 1)
        if sqlite3_column_type(statement, referenceColumn) != SQLITE_NULL {
            let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, referenceColumn))
            if date.timeIntervalSince1970 == unix { return date }
        }
        return Date(timeIntervalSince1970: unix)
    }

    private func decodePoint(from statement: OpaquePointer) throws -> LocationPoint {
        guard let idText = sqlite3_column_text(statement, 0),
              let sourceText = sqlite3_column_text(statement, 6),
              let id = UUID(uuidString: String(cString: idText)) else {
            throw DatabaseError.step(L10n.text("数据库中存在无法识别的地点记录"))
        }
        let missing = LocationPoint.MissingMeasurements(rawValue: Int(sqlite3_column_int(statement, 8)))
        let point = LocationPoint(
            id: id,
            timestamp: decodedTimestamp(from: statement, referenceColumn: 9),
            latitude: sqlite3_column_double(statement, 2),
            longitude: sqlite3_column_double(statement, 3),
            altitude: missing.contains(.altitude) ? nil : sqlite3_column_double(statement, 4),
            horizontalAccuracy: missing.contains(.horizontalAccuracy) ? nil : sqlite3_column_double(statement, 5),
            source: LocationPoint.Source(
                rawValue: String(cString: sourceText)
            ) ?? .cloud,
            needsUpload: sqlite3_column_int(statement, 7) != 0
        )
        guard point.hasValidCoordinate,
              point.timestamp.timeIntervalSince1970.isFinite,
              point.altitude.isFinite,
              point.horizontalAccuracy.isFinite,
              point.horizontalAccuracy >= 0 else {
            throw DatabaseError.step(L10n.text("数据库中存在损坏的地点坐标"))
        }
        return point
    }

    private func hasColumn(_ column: String, in table: String) throws -> Bool {
        let statement = try prepare("PRAGMA table_info(\(table))")
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: name) == column { return true }
        }
        return false
    }

    private func userVersion() throws -> Int {
        let statement = try prepare("PRAGMA user_version")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.step(lastErrorMessage)
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw DatabaseError.open(L10n.text("数据库已经关闭")) }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? lastErrorMessage
            sqlite3_free(errorPointer)
            throw DatabaseError.execute(message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else { throw DatabaseError.open(L10n.text("数据库已经关闭")) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw DatabaseError.prepare(lastErrorMessage)
        }
        return statement
    }

    private func bind(
        _ value: String,
        at index: Int32,
        to statement: OpaquePointer
    ) throws {
        guard sqlite3_bind_text(
            statement,
            index,
            value,
            -1,
            Self.transient
        ) == SQLITE_OK else {
            throw DatabaseError.bind(lastErrorMessage)
        }
    }

    private func bind(
        _ value: Data,
        at index: Int32,
        to statement: OpaquePointer
    ) throws {
        let result: Int32
        if value.isEmpty {
            result = sqlite3_bind_zeroblob(statement, index, 0)
        } else {
            result = value.withUnsafeBytes { bytes in
                sqlite3_bind_blob(
                    statement,
                    index,
                    bytes.baseAddress,
                    Int32(bytes.count),
                    Self.transient
                )
            }
        }
        guard result == SQLITE_OK else {
            throw DatabaseError.bind(lastErrorMessage)
        }
    }

    private var lastErrorMessage: String {
        guard let database else { return L10n.text("数据库已经关闭") }
        return String(cString: sqlite3_errmsg(database))
    }

    private func closeHandleOnly() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }

    private func unregisterConnection() {
        guard let registeredConnectionPath else { return }
        Self.maintenanceCoordinator.lock.lock()
        let currentCount = Self.maintenanceCoordinator.activeConnections[
            registeredConnectionPath,
            default: 0
        ]
        if currentCount <= 1 {
            Self.maintenanceCoordinator.activeConnections.removeValue(
                forKey: registeredConnectionPath
            )
        } else {
            Self.maintenanceCoordinator.activeConnections[registeredConnectionPath] = currentCount - 1
        }
        Self.maintenanceCoordinator.lock.unlock()
        self.registeredConnectionPath = nil
    }

    private static func beginExclusiveStorageMaintenance(
        at url: URL,
        expectedActiveConnections: Int
    ) throws -> StorageMaintenanceLease {
        let path = url.standardizedFileURL.path
        maintenanceCoordinator.lock.lock()
        defer { maintenanceCoordinator.lock.unlock() }

        guard !maintenanceCoordinator.blockedPaths.contains(path) else {
            throw DatabaseError.recovery(L10n.text("地点数据库已经在进行排他维护"))
        }
        let activeCount = maintenanceCoordinator.activeConnections[path, default: 0]
        guard activeCount == expectedActiveConnections else {
            throw DatabaseError.recovery(L10n.format(
                "地点数据库仍被其他任务使用（连接数 %lld）",
                Int64(activeCount)
            ))
        }
        maintenanceCoordinator.blockedPaths.insert(path)
        return StorageMaintenanceLease(path: path)
    }

    private static func endExclusiveStorageMaintenance(path: String) {
        maintenanceCoordinator.lock.lock()
        maintenanceCoordinator.blockedPaths.remove(path)
        maintenanceCoordinator.lock.unlock()
    }

    struct ReadOnlyHistoryProbe: Sendable {
        let hasLocationPoints: Bool
        let hasLegacyJSONMigrationMarker: Bool
    }

    /// Returns true when an interrupted recovery left recovery staging files
    /// beside `databaseURL` (even if `databaseURL` itself was removed just
    /// before installing the recovery snapshot).
    static func hasPendingRecoveryArtifacts(for databaseURL: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: recoveryMarkerURL(for: databaseURL).path)
            || fm.fileExists(atPath: recoveryReadyURL(for: databaseURL).path)
    }

    /// Inspects whether a SQLite store contains at least one location point
    /// and whether the legacy JSON migration marker has been recorded, without
    /// opening read-write, running migrations, or triggering recovery/backup
    /// maintenance. When no non-empty WAL file exists, opens with `immutable=1`
    /// so SQLite never creates `-wal`/`-shm` sidecars or waits on file locks.
    static func probePersistedHistoryReadOnly(
        at databaseURL: URL,
        legacyJSONMigrationKey: String
    ) throws -> ReadOnlyHistoryProbe {
        let walPath = databaseURL.path + "-wal"
        let walSize = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size] as? NSNumber)?.int64Value ?? 0
        let hasActiveWAL = FileManager.default.fileExists(atPath: walPath) && walSize > 0

        var handle: OpaquePointer?
        let openResult: Int32
        if hasActiveWAL {
            openResult = sqlite3_open_v2(
                databaseURL.path,
                &handle,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                nil
            )
        } else {
            var components = URLComponents(
                url: databaseURL.standardizedFileURL,
                resolvingAgainstBaseURL: false
            )
            components?.queryItems = [URLQueryItem(name: "immutable", value: "1")]
            guard let immutableURI = components?.string else {
                throw DatabaseError.open(L10n.text("无法构造只读数据库路径"))
            }
            openResult = sqlite3_open_v2(
                immutableURI,
                &handle,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI,
                nil
            )
        }
        guard openResult == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? L10n.format("SQLite 错误 %lld", Int64(openResult))
            if let handle { sqlite3_close(handle) }
            throw DatabaseError.open(message)
        }
        defer { sqlite3_close(handle) }
        // Never stall MainActor waiting on a write lock; fail closed instead.
        sqlite3_busy_timeout(handle, 0)

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        func tableExists(_ name: String) throws -> Bool {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                handle,
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
                -1,
                &statement,
                nil
            ) == SQLITE_OK, let statement else {
                throw DatabaseError.prepare(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, name, -1, transient) == SQLITE_OK else {
                throw DatabaseError.bind(String(cString: sqlite3_errmsg(handle)))
            }
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                return true
            case SQLITE_DONE:
                return false
            default:
                throw DatabaseError.step(String(cString: sqlite3_errmsg(handle)))
            }
        }

        let hasLocationPoints: Bool
        if try tableExists("location_points") {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                handle,
                "SELECT 1 FROM location_points LIMIT 1",
                -1,
                &statement,
                nil
            ) == SQLITE_OK, let statement else {
                throw DatabaseError.prepare(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(statement) }
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                hasLocationPoints = true
            case SQLITE_DONE:
                hasLocationPoints = false
            default:
                throw DatabaseError.step(String(cString: sqlite3_errmsg(handle)))
            }
        } else {
            hasLocationPoints = false
        }

        let hasLegacyJSONMigrationMarker: Bool
        if try tableExists("sync_state") {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                handle,
                "SELECT 1 FROM sync_state WHERE key = ? LIMIT 1",
                -1,
                &statement,
                nil
            ) == SQLITE_OK, let statement else {
                throw DatabaseError.prepare(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, legacyJSONMigrationKey, -1, transient) == SQLITE_OK else {
                throw DatabaseError.bind(String(cString: sqlite3_errmsg(handle)))
            }
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                hasLegacyJSONMigrationMarker = true
            case SQLITE_DONE:
                hasLegacyJSONMigrationMarker = false
            default:
                throw DatabaseError.step(String(cString: sqlite3_errmsg(handle)))
            }
        } else {
            hasLegacyJSONMigrationMarker = false
        }

        return ReadOnlyHistoryProbe(
            hasLocationPoints: hasLocationPoints,
            hasLegacyJSONMigrationMarker: hasLegacyJSONMigrationMarker
        )
    }

    private func close() {
        maintenanceReady = false
        closeHandleOnly()
        unregisterConnection()
    }
}
