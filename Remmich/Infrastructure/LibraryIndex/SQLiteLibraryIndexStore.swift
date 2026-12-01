import Foundation
import OSLog
import SQLite3

actor SQLiteLibraryIndexStore: LibraryIndexStoring, AlbumCatalogStoring, PartnerTimelineCertificateStoring {
    static let currentSchemaVersion = 2
    static let currentCacheSchemaVersion = 1
    private static let logger = Logger(subsystem: "io.github.ender-wang.Remmich", category: "AccountStorage")

    private let layout: AccountStorageLayout
    private var connection: SQLiteConnection?
    private var activeNamespace: String?
    private var removedNamespaces: Set<String> = []

    init(databaseURL: URL? = nil) {
        if let databaseURL {
            layout = .init(storageDirectory: databaseURL.deletingLastPathComponent())
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            layout = .init(storageDirectory: base
                .appending(path: "Remmich", directoryHint: .isDirectory)
                .appending(path: "LibraryIndex", directoryHint: .isDirectory))
        }
    }

    func prepare(scope: MediaAccountScope) async throws {
        _ = try preparedDatabase(scope: scope)
    }

    /// 只读取原账号目录中的查询凭据；缺失/损坏/未知格式返回未确认，绝不据此接受旧计数复用。
    func loadPartnerTimelineCertificate(scope: MediaAccountScope) throws -> PartnerTimelineCertificate? {
        guard try canRead(scope) else { return nil }
        let file = layout.directory(namespace: scope.cacheNamespace).appending(path: "partner-timeline-policy.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        guard data.count <= 1_048_576, let value = try? JSONDecoder().decode(PartnerTimelineCertificate.self, from: data),
              value.validates(scope: scope) else { return nil }
        return value
    }

    /// certificate绑定即将accept的新代际；原子写失败就阻止accept，崩溃后与旧accepted代际不符则强制重读。
    /// 不改SQL表/旧迁移；账号已移除时preparedDatabase拒绝，不复活其目录或任何备份回执。
    func stagePartnerTimelineCertificate(_ certificate: PartnerTimelineCertificate, scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        guard certificate.validates(scope: scope) else { throw PartnerTimelinePolicyError.invalidPolicy }
        let database = try preparedDatabase(scope: scope)
        try requireBuildingGeneration(certificate.generation, scope: scope, database: database)
        let file = layout.directory(namespace: scope.cacheNamespace).appending(path: "partner-timeline-policy.json")
        let data = try JSONEncoder().encode(certificate)
        guard data.count <= 1_048_576 else { throw PartnerTimelinePolicyError.invalidPolicy }
        try Task.checkCancellation()
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
        #endif
    }

    func loadMediaExports(scope: MediaAccountScope) throws -> MediaExportJournal {
        guard try canRead(scope) else { return .init() }
        let db = try preparedDatabase(scope: scope)
        guard let json = try db.scalarText("SELECT payload FROM main.media_exports WHERE scope=?", [.text(scope.cacheNamespace)]) else { return .init() }
        return try JSONDecoder().decode(MediaExportJournal.self, from: Data(json.utf8))
    }

    /// history只能来自本账号显式导入；原子保存完整接续记录，不写源SQLite或已有备份回执，移除账号后拒绝重建。
    func savePhotoBackupHistory(_ history: PhotoBackupHistory, scope: MediaAccountScope) throws {
        try Task.checkCancellation(); try history.validate(scope: scope)
        let data = try JSONEncoder().encode(history)
        guard data.count <= 134_217_728, let json = String(data: data, encoding: .utf8) else { throw PhotoBackupContinuityError.invalidHistory }
        let db = try preparedDatabase(scope: scope)
        try db.execute("CREATE TABLE IF NOT EXISTS main.photo_backup_history(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE,payload TEXT NOT NULL)")
        try Task.checkCancellation()
        try db.execute("INSERT INTO main.photo_backup_history(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload", [.text(scope.cacheNamespace), .text(json)])
    }

    /// scope固定为当前认证账号；旧库无记录返回nil，损坏/跨账号数据抛错，不能据此回退为全库新上传。
    func loadPhotoBackupHistory(scope: MediaAccountScope) throws -> PhotoBackupHistory? {
        try Task.checkCancellation()
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='photo_backup_history'") == 1,
              let json = try db.scalarText("SELECT payload FROM main.photo_backup_history WHERE scope=?", [.text(scope.cacheNamespace)]) else { return nil }
        guard json.utf8.count <= 134_217_728 else { throw PhotoBackupContinuityError.invalidHistory }
        let history = try JSONDecoder().decode(PhotoBackupHistory.self, from: Data(json.utf8))
        try history.validate(scope: scope); try Task.checkCancellation()
        return history
    }

    /// scope来自当前认证账号；读取该账号原片备份日志，不存在时返回空日志，不重建已移除账号。
    /// 旧版本/损坏或跨namespace的日志抛错，调用方不得以空值覆盖恢复资料。
    func loadPhotoBackups(scope: MediaAccountScope) throws -> PhotoBackupJournal {
        guard try canRead(scope) else { return .init(namespace: scope.cacheNamespace) }
        let db = try photoBackupDatabase(scope: scope)
        guard let header = try photoBackupHeader(scope: scope, database: db) else {
            return .init(namespace: scope.cacheNamespace)
        }
        let jobs = try db.query("SELECT job_id,stage,payload FROM main.photo_backup_jobs WHERE scope=? ORDER BY position",
                                [.text(scope.cacheNamespace)], map: Self.decodePhotoBackupJob)
        let journal = PhotoBackupJournal(header: header, jobs: jobs)
        try journal.validate(namespace: scope.cacheNamespace)
        return journal
    }

    /// scope为当前认证账号；只读取已验证日志头的独立后台同意，不恢复/改写任务或读取任务数组。
    /// 无日志/已删除账号返回false，坏版本或跨账号资料抛错，不以损坏状态猜测同意。
    func photoBackupBackgroundEnabled(scope: MediaAccountScope) throws -> Bool {
        guard try canRead(scope) else { return false }
        let database = try photoBackupDatabase(scope: scope)
        return try photoBackupHeader(scope: scope, database: database)?.backgroundAutomaticEnabled == true
    }

    /// Reads only explicit v5 native foreground consent; no task restoration, scan or original read.
    func photoBackupNativeForegroundEnabled(scope: MediaAccountScope) throws -> Bool {
        guard try canRead(scope) else { return false }
        let database = try photoBackupDatabase(scope: scope)
        return try photoBackupHeader(scope: scope, database: database)?.nativeForegroundBackupEnabled == true
    }

    /// journal为冷快照/明确扫描结果，scope为同一账号；批量事务创建任务并保存扫描顺序，热转换使用savePhotoBackupJob。
    /// 已有未知版本或损坏旧日志不能覆盖；账号删除后不能重建其日志。
    func savePhotoBackups(_ journal: PhotoBackupJournal, scope: MediaAccountScope,
                          nativeCheckpoint: PhotoBackupNativeCheckpoint? = nil, invalidateNativeCheckpoint: Bool = false) throws
    {
        try Task.checkCancellation()
        try journal.validate(namespace: scope.cacheNamespace)
        try nativeCheckpoint?.validate(namespace: scope.cacheNamespace)
        let db = try photoBackupDatabase(scope: scope)
        try db.transaction {
            if let previous = try photoBackupHeader(scope: scope, database: db) {
                // 双图恢复格式不能退回忽略JPEG的旧结构；拒绝覆盖而非把旧读取器的空快照当成用户删除。
                guard previous.version < 3 || journal.version >= previous.version else { throw PhotoBackupStateError.invalidJournal }
                // 整体替换仅用于扫描/冷快照；先验证已有恢复资料，不能用新空快照覆盖损坏任务行。
                let saved = try db.query("SELECT job_id,stage,payload FROM main.photo_backup_jobs WHERE scope=? ORDER BY position",
                                         [.text(scope.cacheNamespace)], map: Self.decodePhotoBackupJob)
                try PhotoBackupJournal(header: previous, jobs: saved).validate(namespace: scope.cacheNamespace)
            }
            try replacePhotoBackupRows(journal, scope: scope, database: db)
            if let nativeCheckpoint {
                guard journal.scanSource == .nativeLibrary else { throw PhotoBackupStateError.invalidJournal }
                let data = try JSONEncoder().encode(nativeCheckpoint)
                guard data.count <= 67_108_864 else { throw PhotoBackupStateError.invalidJournal }
                try db.execute("CREATE TABLE IF NOT EXISTS main.photo_backup_native_checkpoint(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE,payload TEXT NOT NULL)")
                try db.execute("INSERT INTO main.photo_backup_native_checkpoint(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload",
                               [.text(scope.cacheNamespace), .text(String(decoding: data, as: UTF8.self))])
            } else if invalidateNativeCheckpoint,
                      try db.scalarInt64("SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='photo_backup_native_checkpoint'") == 1
            {
                try db.execute("DELETE FROM main.photo_backup_native_checkpoint WHERE scope=?", [.text(scope.cacheNamespace)])
            }
            try Task.checkCancellation()
        }
    }

    /// Optimization state only. A missing/invalid cursor requires a baseline, never a queue reset.
    func loadPhotoBackupNativeCheckpoint(scope: MediaAccountScope) throws -> PhotoBackupNativeCheckpoint? {
        try Task.checkCancellation()
        guard try canRead(scope) else { return nil }
        let db = try photoBackupDatabase(scope: scope)
        guard try db.scalarInt64("SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name='photo_backup_native_checkpoint'") == 1,
              let json = try db.scalarText("SELECT payload FROM main.photo_backup_native_checkpoint WHERE scope=?", [.text(scope.cacheNamespace)]),
              json.utf8.count <= 67_108_864,
              let value = try? JSONDecoder().decode(PhotoBackupNativeCheckpoint.self, from: Data(json.utf8)),
              (try? value.validate(namespace: scope.cacheNamespace)) != nil else { return nil }
        return value
    }

    /// 自动化及原生iCloud选项只更新当前账号的已验证日志头；不读取、删除或重写整份任务队列。
    func updatePhotoBackupAutomationSettings(scope: MediaAccountScope, foreground: Bool? = nil,
                                             background: Bool? = nil, networkRecovery: Bool? = nil, nativeForeground: Bool? = nil,
                                             nativeAllowCloud: Bool? = nil) throws
    {
        try Task.checkCancellation()
        let db = try photoBackupDatabase(scope: scope)
        try db.transaction {
            guard let previous = try photoBackupHeader(scope: scope, database: db) else { throw PhotoBackupStateError.invalidJournal }
            var header = PhotoBackupJournal.Header(
                version: previous.version, namespace: previous.namespace, selectedAlbumIDs: previous.selectedAlbumIDs,
                allowCloud: previous.allowCloud, excludedAlbumIDs: previous.excludedAlbumIDs, rawJPEGVersion: previous.rawJPEGVersion,
                foregroundAutomaticEnabled: foreground ?? previous.foregroundAutomaticEnabled,
                backgroundAutomaticEnabled: background ?? previous.backgroundAutomaticEnabled,
                foregroundNetworkRecoveryEnabled: networkRecovery ?? previous.foregroundNetworkRecoveryEnabled,
                scanSource: previous.scanSource, nativeForegroundBackupEnabled: previous.nativeForegroundBackupEnabled
            )
            if let nativeForeground {
                var native = PhotoBackupJournal(header: header, jobs: [])
                try native.setNativeForegroundBackupEnabled(nativeForeground)
                header = native.header
            }
            if let nativeAllowCloud {
                var native = PhotoBackupJournal(header: header, jobs: [])
                try native.setNativeLibraryCloudAccess(nativeAllowCloud)
                header = native.header
            }
            try header.validate(namespace: scope.cacheNamespace)
            let json = try String(decoding: JSONEncoder().encode(header), as: UTF8.self)
            try db.execute("UPDATE main.photo_backup_headers SET payload=? WHERE scope=?", [.text(json), .text(scope.cacheNamespace)])
            try Task.checkCancellation()
        }
    }

    /// job必须已由批量扫描创建且源版本相同；只验证/编码/更新这一行，不插入未知任务或重写其他回执。
    /// 调用方须在下一次导出/网络副作用前等待成功，并仍检查自己的账号/端点代际。
    func savePhotoBackupJob(_ job: PhotoBackupJob, scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        try job.validate()
        let db = try photoBackupDatabase(scope: scope)
        try db.transaction {
            guard let header = try photoBackupHeader(scope: scope, database: db),
                  !job.requiresImagePair || [3, 4, 5].contains(header.version),
                  let saved = try db.queryOne("SELECT job_id,stage,payload FROM main.photo_backup_jobs WHERE scope=? AND job_id=?",
                                              [.text(scope.cacheNamespace), .text(job.id.uuidString)], map: Self.decodePhotoBackupJob),
                  saved.source == job.source else { throw PhotoBackupStateError.invalidTransition }
            try updatePhotoBackupRow(job, scope: scope, database: db)
            try Task.checkCancellation()
        }
    }

    /// 已完整读取远端候选且逐项复核的有限匹配批次；事务只更新这些queued行，取消或任何坏行整批回滚。
    func checkpointPhotoBackupMatches(_ jobs: [PhotoBackupJob], scope: MediaAccountScope, associations: [LocalMediaAssociation] = []) throws {
        try Task.checkCancellation()
        guard jobs.count <= 64, associations.count <= jobs.count, Set(jobs.map(\.id)).count == jobs.count else { throw PhotoBackupStateError.invalidJournal }
        let db = try photoBackupDatabase(scope: scope)
        try db.execute("CREATE TABLE IF NOT EXISTS main.photo_sync_associations(scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,remote_id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(scope,remote_id))")
        try db.transaction {
            guard let header = try photoBackupHeader(scope: scope, database: db) else { throw PhotoBackupStateError.invalidJournal }
            for expected in jobs {
                try Task.checkCancellation()
                guard let saved = try db.queryOne("SELECT job_id,stage,payload FROM photo_backup_jobs WHERE scope=? AND job_id=?",
                                                  [.text(scope.cacheNamespace), .text(expected.id.uuidString)], map: Self.decodePhotoBackupJob),
                    saved.source == expected.source, saved.stage == .queued,
                    !saved.requiresImagePair || [3, 4, 5].contains(header.version) else { throw PhotoBackupStateError.invalidTransition }
                var matched = saved
                try matched.confirmExistingMatch()
                try matched.validate()
                try updatePhotoBackupRow(matched, scope: scope, database: db)
            }
            for association in associations {
                try Task.checkCancellation()
                guard jobs.contains(where: { $0.source.localID == association.localIdentity.localIdentifier && $0.source.modifiedAt == association.localIdentity.modificationDate }),
                      association.remoteRevision.timeIntervalSince1970.isFinite,
                      Data(base64Encoded: association.checksum)?.count == 20 else { throw PhotoBackupStateError.invalidJournal }
                let json = try String(decoding: JSONEncoder().encode(association), as: UTF8.self)
                try db.execute("INSERT INTO main.photo_sync_associations(scope,remote_id,payload) VALUES(?,?,?) ON CONFLICT(scope,remote_id) DO UPDATE SET payload=excluded.payload",
                               [.text(scope.cacheNamespace), .text(association.remoteID.uuidString), .text(json)])
            }
            try Task.checkCancellation()
        }
    }

    /// 与备份检查点同事务保存的显示关联；仅供同账号、当前Photos授权/版本的Reader再次核证。
    func loadPhotoSyncAssociations(scope: MediaAccountScope) throws -> [LocalMediaAssociation] {
        guard try canRead(scope) else { return [] }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT 1 FROM main.sqlite_master WHERE type='table' AND name='photo_sync_associations'") == 1 else { return [] }
        let generation = try db.scalarInt64("SELECT accepted_generation FROM main.sync_state WHERE scope=?", [.text(scope.cacheNamespace)]) ?? -1
        return try db.query("""
        SELECT m.payload,a.updated_at,a.checksum,a.owner_id,a.is_trashed,a.is_offline,a.kind
        FROM main.photo_sync_associations m
        LEFT JOIN main.assets a ON a.scope=m.scope AND a.generation=? AND a.asset_id=lower(m.remote_id)
        WHERE m.scope=?
        """, [.int64(generation), .text(scope.cacheNamespace)]) { row in
            let value = try Self.decode(LocalMediaAssociation.self, from: row.text(0))
            guard value.displayRevision == nil,
                  let version = row.optionalDouble(1), version.isFinite,
                  row.optionalText(2).map({ $0 == value.checksum }) ?? true,
                  let owner = row.optionalText(3).flatMap(UUID.init(uuidString:)), let expectedOwner = UUID(uuidString: scope.userID), owner == expectedOwner,
                  row.optionalInt(4) == 0, row.optionalInt(5) == 0,
                  row.optionalText(6) == (value.localIdentity.mediaKind == .video ? "video" : "image") else { return value }
            // 旧关联已核实同账号同UUID；轻量索引未必含checksum，若存在则必须相同。
            // 这里只补当前已接受图库的显示键，保留原远端版本/源证明，不重排备份任务。
            return LocalMediaAssociation(remoteID: value.remoteID, remoteRevision: value.remoteRevision, localIdentity: value.localIdentity,
                                         checksum: value.checksum, source: value.source, displayRevision: Date(timeIntervalSince1970: version))
        }
    }

    /// 按需恢复的浏览关联只写独立缓存表，不更新/重新排队任何备份任务或回执。
    func cachePhotoSyncAssociations(_ values: [LocalMediaAssociation], scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        guard values.count <= 64, try canRead(scope) else { throw CancellationError() }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM scopes WHERE scope=?", [.text(scope.cacheNamespace)]) == 1 else { throw CancellationError() }
        try db.execute("CREATE TABLE IF NOT EXISTS main.photo_sync_associations(scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,remote_id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(scope,remote_id))")
        try db.transaction {
            for value in values {
                try Task.checkCancellation()
                let encoded = try JSONEncoder().encode(value)
                _ = try JSONDecoder().decode(LocalMediaAssociation.self, from: encoded)
                try db.execute("INSERT INTO main.photo_sync_associations(scope,remote_id,payload) VALUES(?,?,?) ON CONFLICT(scope,remote_id) DO UPDATE SET payload=excluded.payload",
                               [.text(scope.cacheNamespace), .text(value.remoteID.uuidString), .text(String(decoding: encoded, as: UTF8.self))])
            }
            try Task.checkCancellation()
        }
    }

    /// 按原扫描顺序读取一项queued任务，索引避免每次遍历完成历史；不claim、不上传，worker仍需串行并先保存begin。
    func nextQueuedPhotoBackup(scope: MediaAccountScope) throws -> PhotoBackupJob? {
        try Task.checkCancellation()
        guard try canRead(scope) else { return nil }
        let db = try photoBackupDatabase(scope: scope)
        guard try photoBackupHeader(scope: scope, database: db) != nil else { return nil }
        return try db.queryOne("SELECT job_id,stage,payload FROM main.photo_backup_jobs WHERE scope=? AND stage=? ORDER BY position LIMIT 1",
                               [.text(scope.cacheNamespace), .text(PhotoBackupJob.Stage.queued.rawValue)], map: Self.decodePhotoBackupJob)
    }

    /// 用户停止/离开前台时暂停queued与in-flight，保留部分回执；即使调用Task已取消也须保存暂停结果。
    func pausePhotoBackupWork(scope: MediaAccountScope) throws {
        try pausePhotoBackupRows(scope: scope, includesQueued: true)
    }

    /// 冷启动仅将in-flight恢复为paused，不改queued或自动恢复上传；调用者明确继续后才开始新尝试。
    func recoverPhotoBackupWork(scope: MediaAccountScope) throws {
        try pausePhotoBackupRows(scope: scope, includesQueued: false)
    }

    /// 读取独立组织头与逐组行；缺账本为空，坏JSON/未来格式/跨账号明确报错，不改上传日志。
    func loadPhotoBackupAlbumSync(scope: MediaAccountScope) throws -> PhotoBackupAlbumSyncState {
        guard try canRead(scope) else { return .init(namespace: scope.cacheNamespace) }
        let db = try photoBackupAlbumSyncDatabase(scope: scope)
        guard let json = try db.scalarText("SELECT payload FROM photo_backup_album_sync_headers WHERE scope=?", [.text(scope.cacheNamespace)]) else {
            guard try db.scalarInt64("SELECT COUNT(*) FROM photo_backup_album_sync_operations WHERE scope=?", [.text(scope.cacheNamespace)]) == 0 else { throw PhotoBackupStateError.invalidJournal }
            return .init(namespace: scope.cacheNamespace)
        }
        let header = try JSONDecoder().decode(PhotoBackupAlbumSyncState.Header.self, from: Data(json.utf8))
        let operations = try db.query("SELECT operation_id,phase,payload FROM photo_backup_album_sync_operations WHERE scope=? ORDER BY position",
                                      [.text(scope.cacheNamespace)], map: Self.decodePhotoBackupAlbumSyncOperation)
        let state = PhotoBackupAlbumSyncState(namespace: header.namespace, mappings: header.mappings, operations: operations, version: header.version,
                                              creations: header.creations ?? [], automaticEnabled: header.automaticEnabled ?? false)
        guard header.version < 2 || header.creations != nil, header.version < 3 || header.automaticEnabled != nil else { throw PhotoBackupStateError.invalidJournal }
        try state.validate(namespace: scope.cacheNamespace)
        return state
    }

    /// 只在明确映射/计划事务保存冷快照；先验证旧恢复资料，不能用空值覆盖未来/损坏状态。
    func savePhotoBackupAlbumSyncPlan(_ state: PhotoBackupAlbumSyncState, scope: MediaAccountScope) throws {
        try Task.checkCancellation(); try state.validate(namespace: scope.cacheNamespace)
        let db = try photoBackupAlbumSyncDatabase(scope: scope)
        try db.transaction {
            let previous = try loadPhotoBackupAlbumSync(scope: scope)
            guard state.version >= previous.version else { throw PhotoBackupStateError.invalidJournal }
            let intents = Dictionary(uniqueKeysWithValues: state.creations.map { ($0.id, $0) })
            for old in previous.creations {
                guard let current = intents[old.id] else { throw PhotoBackupStateError.invalidJournal }
                try current.validate(replacing: old)
            }
            let byID = Dictionary(uniqueKeysWithValues: state.operations.map { ($0.id, $0) })
            for old in previous.operations {
                guard let current = byID[old.id], current.localAlbumID == old.localAlbumID, current.targetID == old.targetID,
                      current.source == old.source, current.assets == old.assets else { throw PhotoBackupStateError.invalidJournal }
            }
            // 手动计划/创建回执不能覆盖另一任务刚保存的自动开关；只有窄setter能够改变此意愿。
            var persisted = state
            persisted.automaticEnabled = previous.automaticEnabled
            try db.execute("INSERT INTO photo_backup_album_sync_headers(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload",
                           [.text(scope.cacheNamespace), .text(String(decoding: JSONEncoder().encode(persisted.header), as: UTF8.self))])
            try db.execute("DELETE FROM photo_backup_album_sync_operations WHERE scope=?", [.text(scope.cacheNamespace)])
            for (position, operation) in state.operations.enumerated() {
                try db.execute("INSERT INTO photo_backup_album_sync_operations(scope,operation_id,position,phase,payload) VALUES(?,?,?,?,?)",
                               [.text(scope.cacheNamespace), .text(operation.id.uuidString), .int(position), .text(operation.phase.rawValue),
                                .text(String(decoding: JSONEncoder().encode(operation), as: UTF8.self))])
            }
            try Task.checkCancellation()
        }
    }

    /// 只改当前账号自动意愿；事务fresh读取保留创建/历史，单独写header，不获取上传Coordinator或重写operation行。
    /// enabled来自明确设置，返回完整fresh状态；删除账号/未来格式/取消/持久化失败均抛错且不重建旧账号。
    func setPhotoBackupAlbumSyncAutomaticEnabled(_ enabled: Bool, scope: MediaAccountScope) throws -> PhotoBackupAlbumSyncState {
        try Task.checkCancellation()
        let db = try photoBackupAlbumSyncDatabase(scope: scope)
        var result: PhotoBackupAlbumSyncState? = nil
        try db.transaction {
            var current = try loadPhotoBackupAlbumSync(scope: scope)
            current.version = PhotoBackupAlbumSyncState.currentVersion
            current.automaticEnabled = enabled
            try current.validate(namespace: scope.cacheNamespace)
            try db.execute("INSERT INTO photo_backup_album_sync_headers(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload",
                           [.text(scope.cacheNamespace), .text(String(decoding: JSONEncoder().encode(current.header), as: UTF8.self))])
            try Task.checkCancellation()
            result = current
        }
        guard let result else { throw PhotoBackupStateError.invalidJournal }
        return result
    }

    /// 自动实际发送前只读取当前头，不扫描全部操作；仍验证版本/namespace/创建/意愿字段并遵守账号删除门禁。
    /// scope是当前已认证账号；缺少头/已删除返回false，损坏/未来格式/取消抛错，true才允许继续自动写。
    func photoBackupAlbumSyncAutomaticEnabled(scope: MediaAccountScope) throws -> Bool {
        try Task.checkCancellation()
        guard try canRead(scope) else { return false }
        let db = try photoBackupAlbumSyncDatabase(scope: scope)
        guard let json = try db.scalarText("SELECT payload FROM photo_backup_album_sync_headers WHERE scope=?", [.text(scope.cacheNamespace)]) else { return false }
        let header = try JSONDecoder().decode(PhotoBackupAlbumSyncState.Header.self, from: Data(json.utf8))
        guard header.version < 2 || header.creations != nil, header.version < 3 || header.automaticEnabled != nil else { throw PhotoBackupStateError.invalidJournal }
        try PhotoBackupAlbumSyncState(namespace: header.namespace, mappings: header.mappings, version: header.version,
                                      creations: header.creations ?? [], automaticEnabled: header.automaticEnabled ?? false).validate(namespace: scope.cacheNamespace)
        try Task.checkCancellation()
        return header.automaticEnabled ?? false
    }

    /// 热检查点只更新同身份行；requiresAutomaticConsent为自动路径事务内再核意愿，避免关闭恰在fresh读和落盘之间被越过。
    /// operation/scope仍绑定原计划；默认false保留手动确认，true在已关闭时抛错且不修改行。
    func savePhotoBackupAlbumSyncOperation(_ operation: PhotoBackupAlbumSyncOperation, scope: MediaAccountScope, requiresAutomaticConsent: Bool = false) throws {
        try Task.checkCancellation(); try operation.validate()
        let db = try photoBackupAlbumSyncDatabase(scope: scope)
        try db.transaction {
            guard let json = try db.scalarText("SELECT payload FROM photo_backup_album_sync_headers WHERE scope=?", [.text(scope.cacheNamespace)]) else { throw PhotoBackupStateError.invalidJournal }
            let header = try JSONDecoder().decode(PhotoBackupAlbumSyncState.Header.self, from: Data(json.utf8))
            guard !requiresAutomaticConsent || header.automaticEnabled == true else { throw PhotoBackupStateError.invalidTransition }
            guard header.version < 2 || header.creations != nil, header.version < 3 || header.automaticEnabled != nil else { throw PhotoBackupStateError.invalidJournal }
            try PhotoBackupAlbumSyncState(namespace: header.namespace, mappings: header.mappings, operations: [operation], version: header.version,
                                          creations: header.creations ?? [], automaticEnabled: header.automaticEnabled ?? false).validate(namespace: scope.cacheNamespace)
            guard let previous = try db.queryOne("SELECT operation_id,phase,payload FROM photo_backup_album_sync_operations WHERE scope=? AND operation_id=?",
                                                 [.text(scope.cacheNamespace), .text(operation.id.uuidString)], map: Self.decodePhotoBackupAlbumSyncOperation),
                previous.localAlbumID == operation.localAlbumID, previous.targetID == operation.targetID, previous.source == operation.source, previous.assets == operation.assets
            else {
                throw PhotoBackupStateError.invalidJournal
            }
            try db.execute("UPDATE photo_backup_album_sync_operations SET phase=?,payload=? WHERE scope=? AND operation_id=?",
                           [.text(operation.phase.rawValue), .text(String(decoding: JSONEncoder().encode(operation), as: UTF8.self)), .text(scope.cacheNamespace), .text(operation.id.uuidString)])
            try Task.checkCancellation()
        }
    }

    /// 沿用账号存在/删除门禁；lazy辅助表不提高账号schema版本，也不改变任何上传表。
    private func photoBackupAlbumSyncDatabase(scope: MediaAccountScope) throws -> SQLiteConnection {
        let db = try photoBackupDatabase(scope: scope)
        try db.execute("CREATE TABLE IF NOT EXISTS photo_backup_album_sync_headers(scope TEXT PRIMARY KEY NOT NULL,payload TEXT NOT NULL)")
        try db.execute("CREATE TABLE IF NOT EXISTS photo_backup_album_sync_operations(scope TEXT NOT NULL,operation_id TEXT NOT NULL,position INTEGER NOT NULL,phase TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(scope,operation_id))")
        return db
    }

    /// 行索引与JSON必须一致；不跳过坏行而把部分计划误认为完整。
    private static func decodePhotoBackupAlbumSyncOperation(_ row: SQLiteRow) throws -> PhotoBackupAlbumSyncOperation {
        let operation = try JSONDecoder().decode(PhotoBackupAlbumSyncOperation.self, from: Data(row.text(2).utf8))
        try operation.validate()
        guard row.text(0) == operation.id.uuidString, row.text(1) == operation.phase.rawValue else { throw PhotoBackupStateError.invalidJournal }
        return operation
    }

    /// scope必须已有账号文件；辅助表和旧格式转换不改变既有账号schema或重新创建已删除账号。
    private func photoBackupDatabase(scope: MediaAccountScope) throws -> SQLiteConnection {
        guard try canRead(scope) else { throw CancellationError() }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM scopes WHERE scope=?", [.text(scope.cacheNamespace)]) == 1 else {
            throw CancellationError()
        }
        try createPhotoBackupSchema(db)
        // 旧blob只转换一次；验证和全部行写入同事务，任何错误都保留原恢复资料。
        if try db.scalarInt64("SELECT COUNT(*) FROM main.photo_backups WHERE scope=?", [.text(scope.cacheNamespace)]) == 1 {
            try db.transaction {
                // 事务内重读，避免另一连接已成功转换后重复导入旧blob。
                guard let json = try db.scalarText("SELECT payload FROM main.photo_backups WHERE scope=?", [.text(scope.cacheNamespace)]) else { return }
                let legacy = try JSONDecoder().decode(PhotoBackupJournal.self, from: Data(json.utf8))
                try legacy.validate(namespace: scope.cacheNamespace)
                guard try db.scalarInt64("SELECT COUNT(*) FROM main.photo_backup_headers WHERE scope=?", [.text(scope.cacheNamespace)]) == 0 else {
                    throw PhotoBackupStateError.invalidJournal
                }
                try replacePhotoBackupRows(legacy, scope: scope, database: db)
                try db.execute("DELETE FROM main.photo_backups WHERE scope=?", [.text(scope.cacheNamespace)])
            }
        }
        return db
    }

    /// 返回当前账号独立日志头；只解码小型头部，不读取任务历史，未知版本阻止任何热路径覆盖。
    private func photoBackupHeader(scope: MediaAccountScope, database: SQLiteConnection) throws -> PhotoBackupJournal.Header? {
        guard let json = try database.scalarText("SELECT payload FROM main.photo_backup_headers WHERE scope=?", [.text(scope.cacheNamespace)]) else {
            guard try database.scalarInt64("SELECT 1 FROM main.photo_backup_jobs WHERE scope=? LIMIT 1", [.text(scope.cacheNamespace)]) == nil else {
                throw PhotoBackupStateError.invalidJournal
            }
            return nil
        }
        let header = try JSONDecoder().decode(PhotoBackupJournal.Header.self, from: Data(json.utf8))
        try header.validate(namespace: scope.cacheNamespace)
        return header
    }

    /// journal已完成整体验证；只在明确扫描/冷转换事务内替换header和按顺序排列的任务行。
    private func replacePhotoBackupRows(_ journal: PhotoBackupJournal, scope: MediaAccountScope, database: SQLiteConnection) throws {
        try database.execute("DELETE FROM main.photo_backup_jobs WHERE scope=?", [.text(scope.cacheNamespace)])
        let header = try String(decoding: JSONEncoder().encode(journal.header), as: UTF8.self)
        try database.execute("INSERT INTO main.photo_backup_headers(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload",
                             [.text(scope.cacheNamespace), .text(header)])
        for (position, job) in journal.jobs.enumerated() {
            let json = try String(decoding: JSONEncoder().encode(job), as: UTF8.self)
            try database.execute("INSERT INTO main.photo_backup_jobs(scope,job_id,position,stage,payload) VALUES(?,?,?,?,?)",
                                 [.text(scope.cacheNamespace), .text(job.id.uuidString), .int(position), .text(job.stage.rawValue), .text(json)])
        }
    }

    /// job已由调用路径验证且存在；只更新阶段和当前payload，position/id/source身份不变。
    private func updatePhotoBackupRow(_ job: PhotoBackupJob, scope: MediaAccountScope, database: SQLiteConnection) throws {
        let json = try String(decoding: JSONEncoder().encode(job), as: UTF8.self)
        try database.execute("UPDATE main.photo_backup_jobs SET stage=?,payload=? WHERE scope=? AND job_id=?",
                             [.text(job.stage.rawValue), .text(json), .text(scope.cacheNamespace), .text(job.id.uuidString)])
    }

    /// includesQueued区分用户停止和冷恢复；只解码索引命中的活动行，整批暂停原子提交且不改其他历史。
    private func pausePhotoBackupRows(scope: MediaAccountScope, includesQueued: Bool) throws {
        guard try canRead(scope) else { return }
        let db = try photoBackupDatabase(scope: scope)
        try db.transaction {
            guard try photoBackupHeader(scope: scope, database: db) != nil else { return }
            var stages: [PhotoBackupJob.Stage] = [.exporting, .uploadingMotion, .uploadingPrimary, .verifying]
            if includesQueued {
                stages.append(.queued)
            }
            let placeholders = Array(repeating: "?", count: stages.count).joined(separator: ",")
            let jobs = try db.query("SELECT job_id,stage,payload FROM main.photo_backup_jobs WHERE scope=? AND stage IN (\(placeholders)) ORDER BY position",
                                    [.text(scope.cacheNamespace)] + stages.map { .text($0.rawValue) }, map: Self.decodePhotoBackupJob)
            for var job in jobs {
                job.pause()
                try updatePhotoBackupRow(job, scope: scope, database: db)
            }
        }
    }

    /// row提供独立id/stage和JSON；拒绝索引状态与payload不一致，避免损坏行被跳过或误判完成。
    private static func decodePhotoBackupJob(_ row: SQLiteRow) throws -> PhotoBackupJob {
        let job = try JSONDecoder().decode(PhotoBackupJob.self, from: Data(row.text(2).utf8))
        try job.validate()
        guard row.text(0) == job.id.uuidString, row.text(1) == job.stage.rawValue else { throw PhotoBackupStateError.invalidJournal }
        return job
    }

    private struct AlbumCatalogState: Codable {
        let summaries: [TimelineBucketSummary]
        let revision: String
        let fetchedAt: Date
        let groupedCatalogs: TimelineGroupedCatalogCache?
    }

    func albumCatalog(scope: MediaAccountScope, albumID: String) throws -> AlbumCatalog? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        guard let json = try db.scalarText("SELECT payload FROM album_catalogs WHERE scope=? AND album_id=?",
                                           [.text(scope.cacheNamespace), .text(albumID)]) else { return nil }
        let state = try Self.decode(AlbumCatalogState.self, from: json)
        let rows = try db.query("""
        SELECT m.bucket_key,a.payload FROM album_assets m
        JOIN catalog_assets a ON a.scope=m.scope AND a.asset_id=m.asset_id
        WHERE m.scope=? AND m.album_id=? ORDER BY m.bucket_key,m.position
        """, [.text(scope.cacheNamespace), .text(albumID)]) {
            try (TimelineBucketID(rawValue: $0.text(0)), Self.decode(TimelineAssetSummary.self, from: $0.text(1)))
        }
        var assets = Dictionary(uniqueKeysWithValues: state.summaries.map { ($0.id, [TimelineAssetSummary]()) })
        for (bucket, asset) in rows {
            assets[bucket, default: []].append(asset)
        }
        return AlbumCatalog(summaries: state.summaries, assetsByBucket: assets, revision: state.revision,
                            fetchedAt: state.fetchedAt, groupedCatalogs: state.groupedCatalogs)
    }

    func albumOpeningWindow(scope: MediaAccountScope, albumID: String, limit: Int) throws -> AlbumOpeningWindow? {
        guard limit > 0, try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        let rows = try db.query("""
        SELECT m.bucket_key,a.payload FROM album_assets m
        JOIN album_catalogs c ON c.scope=m.scope AND c.album_id=m.album_id
        JOIN catalog_assets a ON a.scope=m.scope AND a.asset_id=m.asset_id
        WHERE m.scope=? AND m.album_id=? ORDER BY m.bucket_key DESC,m.position ASC,m.asset_id ASC
        LIMIT ?
        """, [.text(scope.cacheNamespace), .text(albumID), .int(min(240, limit))]) {
            try (TimelineBucketID(rawValue: $0.text(0)), Self.decode(TimelineAssetSummary.self, from: $0.text(1)))
        }
        let buckets = Dictionary(grouping: rows, by: \.0).mapValues { $0.map(\.1) }
        guard let snapshot = TimelineOpeningWindow.snapshot(generation: 0, assetsByBucket: buckets) else { return nil }
        let thumbnails = try readOpeningThumbnails(assetIDs: rows.map(\.1.id), scope: scope, database: db)
        return AlbumOpeningWindow(snapshot: snapshot, thumbnails: thumbnails)
    }

    func albumCoverRevision(scope: MediaAccountScope, albumID _: String, assetID: String) throws -> Date? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        return try db.queryOne("SELECT revision FROM catalog_assets WHERE scope=? AND asset_id=?",
                               [.text(scope.cacheNamespace), .text(assetID)]) { $0.date(0) }
    }

    private func saveCanonicalAsset(_ asset: TimelineAssetSummary, scope: MediaAccountScope, database: SQLiteConnection) throws {
        try database.execute("""
        INSERT INTO catalog_assets(scope,asset_id,payload,revision) VALUES(?,?,?,?)
        ON CONFLICT(scope,asset_id) DO UPDATE SET payload=excluded.payload,revision=excluded.revision
        WHERE excluded.revision >= catalog_assets.revision
        """, [.text(scope.cacheNamespace), .text(asset.id), .text(Self.encode(asset)), .date(asset.thumbnailRevision)])
    }

    func collectionTimeline(_ key: String, scope: MediaAccountScope) throws -> LibraryTimelineCatalog? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        return try db.queryOne("SELECT payload FROM library_timelines WHERE scope=? AND catalog_key=?",
                               [.text(scope.cacheNamespace), .text(key)])
        {
            try Self.decode(LibraryTimelineCatalog.self, from: $0.text(0))
        }
    }

    func collectionAssets(_ key: String, bucket: TimelineBucketID, scope: MediaAccountScope) throws -> [TimelineAssetSummary]? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        let arguments: [SQLiteValue] = [.text(scope.cacheNamespace), .text(key), .text(bucket.rawValue)]
        guard try db.scalarInt64("SELECT 1 FROM library_months WHERE scope=? AND catalog_key=? AND bucket=?", arguments) == 1 else { return nil }
        return try db.query("""
        SELECT a.payload,m.stack_payload,m.place_payload FROM library_assets m
        JOIN catalog_assets a ON a.scope=m.scope AND a.asset_id=m.asset_id
        WHERE m.scope=? AND m.catalog_key=? AND m.bucket=? ORDER BY m.position
        """, arguments, map: Self.decodeCollectionAsset)
    }

    func collectionPlaceCovers(scope: MediaAccountScope, offset: Int, limit: Int) throws -> LibraryIndexedPlaces? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        let key = LibraryIndexCard.places.timelineKey
        let selection: [SQLiteValue] = [.text(scope.cacheNamespace), .text(key)]
        guard try db.scalarInt64("SELECT 1 FROM library_timelines WHERE scope=? AND catalog_key=?", selection) == 1 else { return nil }
        let count = try db.scalarInt64("""
        SELECT COUNT(DISTINCT place_key) FROM library_assets WHERE scope=? AND catalog_key=? AND place_key IS NOT NULL
        """, selection) ?? 0
        let covers = try db.query("""
        WITH ranked AS (
            SELECT scope,asset_id,bucket,position,stack_payload,place_payload,
                ROW_NUMBER() OVER(PARTITION BY place_key ORDER BY bucket DESC,position,asset_id) AS place_rank
            FROM library_assets
            WHERE scope=? AND catalog_key=? AND place_key IS NOT NULL
        )
        SELECT a.payload,r.stack_payload,r.place_payload FROM ranked r JOIN catalog_assets a ON a.scope=r.scope AND a.asset_id=r.asset_id
        WHERE r.place_rank=1 ORDER BY r.bucket DESC,r.position,r.asset_id LIMIT ? OFFSET ?
        """, selection + [.int(limit), .int(offset)], map: Self.decodeCollectionAsset)
        return LibraryIndexedPlaces(count: Int(count), covers: covers)
    }

    private static func decodeCollectionAsset(_ row: SQLiteRow) throws -> TimelineAssetSummary {
        var asset = try decode(TimelineAssetSummary.self, from: row.text(0))
        asset.stack = try row.optionalText(1).map { try decode(TimelineStackSummary.self, from: $0) }
        asset.place = try row.optionalText(2).map { try decode(TimelinePlace.self, from: $0) }
        return asset
    }

    func saveCollectionTimeline(_ catalog: LibraryTimelineCatalog, key: String, scope: MediaAccountScope,
                                replacing: [TimelineBucketID: [TimelineAssetSummary]], removing: Set<TimelineBucketID>) throws
    {
        try Task.checkCancellation()
        let db = try preparedDatabase(scope: scope)
        let catalogArguments: [SQLiteValue] = [.text(scope.cacheNamespace), .text(key)]
        try db.transaction {
            for bucket in removing {
                try db.execute("DELETE FROM library_months WHERE scope=? AND catalog_key=? AND bucket=?",
                               catalogArguments + [.text(bucket.rawValue)])
            }
            for (bucket, assets) in replacing {
                try Task.checkCancellation()
                try replaceCollectionMonth(assets, key: key, bucket: bucket, scope: scope, database: db)
            }
            try db.execute("""
            INSERT INTO library_timelines(scope,catalog_key,payload) VALUES(?,?,?)
            ON CONFLICT(scope,catalog_key) DO UPDATE SET payload=excluded.payload
            """, catalogArguments + [.text(Self.encode(catalog))])
            try pruneCanonicalAssets(scope: scope, database: db)
            try Task.checkCancellation()
        }
    }

    func saveCollectionMonth(_ assets: [TimelineAssetSummary], key: String, bucket: TimelineBucketID, scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        let db = try preparedDatabase(scope: scope)
        try db.transaction {
            try replaceCollectionMonth(assets, key: key, bucket: bucket, scope: scope, database: db)
            try Task.checkCancellation()
        }
    }

    private func replaceCollectionMonth(_ assets: [TimelineAssetSummary], key: String, bucket: TimelineBucketID,
                                        scope: MediaAccountScope, database db: SQLiteConnection) throws
    {
        let values: [SQLiteValue] = [.text(scope.cacheNamespace), .text(key), .text(bucket.rawValue)]
        try db.execute("INSERT OR IGNORE INTO library_months(scope,catalog_key,bucket) VALUES(?,?,?)", values)
        try db.execute("DELETE FROM library_assets WHERE scope=? AND catalog_key=? AND bucket=?", values)
        for (position, asset) in assets.enumerated() {
            if position.isMultiple(of: 128) {
                try Task.checkCancellation()
            }
            var canonical = asset
            canonical.stack = nil
            try saveCanonicalAsset(canonical, scope: scope, database: db)
            let place = key == LibraryIndexCard.places.timelineKey && (asset.mediaKind == .image || asset.mediaKind == .video)
                ? asset.place?.directoryID : nil
            try db.execute("""
            INSERT OR IGNORE INTO library_assets(scope,catalog_key,bucket,asset_id,position,place_key,stack_payload,place_payload)
            VALUES(?,?,?,?,?,?,?,?)
            """, values + [.text(asset.id), .int(position), place.map(SQLiteValue.text) ?? .null,
                           asset.stack.map { try .text(Self.encode($0)) } ?? .null,
                           asset.place.map { try .text(Self.encode($0)) } ?? .null])
        }
    }

    func collectionPayload<Value: Decodable & Sendable>(_ type: Value.Type, key: String, scope: MediaAccountScope) throws -> Value? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        return try db.queryOne("SELECT payload FROM library_directories WHERE scope=? AND catalog_key=?",
                               [.text(scope.cacheNamespace), .text(key)])
        {
            try Self.decode(type, from: $0.text(0))
        }
    }

    func saveCollectionPayload(_ value: some Encodable & Sendable, key: String, scope: MediaAccountScope,
                               childPrefix: String? = nil, childIDs: Set<String> = []) throws
    {
        try Task.checkCancellation()
        let db = try preparedDatabase(scope: scope)
        let payload = try Self.encode(value)
        try db.transaction {
            try writeCollectionPayload(payload, key: key, scope: scope, database: db)
            if let childPrefix {
                let arguments: [SQLiteValue] = [.text(scope.cacheNamespace), .text(childPrefix)]
                let previous = try db.query("""
                SELECT catalog_key FROM library_timelines WHERE scope=? AND instr(catalog_key,?)=1
                UNION SELECT catalog_key FROM library_months WHERE scope=? AND instr(catalog_key,?)=1
                """, arguments + arguments) { $0.text(0) }
                let visible = Set(childIDs.map { childPrefix + $0 })
                let removed = previous.filter { !visible.contains($0) }
                for child in removed {
                    let values: [SQLiteValue] = [.text(scope.cacheNamespace), .text(child)]
                    try db.execute("DELETE FROM library_timelines WHERE scope=? AND catalog_key=?", values)
                    try db.execute("DELETE FROM library_months WHERE scope=? AND catalog_key=?", values)
                }
                if !removed.isEmpty {
                    try pruneCanonicalAssets(scope: scope, database: db)
                }
            }
            try Task.checkCancellation()
        }
    }

    func saveCollectionMemories(_ entries: [TimelineMemorySummary], scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        let db = try preparedDatabase(scope: scope)
        let covers = entries.map {
            TimelineMemorySummary(id: $0.id, memoryAt: $0.memoryAt, sourceYear: $0.sourceYear,
                                  assets: Array($0.assets.prefix(1)), availableOn: $0.availableOn)
        }
        try db.transaction {
            try writeCollectionPayload(Self.encode(entries), key: LibraryIndexCard.memories.rawValue, scope: scope, database: db)
            try writeCollectionPayload(Self.encode(covers), key: "memoryCovers", scope: scope, database: db)
            try Task.checkCancellation()
        }
    }

    private func writeCollectionPayload(_ payload: String, key: String, scope: MediaAccountScope, database db: SQLiteConnection) throws {
        try db.execute("""
        INSERT INTO library_directories(scope,catalog_key,payload) VALUES(?,?,?)
        ON CONFLICT(scope,catalog_key) DO UPDATE SET payload=excluded.payload
        """, [.text(scope.cacheNamespace), .text(key), .text(payload)])
    }

    func saveAlbumCatalog(_ catalog: AlbumCatalog, scope: MediaAccountScope, albumID: String) throws {
        guard try canRead(scope) else { return }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM albums WHERE scope=? AND album_id=?",
                                 [.text(scope.cacheNamespace), .text(albumID)]) == 1 else { return }
        try db.transaction {
            try db.execute("DELETE FROM album_assets WHERE scope=? AND album_id=?", [.text(scope.cacheNamespace), .text(albumID)])
            for (bucket, assets) in catalog.assetsByBucket {
                for (position, asset) in assets.enumerated() {
                    try saveCanonicalAsset(asset, scope: scope, database: db)
                    try db.execute("""
                    INSERT INTO album_assets(scope,album_id,asset_id,bucket_key,position) VALUES(?,?,?,?,?)
                    """, [.text(scope.cacheNamespace), .text(albumID), .text(asset.id), .text(bucket.rawValue), .int(position)])
                }
            }
            let state = AlbumCatalogState(summaries: catalog.summaries, revision: catalog.revision,
                                          fetchedAt: catalog.fetchedAt, groupedCatalogs: catalog.groupedCatalogs)
            try db.execute("""
            INSERT INTO album_catalogs(scope,album_id,payload) VALUES(?,?,?)
            ON CONFLICT(scope,album_id) DO UPDATE SET payload=excluded.payload
            """, [.text(scope.cacheNamespace), .text(albumID), .text(Self.encode(state))])
            try pruneCanonicalAssets(scope: scope, database: db)
        }
    }

    func albumList(scope: MediaAccountScope) throws -> [AlbumSummary]? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM album_lists WHERE scope=?", [.text(scope.cacheNamespace)]) == 1 else { return nil }
        return try db.query("SELECT payload FROM albums WHERE scope=? ORDER BY position", [.text(scope.cacheNamespace)]) {
            try Self.decode(AlbumSummary.self, from: $0.text(0))
        }
    }

    func cachedAlbumOverview(scope: MediaAccountScope) throws -> CachedAlbumOverview? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        let namespace = SQLiteValue.text(scope.cacheNamespace)
        guard try db.scalarInt64("SELECT COUNT(*) FROM album_lists WHERE scope=?", [namespace]) == 1 else { return nil }
        let rows = try db.query("""
        SELECT a.payload, cover.revision
        FROM albums a LEFT JOIN catalog_assets cover
          ON cover.scope=a.scope AND cover.asset_id=json_extract(a.payload, '$.thumbnailAssetID')
        WHERE a.scope=? ORDER BY a.position
        """, [namespace]) {
            try (Self.decode(AlbumSummary.self, from: $0.text(0)), $0.optionalDate(1))
        }
        let revisions = rows.reduce(into: [String: Date]()) { result, row in
            if let revision = row.1 {
                result[row.0.id] = revision
            }
        }
        return CachedAlbumOverview(albums: rows.map(\.0), coverRevisions: revisions)
    }

    func albumCoverThumbnails(scope: MediaAccountScope, assetIDs: [String]) throws -> [LibraryIndexDerivativeRecord] {
        guard !assetIDs.isEmpty, try canRead(scope) else { return [] }
        return try readOpeningThumbnails(assetIDs: assetIDs, scope: scope, database: preparedDatabase(scope: scope))
    }

    func albumIndexSummary(scope: MediaAccountScope) throws -> AlbumIndexSummary? {
        guard try canRead(scope) else { return nil }
        let db = try preparedDatabase(scope: scope)
        let namespace = SQLiteValue.text(scope.cacheNamespace)
        guard try db.scalarInt64("SELECT COUNT(*) FROM album_lists WHERE scope=?", [namespace]) == 1 else { return nil }
        return try db.queryOne("""
        SELECT COUNT(*), COUNT(c.album_id),
               (SELECT COUNT(*) FROM album_assets m
                JOIN album_catalogs saved ON saved.scope=m.scope AND saved.album_id=m.album_id
                WHERE m.scope=?),
               COALESCE(SUM(json_extract(a.payload, '$.assetCount')), 0),
               COUNT(c.album_id) = COUNT(CASE WHEN json_type(c.payload, '$.groupedCatalogs') = 'object' THEN 1 END)
        FROM albums a LEFT JOIN album_catalogs c ON c.scope=a.scope AND c.album_id=a.album_id
        WHERE a.scope=?
        """, [namespace, namespace]) {
            AlbumIndexSummary(albumCount: $0.int(0), indexedAlbumCount: $0.int(1), membershipCount: $0.int(2),
                              totalItemCount: $0.int(3), groupsPrepared: $0.bool(4))
        }
    }

    func saveAlbumList(_ albums: [AlbumSummary], scope: MediaAccountScope) throws {
        guard try canRead(scope) else { return }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarText("SELECT scope FROM scopes WHERE scope=?", [.text(scope.cacheNamespace)]) != nil else { return }
        try db.transaction {
            try db.execute("INSERT OR IGNORE INTO album_lists(scope) VALUES(?)", [.text(scope.cacheNamespace)])
            for (position, album) in albums.enumerated() {
                try db.execute("""
                INSERT INTO albums(scope,album_id,payload,position) VALUES(?,?,?,?)
                ON CONFLICT(scope,album_id) DO UPDATE SET payload=excluded.payload,position=excluded.position
                """, [.text(scope.cacheNamespace), .text(album.id), .text(Self.encode(album)), .int(position)])
            }
            let ids = Set(albums.map(\.id))
            let saved = try db.query("SELECT album_id FROM albums WHERE scope=?", [.text(scope.cacheNamespace)]) { $0.text(0) }
            for id in saved where !ids.contains(id) {
                try db.execute("DELETE FROM albums WHERE scope=? AND album_id=?", [.text(scope.cacheNamespace), .text(id)])
            }
            try pruneCanonicalAssets(scope: scope, database: db)
        }
    }

    func saveMediaExports(_ journal: MediaExportJournal, scope: MediaAccountScope) throws {
        guard try canRead(scope) else { throw CancellationError() }
        // Configuration creates the scope. A late export must not resurrect a
        // deleted account after a sign-out or Clear Local Data operation.
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM scopes WHERE scope=?", [.text(scope.cacheNamespace)]) == 1 else {
            throw CancellationError()
        }
        let json = try String(decoding: JSONEncoder().encode(journal), as: UTF8.self)
        try db.execute("INSERT INTO main.media_exports(scope,payload) VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET payload=excluded.payload", [.text(scope.cacheNamespace), .text(json)])
    }

    func saveDownloadBinding(_ binding: MediaDownloadBinding, scope: MediaAccountScope) throws {
        try binding.origin.validate()
        guard binding.origin.ownerID == UUID(uuidString: scope.userID), !binding.photosID.isEmpty,
              try canRead(scope) else { throw CancellationError() }
        let db = try preparedDatabase(scope: scope)
        try db.execute("CREATE TABLE IF NOT EXISTS media_download_bindings(scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,import_id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(scope,import_id))")
        let data = try JSONEncoder().encode(binding)
        try db.execute("INSERT INTO media_download_bindings(scope,import_id,payload) VALUES(?,?,?) ON CONFLICT(scope,import_id) DO UPDATE SET payload=excluded.payload",
                       [.text(scope.cacheNamespace), .text(binding.origin.importID.uuidString), .text(String(decoding: data, as: UTF8.self))])
    }

    func downloadBindings(scope: MediaAccountScope) throws -> [MediaDownloadBinding] {
        guard try canRead(scope) else { return [] }
        let db = try preparedDatabase(scope: scope)
        guard try db.scalarInt64("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='media_download_bindings'") == 1 else { return [] }
        return try db.query("SELECT payload FROM media_download_bindings WHERE scope=?", [.text(scope.cacheNamespace)]) {
            let value = try JSONDecoder().decode(MediaDownloadBinding.self, from: Data($0.text(0).utf8))
            try value.origin.validate()
            guard value.origin.ownerID == UUID(uuidString: scope.userID) else { throw LocalMediaMetadataError.invalidMetadata }
            return value
        }
    }

    func recordMediaReceipt(_ receipt: MediaPhotosReceipt, jobID: UUID, filename: String, byteCount: Int64 = 0, scope: MediaAccountScope, downloadBinding: MediaDownloadBinding? = nil) throws {
        guard try canRead(scope) else { throw CancellationError() }
        let db = try preparedDatabase(scope: scope)
        guard let json = try db.scalarText("SELECT payload FROM main.media_exports WHERE scope=?", [.text(scope.cacheNamespace)]) else { throw CancellationError() }
        var journal = try JSONDecoder().decode(MediaExportJournal.self, from: Data(json.utf8))
        guard let index = journal.jobs.firstIndex(where: { $0.id == jobID && $0.key == receipt.key }) else { throw CancellationError() }
        journal.receipts.removeAll { $0.key == receipt.key }
        journal.receipts.append(receipt)
        journal.jobs[index].stage = .completed
        journal.jobs[index].finishedAt = receipt.savedAt
        journal.jobs[index].exportedFilename = filename
        journal.jobs[index].error = nil
        if byteCount > 0 {
            journal.jobs[index].received = byteCount
            journal.jobs[index].expected = byteCount
        }
        try db.transaction {
            if let downloadBinding {
                guard downloadBinding.photosID == receipt.photosID, downloadBinding.origin.importID == jobID,
                      downloadBinding.origin.assetID == UUID(uuidString: receipt.assetID) else { throw LocalMediaMetadataError.invalidMetadata }
                try saveDownloadBinding(downloadBinding, scope: scope)
            }
            try saveMediaExports(journal, scope: scope)
        }
    }

    func beginGeneration(scope: MediaAccountScope) async throws -> Int64 {
        try beginGeneration(scope: scope, copiesAcceptedGeneration: true)
    }

    func beginReconciliation(scope: MediaAccountScope) async throws -> Int64 {
        try beginGeneration(scope: scope, copiesAcceptedGeneration: false)
    }

    private func beginGeneration(
        scope: MediaAccountScope,
        copiesAcceptedGeneration: Bool
    ) throws -> Int64 {
        let database = try preparedDatabase(scope: scope)
        let generation = try (database.scalarInt64(
            "SELECT COALESCE(MAX(generation), 0) + 1 FROM generations WHERE scope = ?",
            [.text(scope.cacheNamespace)]
        )) ?? 1
        try database.execute(
            "INSERT INTO generations(scope, generation, state, started_at) VALUES(?, ?, 'building', ?)",
            [.text(scope.cacheNamespace), .int64(generation), .double(Date().timeIntervalSince1970)]
        )
        if copiesAcceptedGeneration,
           let accepted = try database.scalarInt64(
               "SELECT accepted_generation FROM sync_state WHERE scope = ?",
               [.text(scope.cacheNamespace)]
           )
        {
            try database.transaction {
                try database.execute(
                    """
                    INSERT INTO assets(
                        scope, asset_id, owner_id, kind, live_photo_video_id,
                        captured_at, uploaded_at, updated_at, checksum, width, height,
                        aspect_ratio, duration_ms, is_favorite, visibility, is_trashed,
                        is_offline, bucket_key, day_key, week_key, month_key, year_key,
                        local_offset_hours, stack_id, stack_asset_count, projection_type, thumbhash,
                        generation, tombstone
                    )
                    SELECT scope, asset_id, owner_id, kind, live_photo_video_id,
                           captured_at, uploaded_at, updated_at, checksum, width, height,
                           aspect_ratio, duration_ms, is_favorite, visibility, is_trashed,
                           is_offline, bucket_key, day_key, week_key, month_key, year_key,
                           local_offset_hours, stack_id, stack_asset_count, projection_type, thumbhash,
                           ?, tombstone
                    FROM assets WHERE scope = ? AND generation = ?
                    """,
                    [.int64(generation), .text(scope.cacheNamespace), .int64(accepted)]
                )
                try database.execute(
                    """
                    INSERT INTO grouped_catalogs(
                        scope, generation, media_scope, level, group_key,
                        interval_start, interval_end, asset_count, owning_buckets,
                        cover_asset_ids, mosaic_seed
                    )
                    SELECT scope, ?, media_scope, level, group_key,
                           interval_start, interval_end, asset_count, owning_buckets,
                           cover_asset_ids, mosaic_seed
                    FROM grouped_catalogs WHERE scope = ? AND generation = ?
                    """,
                    [.int64(generation), .text(scope.cacheNamespace), .int64(accepted)]
                )
            }
        }
        return generation
    }

    func upsert(
        assets: [LibraryIndexAssetRecord],
        generation: Int64,
        scope: MediaAccountScope
    ) async throws {
        guard !assets.isEmpty else { return }
        let database = try preparedDatabase(scope: scope)
        try requireBuildingGeneration(generation, scope: scope, database: database)
        try database.transaction {
            for asset in assets {
                try database.execute(
                    """
                    INSERT INTO assets(
                        scope, asset_id, owner_id, kind, live_photo_video_id,
                        captured_at, uploaded_at, updated_at, checksum, width, height,
                        aspect_ratio, duration_ms, is_favorite, visibility, is_trashed,
                        is_offline, bucket_key, day_key, week_key, month_key, year_key,
                        local_offset_hours, stack_id, stack_asset_count, projection_type, thumbhash,
                        generation, tombstone
                    ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                    ON CONFLICT(scope, generation, asset_id) DO UPDATE SET
                        owner_id = excluded.owner_id,
                        kind = excluded.kind,
                        live_photo_video_id = excluded.live_photo_video_id,
                        captured_at = excluded.captured_at,
                        uploaded_at = excluded.uploaded_at,
                        updated_at = excluded.updated_at,
                        checksum = excluded.checksum,
                        width = excluded.width,
                        height = excluded.height,
                        aspect_ratio = excluded.aspect_ratio,
                        duration_ms = excluded.duration_ms,
                        is_favorite = excluded.is_favorite,
                        visibility = excluded.visibility,
                        is_trashed = excluded.is_trashed,
                        is_offline = excluded.is_offline,
                        bucket_key = excluded.bucket_key,
                        day_key = excluded.day_key,
                        week_key = excluded.week_key,
                        month_key = excluded.month_key,
                        year_key = excluded.year_key,
                        local_offset_hours = excluded.local_offset_hours,
                        stack_id = excluded.stack_id,
                        stack_asset_count = excluded.stack_asset_count,
                        projection_type = excluded.projection_type,
                        thumbhash = excluded.thumbhash,
                        tombstone = 0
                    """,
                    [
                        .text(scope.cacheNamespace), .text(asset.id), .text(asset.ownerID),
                        .text(asset.kind.rawValue), .optionalText(asset.livePhotoVideoID),
                        .date(asset.capturedAt), .date(asset.uploadedAt), .date(asset.updatedAt),
                        .optionalText(asset.checksum), .optionalInt(asset.width), .optionalInt(asset.height),
                        .double(asset.aspectRatio), .optionalInt(asset.durationMilliseconds),
                        .bool(asset.isFavorite), .text(asset.visibility), .bool(asset.isTrashed),
                        .bool(asset.isOffline), .text(asset.bucketKey), .text(asset.dayKey),
                        .text(asset.weekKey), .text(asset.monthKey), .text(asset.yearKey),
                        .double(asset.localOffsetHours), .optionalText(asset.stackID),
                        .optionalInt(asset.stackAssetCount), .optionalText(asset.projectionType),
                        .optionalText(asset.thumbhash),
                        .int64(generation),
                    ]
                )
            }
        }
    }

    func replace(
        groups: [LibraryIndexGroupRecord],
        generation: Int64,
        scope: MediaAccountScope
    ) async throws {
        let database = try preparedDatabase(scope: scope)
        try requireBuildingGeneration(generation, scope: scope, database: database)
        try database.transaction {
            try database.execute(
                "DELETE FROM grouped_catalogs WHERE scope = ? AND generation = ?",
                [.text(scope.cacheNamespace), .int64(generation)]
            )
            for group in groups {
                let buckets = try Self.encode(group.owningBucketKeys)
                let covers = try Self.encode(group.coverAssetIDs)
                try database.execute(
                    """
                    INSERT INTO grouped_catalogs(
                        scope, generation, media_scope, level, group_key,
                        interval_start, interval_end, asset_count, owning_buckets,
                        cover_asset_ids, mosaic_seed
                    ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(scope.cacheNamespace), .int64(generation),
                        .text(group.mediaScope.rawValue), .text(group.level), .text(group.key),
                        .date(group.intervalStart), .date(group.intervalEnd), .int(group.assetCount),
                        .text(buckets), .text(covers), .text(String(group.mosaicSeed)),
                    ]
                )
            }
        }
    }

    func removeAssets(
        in bucketKeys: Set<String>,
        generation: Int64,
        scope: MediaAccountScope
    ) async throws {
        guard !bucketKeys.isEmpty else { return }
        let database = try preparedDatabase(scope: scope)
        try requireBuildingGeneration(generation, scope: scope, database: database)
        try database.transaction {
            for bucketKey in bucketKeys {
                try database.execute(
                    "DELETE FROM assets WHERE scope = ? AND generation = ? AND bucket_key = ?",
                    [.text(scope.cacheNamespace), .int64(generation), .text(bucketKey)]
                )
            }
        }
    }

    func acceptGeneration(
        _ generation: Int64,
        watermark: Date?,
        historicalCursor: String?,
        expectedAssetCount: Int?,
        scope: MediaAccountScope
    ) async throws -> LibraryIndexGenerationCleanup {
        let database = try preparedDatabase(scope: scope)
        try requireBuildingGeneration(generation, scope: scope, database: database)
        let removedGenerations = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM generations WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(generation)]
        ) ?? 0)
        let removedAssetRows = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM assets WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(generation)]
        ) ?? 0)
        let removedGroupRows = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM grouped_catalogs WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(generation)]
        ) ?? 0)
        try database.transaction {
            for asset in try readAssets(scope: scope, generation: generation, database: database) {
                try saveCanonicalAsset(asset.timelineAssetSummary, scope: scope, database: database)
            }
            try database.execute(
                "UPDATE generations SET state = 'accepted', completed_at = ? WHERE scope = ? AND generation = ?",
                [.date(Date()), .text(scope.cacheNamespace), .int64(generation)]
            )
            try database.execute(
                "UPDATE generations SET state = 'superseded' WHERE scope = ? AND generation <> ? AND state = 'accepted'",
                [.text(scope.cacheNamespace), .int64(generation)]
            )
            try database.execute(
                """
                INSERT INTO sync_state(
                    scope, accepted_generation, last_watermark, historical_cursor,
                    is_paused, expected_asset_count, last_error
                ) VALUES(?, ?, ?, ?, 0, ?, NULL)
                ON CONFLICT(scope) DO UPDATE SET
                    accepted_generation = excluded.accepted_generation,
                    last_watermark = excluded.last_watermark,
                    historical_cursor = excluded.historical_cursor,
                    expected_asset_count = excluded.expected_asset_count,
                    last_error = NULL
                """,
                [
                    .text(scope.cacheNamespace), .int64(generation), .optionalDate(watermark),
                    .optionalText(historicalCursor), .optionalInt(expectedAssetCount),
                ]
            )
            try database.execute(
                "DELETE FROM assets WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(generation)]
            )
            try database.execute(
                "DELETE FROM grouped_catalogs WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(generation)]
            )
            try database.execute(
                "DELETE FROM generations WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(generation)]
            )
            try pruneCanonicalAssets(scope: scope, database: database)
        }
        return .init(
            generation: generation,
            removedGenerations: removedGenerations,
            removedAssetRows: removedAssetRows,
            removedGroupRows: removedGroupRows
        )
    }

    func finishMaintenance(
        scope: MediaAccountScope,
        compact: Bool
    ) async throws -> LibraryIndexMaintenanceReport {
        let database = try preparedDatabase(scope: scope)
        let before = metadataFileBytes()
        guard let accepted = try database.scalarInt64(
            "SELECT accepted_generation FROM sync_state WHERE scope = ?",
            [.text(scope.cacheNamespace)]
        ) else {
            try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            return .init(
                removedGenerations: 0,
                removedAssetRows: 0,
                removedGroupRows: 0,
                metadataBytesBefore: before,
                metadataBytesAfter: metadataFileBytes(),
                didCompact: false
            )
        }
        let removedGenerations = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM generations WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(accepted)]
        ) ?? 0)
        let removedAssetRows = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM assets WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(accepted)]
        ) ?? 0)
        let removedGroupRows = try Int(database.scalarInt64(
            "SELECT COUNT(*) FROM grouped_catalogs WHERE scope = ? AND generation <> ?",
            [.text(scope.cacheNamespace), .int64(accepted)]
        ) ?? 0)
        try database.transaction {
            try database.execute(
                "DELETE FROM assets WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(accepted)]
            )
            try database.execute(
                "DELETE FROM grouped_catalogs WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(accepted)]
            )
            try database.execute(
                "DELETE FROM generations WHERE scope = ? AND generation <> ?",
                [.text(scope.cacheNamespace), .int64(accepted)]
            )
        }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        if compact {
            try database.execute("VACUUM")
            try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        return .init(
            removedGenerations: removedGenerations,
            removedAssetRows: removedAssetRows,
            removedGroupRows: removedGroupRows,
            metadataBytesBefore: before,
            metadataBytesAfter: metadataFileBytes(),
            didCompact: compact
        )
    }

    func finishMaintenanceIfNeeded(
        scope: MediaAccountScope
    ) async throws -> LibraryIndexMaintenanceReport? {
        let database = try preparedDatabase(scope: scope)
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        guard let accepted = try database.scalarInt64(
            "SELECT accepted_generation FROM sync_state WHERE scope = ?",
            [.text(scope.cacheNamespace)]
        ) else { return nil }
        let hasAbandonedGeneration = try database.scalarInt64(
            "SELECT EXISTS(SELECT 1 FROM generations WHERE scope = ? AND generation <> ? LIMIT 1)",
            [.text(scope.cacheNamespace), .int64(accepted)]
        ) == 1
        let pageSize = try database.scalarInt64("PRAGMA page_size") ?? 0
        let pageCount = try database.scalarInt64("PRAGMA page_count") ?? 0
        let freePageCount = try database.scalarInt64("PRAGMA freelist_count") ?? 0
        let reclaimableBytes = pageSize * freePageCount
        let hasMaterialAmplification = reclaimableBytes >= 4_000_000
            && freePageCount * 5 >= pageCount
        guard hasAbandonedGeneration || hasMaterialAmplification else { return nil }
        return try await finishMaintenance(scope: scope, compact: true)
    }

    func snapshot(scope: MediaAccountScope) async throws -> LibraryIndexSnapshot? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        guard let generation = try database.scalarInt64(
            "SELECT accepted_generation FROM sync_state WHERE scope = ?",
            [.text(scope.cacheNamespace)]
        ) else { return nil }
        return try LibraryIndexSnapshot(
            generation: generation,
            assets: readAssets(scope: scope, generation: generation, database: database),
            groups: readGroups(scope: scope, generation: generation, database: database),
            derivatives: readDerivatives(scope: scope, database: database),
            syncState: readSyncState(scope: scope, database: database)
        )
    }

    func openingTimelineWindow(scope: MediaAccountScope, limit: Int,
                               mediaScope: LibraryIndexMediaScope = .photos) throws -> TimelineIndexOpeningWindow?
    {
        guard limit > 0, try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        let namespace = SQLiteValue.text(scope.cacheNamespace)
        guard let generation = try database.scalarInt64(
            "SELECT accepted_generation FROM sync_state WHERE scope = ?", [namespace]
        ) else { return nil }
        let assets = try readAssets(scope: scope, generation: generation, database: database,
                                    openingLimit: min(limit, 240), videosOnly: mediaScope == .videos)
        guard !assets.isEmpty else { return nil }
        let thumbnails = try readOpeningThumbnails(assetIDs: assets.map(\.id), scope: scope, database: database)
        return TimelineIndexOpeningWindow(generation: generation, assets: assets, thumbnails: thumbnails)
    }

    private func readOpeningThumbnails(assetIDs: [String], scope: MediaAccountScope, database: SQLiteConnection) throws -> [LibraryIndexDerivativeRecord] {
        let placeholders = Array(repeating: "?", count: assetIDs.count).joined(separator: ",")
        return try database.query(
            """
            SELECT asset_id, derivative, pixel_width, pixel_height, source_revision,
                   relative_file_key, byte_count, digest, is_verified, last_accessed_at, completed_at
            FROM cache.derivatives
            WHERE scope = ? AND derivative = 'thumbnail' AND is_verified = 1
              AND pixel_width = 0 AND pixel_height = 0
              AND asset_id IN (\(placeholders))
            """,
            [.text(scope.cacheNamespace)] + assetIDs.map { .text($0) },
            map: Self.derivativeRecord
        )
    }

    func derivativeRecords(scope: MediaAccountScope) async throws -> [LibraryIndexDerivativeRecord] {
        guard try canRead(scope) else { return [] }
        return try readDerivatives(scope: scope, database: preparedDatabase(scope: scope))
    }

    func setPaused(_ paused: Bool, scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            """
            INSERT INTO sync_state(scope, is_paused) VALUES(?, ?)
            ON CONFLICT(scope) DO UPDATE SET is_paused = excluded.is_paused
            """,
            [.text(scope.cacheNamespace), .bool(paused)]
        )
    }

    func syncState(scope: MediaAccountScope) async throws -> LibraryIndexSyncState {
        try readSyncState(scope: scope, database: preparedDatabase(scope: scope))
    }

    func setLastError(_ message: String?, scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            """
            INSERT INTO sync_state(scope, last_error) VALUES(?, ?)
            ON CONFLICT(scope) DO UPDATE SET last_error = excluded.last_error
            """,
            [.text(scope.cacheNamespace), .optionalText(message)]
        )
    }

    func setLastIndexSyncAt(_ date: Date?, scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            """
            INSERT INTO sync_state(scope, last_index_sync_at) VALUES(?, ?)
            ON CONFLICT(scope) DO UPDATE SET last_index_sync_at = excluded.last_index_sync_at
            """,
            [.text(scope.cacheNamespace), .optionalDate(date)]
        )
        if date != nil {
            do { try refreshStorageStatistics(features: ["timeline", "assets"], scope: scope, database: database) }
            catch { Self.logger.error("Catalog storage statistics update failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    func setLastCacheSyncAt(_ date: Date?, scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            """
            INSERT INTO cache.cache_state(scope, last_cache_sync_at) VALUES(?, ?)
            ON CONFLICT(scope) DO UPDATE SET last_cache_sync_at = excluded.last_cache_sync_at
            """,
            [.text(scope.cacheNamespace), .optionalDate(date)]
        )
    }

    func upsert(derivatives: [LibraryIndexDerivativeRecord], scope: MediaAccountScope) async throws {
        guard !derivatives.isEmpty else { return }
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            for derivative in derivatives {
                try upsert(derivative: derivative, scope: scope, database: database)
            }
        }
    }

    func clearDerivatives(scope: MediaAccountScope, kinds: Set<MediaDerivative>) async throws {
        guard !kinds.isEmpty else { return }
        let database = try preparedDatabase(scope: scope)
        let placeholders = Array(repeating: "?", count: kinds.count).joined(separator: ",")
        try database.execute(
            "DELETE FROM cache.derivatives WHERE scope = ? AND derivative IN (\(placeholders))",
            [.text(scope.cacheNamespace)] + kinds.sorted { $0.rawValue < $1.rawValue }.map { .text($0.rawValue) }
        )
    }

    func cachedAssetDetail(id: String, scope: MediaAccountScope) async throws -> AssetDetail? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        return try database.queryOne(
            """
            SELECT details.asset_id, details.captured_at, details.original_file_name,
                   mime.value, details.width, details.height, details.description,
                   camera_make.value, camera_model.value, lens.value,
                   details.file_size_bytes, details.iso, details.focal_length,
                   details.aperture, exposure.value, details.latitude, details.longitude,
                   city.value, state.value, country.value
            FROM cache.asset_details AS details
            LEFT JOIN cache.asset_detail_strings AS mime ON mime.id = details.mime_type_id
            LEFT JOIN cache.asset_detail_strings AS camera_make ON camera_make.id = details.camera_make_id
            LEFT JOIN cache.asset_detail_strings AS camera_model ON camera_model.id = details.camera_model_id
            LEFT JOIN cache.asset_detail_strings AS lens ON lens.id = details.lens_model_id
            LEFT JOIN cache.asset_detail_strings AS exposure ON exposure.id = details.exposure_time_id
            LEFT JOIN cache.asset_detail_strings AS city ON city.id = details.city_id
            LEFT JOIN cache.asset_detail_strings AS state ON state.id = details.state_id
            LEFT JOIN cache.asset_detail_strings AS country ON country.id = details.country_id
            WHERE details.scope = ? AND details.asset_id = ?
            """,
            [.text(scope.cacheNamespace), .text(id)]
        ) { row in
            AssetDetail(
                id: row.text(0), capturedAt: row.date(1), originalFileName: row.text(2),
                originalMimeType: row.optionalText(3), width: row.optionalInt(4),
                height: row.optionalInt(5), description: row.optionalText(6),
                cameraMake: row.optionalText(7), cameraModel: row.optionalText(8),
                lensModel: row.optionalText(9), fileSizeBytes: row.optionalInt(10),
                iso: row.optionalInt(11), focalLength: row.optionalDouble(12),
                aperture: row.optionalDouble(13), exposureTime: row.optionalText(14),
                latitude: row.optionalDouble(15), longitude: row.optionalDouble(16),
                city: row.optionalText(17), state: row.optionalText(18),
                country: row.optionalText(19)
            )
        }
    }

    func libraryCameraMetadata(assetIDs: [String], scope: MediaAccountScope) throws -> [String: Bool] {
        guard !assetIDs.isEmpty, try canRead(scope) else { return [:] }
        let database = try preparedDatabase(scope: scope)
        var result: [String: Bool] = [:]
        for start in stride(from: 0, to: assetIDs.count, by: 400) {
            try Task.checkCancellation()
            let ids = assetIDs[start ..< min(start + 400, assetIDs.count)]
            let parameters = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try database.query("""
            SELECT d.asset_id, make.value, model.value
            FROM cache.asset_details d
            LEFT JOIN cache.asset_detail_strings make ON make.id = d.camera_make_id AND make.scope = d.scope
            LEFT JOIN cache.asset_detail_strings model ON model.id = d.camera_model_id AND model.scope = d.scope
            WHERE d.scope = ? AND d.asset_id IN (\(parameters))
            """, [.text(scope.cacheNamespace)] + ids.map(SQLiteValue.text)) { row in
                let hasCamera = AssetDetail.hasCameraMetadata(make: row.optionalText(1), model: row.optionalText(2))
                return (row.text(0), hasCamera)
            }
            for (id, hasCamera) in rows {
                result[id] = hasCamera
            }
        }
        return result
    }

    func libraryPlacesCoverCoordinates(scope: MediaAccountScope) throws -> [PlaceCoordinate] {
        guard try canRead(scope) else { return [] }
        let database = try preparedDatabase(scope: scope)
        let rows = try database.query("""
        SELECT d.latitude, d.longitude
        FROM assets a
        JOIN sync_state s ON s.scope = a.scope AND s.accepted_generation = a.generation
        JOIN cache.asset_details d ON d.scope = a.scope AND d.asset_id = a.asset_id
        WHERE a.scope = ? AND a.owner_id = ? AND a.tombstone = 0 AND a.is_trashed = 0
          AND a.visibility = 'timeline' AND a.kind IN ('image', 'video')
          AND d.latitude BETWEEN -85 AND 85 AND d.longitude BETWEEN -180 AND 180
        ORDER BY a.asset_id
        """, [.text(scope.cacheNamespace), .text(scope.userID)]) { row in
            PlaceCoordinate(latitude: row.double(0), longitude: row.double(1))
        }
        try Task.checkCancellation()
        return rows.compactMap(\.self)
    }

    func libraryPlacesMapCoordinates(scope: MediaAccountScope) throws -> [TimelinePlace?: [PlaceCoordinate]] {
        guard try canRead(scope) else { return [:] }
        let database = try preparedDatabase(scope: scope)
        let rows = try database.query("""
        SELECT city.value, country.value, d.latitude, d.longitude
        FROM assets a
        JOIN sync_state s ON s.scope = a.scope AND s.accepted_generation = a.generation
        JOIN cache.asset_details d ON d.scope = a.scope AND d.asset_id = a.asset_id
        LEFT JOIN cache.asset_detail_strings city ON city.scope = d.scope AND city.id = d.city_id
        LEFT JOIN cache.asset_detail_strings country ON country.scope = d.scope AND country.id = d.country_id
        WHERE a.scope = ? AND a.owner_id = ? AND a.tombstone = 0 AND a.is_trashed = 0
          AND a.visibility = 'timeline' AND a.kind IN ('image', 'video')
          AND d.latitude BETWEEN -85 AND 85 AND d.longitude BETWEEN -180 AND 180
        """, [.text(scope.cacheNamespace), .text(scope.userID)]) { row in
            (TimelinePlace(city: row.optionalText(0), country: row.optionalText(1)),
             PlaceCoordinate(latitude: row.double(2), longitude: row.double(3)))
        }
        try Task.checkCancellation()
        return Dictionary(grouping: rows, by: \.0).mapValues { $0.compactMap(\.1) }
    }

    func libraryLocalPlaceLabelAssets(_ place: TimelinePlace, scope: MediaAccountScope) throws -> [String] {
        guard try canRead(scope) else { return [] }
        let database = try preparedDatabase(scope: scope)
        return try database.query("""
        SELECT a.asset_id
        FROM assets a
        JOIN sync_state s ON s.scope = a.scope AND s.accepted_generation = a.generation
        JOIN cache.asset_details d ON d.scope = a.scope AND d.asset_id = a.asset_id
        LEFT JOIN cache.asset_detail_strings city ON city.scope = d.scope AND city.id = d.city_id
        LEFT JOIN cache.asset_detail_strings country ON country.scope = d.scope AND country.id = d.country_id
        JOIN cache.asset_places ap ON ap.scope = a.scope AND ap.asset_id = a.asset_id AND ap.desired = 1
        JOIN cache.place_lookups p ON p.scope = ap.scope AND p.lookup_id = ap.lookup_id
        WHERE a.scope = ? AND a.owner_id = ? AND a.tombstone = 0 AND a.is_trashed = 0
          AND a.visibility = 'timeline' AND a.kind IN ('image', 'video')
          AND NULLIF(TRIM(city.value), '') IS ? AND NULLIF(TRIM(country.value), '') IS ?
          AND json_extract(p.location_json, '$.language') = ?
        ORDER BY a.captured_at DESC, a.asset_id DESC LIMIT 6
        """, [.text(scope.cacheNamespace), .text(scope.userID), .optionalText(place.city), .optionalText(place.country),
              .text(PlaceLanguage.local.rawValue)]) { $0.text(0) }
    }

    func cachedAssetDetailIDs(scope: MediaAccountScope) async throws -> Set<String> {
        guard try canRead(scope) else { return [] }
        let database = try preparedDatabase(scope: scope)
        return try Set(database.query(
            "SELECT asset_id FROM cache.asset_details WHERE scope = ?",
            [.text(scope.cacheNamespace)]
        ) { row in
            row.text(0)
        })
    }

    func upsert(assetDetail detail: AssetDetail, scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            let mimeTypeID = try intern(
                detail.originalMimeType, kind: "mime", scope: scope, database: database
            )
            let cameraMakeID = try intern(
                detail.cameraMake, kind: "camera-make", scope: scope, database: database
            )
            let cameraModelID = try intern(
                detail.cameraModel, kind: "camera-model", scope: scope, database: database
            )
            let lensModelID = try intern(
                detail.lensModel, kind: "lens-model", scope: scope, database: database
            )
            let exposureTimeID = try intern(
                detail.exposureTime, kind: "exposure-time", scope: scope, database: database
            )
            let cityID = try intern(detail.city, kind: "city", scope: scope, database: database)
            let stateID = try intern(detail.state, kind: "state", scope: scope, database: database)
            let countryID = try intern(
                detail.country, kind: "country", scope: scope, database: database
            )
            try database.execute(
                """
                INSERT INTO cache.asset_details(
                    scope, asset_id, captured_at, original_file_name, mime_type_id,
                    width, height, description, camera_make_id, camera_model_id,
                    lens_model_id, file_size_bytes, iso, focal_length, aperture,
                    exposure_time_id, latitude, longitude, city_id, state_id, country_id,
                    cached_at
                ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(scope, asset_id) DO UPDATE SET
                    captured_at = excluded.captured_at,
                    original_file_name = excluded.original_file_name,
                    mime_type_id = excluded.mime_type_id,
                    width = excluded.width,
                    height = excluded.height,
                    description = excluded.description,
                    camera_make_id = excluded.camera_make_id,
                    camera_model_id = excluded.camera_model_id,
                    lens_model_id = excluded.lens_model_id,
                    file_size_bytes = excluded.file_size_bytes,
                    iso = excluded.iso,
                    focal_length = excluded.focal_length,
                    aperture = excluded.aperture,
                    exposure_time_id = excluded.exposure_time_id,
                    latitude = excluded.latitude,
                    longitude = excluded.longitude,
                    city_id = excluded.city_id,
                    state_id = excluded.state_id,
                    country_id = excluded.country_id,
                    cached_at = excluded.cached_at
                """,
                [
                    .text(scope.cacheNamespace), .text(detail.id), .date(detail.capturedAt),
                    .text(detail.originalFileName), .optionalInt64(mimeTypeID),
                    .optionalInt(detail.width), .optionalInt(detail.height),
                    .optionalText(detail.description), .optionalInt64(cameraMakeID),
                    .optionalInt64(cameraModelID), .optionalInt64(lensModelID),
                    .optionalInt(detail.fileSizeBytes), .optionalInt(detail.iso),
                    .optionalDouble(detail.focalLength), .optionalDouble(detail.aperture),
                    .optionalInt64(exposureTimeID), .optionalDouble(detail.latitude),
                    .optionalDouble(detail.longitude), .optionalInt64(cityID),
                    .optionalInt64(stateID), .optionalInt64(countryID), .date(Date()),
                ]
            )
            try reconcilePlaceAsset(detail.id, coordinate: PlaceCoordinate(latitude: detail.latitude, longitude: detail.longitude), scope: scope, database: database)
            try pruneUnusedDetailStrings(scope: scope, database: database)
        }
    }

    func clearAssetDetails(scope: MediaAccountScope) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            try database.execute(
                "DELETE FROM cache.asset_details WHERE scope = ?",
                [.text(scope.cacheNamespace)]
            )
            try pruneUnusedPlaces(scope: scope, database: database)
            try pruneUnusedDetailStrings(scope: scope, database: database)
        }
    }

    func replace(
        derivatives: [LibraryIndexDerivativeRecord],
        kind: MediaDerivative,
        scope: MediaAccountScope
    ) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            try database.execute(
                "DELETE FROM cache.derivatives WHERE scope = ? AND derivative = ?",
                [.text(scope.cacheNamespace), .text(kind.rawValue)]
            )
            for derivative in derivatives {
                try upsert(derivative: derivative, scope: scope, database: database)
            }
        }
    }

    /// Place enrichment shares metadata ownership and never stores Immich credentials.
    func configurePlaces(scope: MediaAccountScope, preferences: MapsPlacesPreferences, sessionID: String) async throws {
        let database = try preparedDatabase(scope: scope)
        let encoded = try Self.encode(preferences)
        try database.transaction {
            let prior = try database.scalarText("SELECT preferences FROM cache.place_accounts WHERE scope = ?", [.text(scope.cacheNamespace)])
            let priorPreferences = try prior.map { try Self.decode(MapsPlacesPreferences.self, from: $0) }
            let priorSession = try database.scalarText("SELECT session_id FROM cache.place_accounts WHERE scope = ?", [.text(scope.cacheNamespace)])
            let priorVersion = try database.scalarInt64("SELECT selection_version FROM cache.place_accounts WHERE scope = ?", [.text(scope.cacheNamespace)])
            try database.execute("""
            INSERT INTO cache.place_accounts(scope, preferences, session_id, selection_version) VALUES(?, ?, ?, ?)
            ON CONFLICT(scope) DO UPDATE SET preferences=excluded.preferences, session_id=excluded.session_id, selection_version=excluded.selection_version
            """, [.text(scope.cacheNamespace), .text(encoded), .text(sessionID), .int(PlaceCacheKey.selectionVersion)])
            if priorSession != sessionID {
                try database.execute("UPDATE cache.place_lookups SET work_state='pending', attempts=MAX(0,attempts-1), lease=NULL WHERE scope=? AND work_state='running'", [.text(scope.cacheNamespace)])
            }
            if priorPreferences != preferences || priorVersion != Int64(PlaceCacheKey.selectionVersion) {
                let preserveWork = priorPreferences != nil && priorPreferences?.endpoint != preferences.endpoint
                    && priorVersion == Int64(PlaceCacheKey.selectionVersion)
                let assets = try database.query("SELECT asset_id, latitude, longitude FROM cache.asset_details WHERE scope=?", [.text(scope.cacheNamespace)]) {
                    ($0.text(0), PlaceCoordinate(latitude: $0.optionalDouble(1), longitude: $0.optionalDouble(2)))
                }
                for (id, coordinate) in assets {
                    try reconcilePlaceAsset(id, coordinate: coordinate, scope: scope, database: database, preserveWork: preserveWork)
                }
            }
            try pruneUnusedPlaces(scope: scope, database: database)
        }
    }

    func deactivatePlaces(scope: MediaAccountScope, sessionID: String) async throws {
        guard try canRead(scope) else { return }
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            guard try database.scalarText("SELECT session_id FROM cache.place_accounts WHERE scope=?", [.text(scope.cacheNamespace)]) == sessionID else { return }
            try database.execute("UPDATE cache.place_accounts SET session_id=NULL WHERE scope=?", [.text(scope.cacheNamespace)])
            try database.execute("UPDATE cache.place_lookups SET work_state='pending', attempts=MAX(0,attempts-1), lease=NULL WHERE scope=? AND work_state='running'", [.text(scope.cacheNamespace)])
        }
    }

    func cachedAssetMetadata(id: String, scope: MediaAccountScope) async throws -> AssetDetail? {
        guard var detail = try await cachedAssetDetail(id: id, scope: scope) else { return nil }
        let desired = try await desiredPlace(assetID: id, scope: scope)
        if let desired, desired.isFresh(at: .now) {
            detail.cachedPlace = desired.location
        } else if let coordinate = PlaceCoordinate(latitude: detail.latitude, longitude: detail.longitude) {
            let database = try preparedDatabase(scope: scope)
            detail.cachedPlace = try database.queryOne("""
            SELECT p.location_json FROM cache.place_lookups p
            JOIN cache.asset_places a ON a.scope=p.scope AND a.lookup_id=p.lookup_id
            WHERE a.scope=? AND a.asset_id=? AND p.latitude=? AND p.longitude=? AND p.location_json IS NOT NULL
            ORDER BY p.fetched_at DESC LIMIT 1
            """, [.text(scope.cacheNamespace), .text(id), .double(coordinate.latitude), .double(coordinate.longitude)]) {
                try Self.decode(PlaceLocation.self, from: $0.text(0))
            }
        }
        return detail
    }

    func desiredPlace(assetID: String, scope: MediaAccountScope) async throws -> CachedPlaceLookup? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        return try database.queryOne("""
        SELECT \(Self.placeColumns) FROM cache.place_lookups p
        JOIN cache.asset_places a ON a.scope=p.scope AND a.lookup_id=p.lookup_id
        WHERE a.scope=? AND a.asset_id=? AND a.desired=1
        """, [.text(scope.cacheNamespace), .text(assetID)], map: Self.readPlace)
    }

    func cachedPlace(_ key: PlaceCacheKey, scope: MediaAccountScope) async throws -> CachedPlaceLookup? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        return try database.queryOne("SELECT \(Self.placeColumns) FROM cache.place_lookups p WHERE scope=? AND lookup_id=?",
                                     [.text(scope.cacheNamespace), .text(key.id)], map: Self.readPlace)
    }

    func beginPlace(_ key: PlaceCacheKey, scope: MediaAccountScope, sessionID: String, automatic: Bool, now: Date) async throws -> String? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        var lease: String?
        try database.transaction {
            guard try placeIsOwned(key, scope: scope, sessionID: sessionID, database: database),
                  let record = try database.queryOne("SELECT \(Self.placeColumns) FROM cache.place_lookups p WHERE scope=? AND lookup_id=?",
                                                     [.text(scope.cacheNamespace), .text(key.id)], map: Self.readPlace),
                  !record.isFresh(at: now), record.work != .running,
                  !automatic || (!PlaceCacheKey.isPublicService(key.endpoint) && record.work != .onDemand),
                  (!automatic && record.work == .onDemand) || (record.retryAfter.map { $0 <= now } ?? true),
                  (!automatic && record.work == .onDemand) || record.attempts < 5 else { return }
            let token = UUID().uuidString
            try database.execute("""
            UPDATE cache.place_lookups SET work_state='running', attempts=attempts+1, lease=?
            WHERE scope=? AND lookup_id=?
            """, [.text(token), .text(scope.cacheNamespace), .text(key.id)])
            lease = token
        }
        return lease
    }

    func finishPlace(_ key: PlaceCacheKey, scope: MediaAccountScope, sessionID: String, lease: String,
                     location: PlaceLocation?, error: String?, onDemandOnly: Bool,
                     retryDelay: TimeInterval?, now: Date) async throws -> Bool
    {
        guard try canRead(scope) else { return false }
        let database = try preparedDatabase(scope: scope)
        var accepted = false
        try database.transaction {
            guard try database.scalarText("SELECT lease FROM cache.place_lookups WHERE scope=? AND lookup_id=?",
                                          [.text(scope.cacheNamespace), .text(key.id)]) == lease else { return }
            guard try placeIsOwned(key, scope: scope, sessionID: sessionID, database: database) else {
                try database.execute("UPDATE cache.place_lookups SET work_state='pending', attempts=MAX(0,attempts-1), lease=NULL WHERE scope=? AND lookup_id=? AND lease=?",
                                     [.text(scope.cacheNamespace), .text(key.id), .text(lease)])
                return
            }
            let attempts = try database.scalarInt64("SELECT attempts FROM cache.place_lookups WHERE scope=? AND lookup_id=?",
                                                    [.text(scope.cacheNamespace), .text(key.id)]) ?? 1
            if let error {
                let delay = max(retryDelay ?? 0, min(86400, 60 * pow(2, Double(attempts - 1))))
                if let location {
                    try database.execute("""
                    UPDATE cache.place_lookups SET location_json=?, outcome='found', fetched_at=?, expires_at=NULL
                    WHERE scope=? AND lookup_id=?
                    """, [.text(Self.encode(location)), .date(now), .text(scope.cacheNamespace), .text(key.id)])
                }
                try database.execute("""
                UPDATE cache.place_lookups SET work_state=?, retry_after=?, last_error=?, lease=NULL
                WHERE scope=? AND lookup_id=?
                """, [.text(onDemandOnly ? "onDemand" : "failed"), .date(now.addingTimeInterval(delay)), .text(error),
                      .text(scope.cacheNamespace), .text(key.id)])
            } else {
                try database.execute("""
                UPDATE cache.place_lookups SET location_json=?, outcome=?, work_state='idle',
                fetched_at=?, expires_at=?, retry_after=NULL, last_error=NULL, attempts=0, lease=NULL
                WHERE scope=? AND lookup_id=?
                """, [.optionalText(location.map { try Self.encode($0) }), .text(location == nil ? "noResult" : "found"),
                      .date(now), .optionalDate(location == nil ? now.addingTimeInterval(86400) : nil),
                      .text(scope.cacheNamespace), .text(key.id)])
                // Country discovery may select a Local variant for all sharing assets.
                let ids = try database.query("SELECT asset_id FROM cache.asset_places WHERE scope=? AND lookup_id=? AND desired=1",
                                             [.text(scope.cacheNamespace), .text(key.id)]) { $0.text(0) }
                for id in ids {
                    try reconcilePlaceAsset(id, coordinate: key.coordinate, scope: scope, database: database)
                }
            }
            accepted = true
        }
        return accepted
    }

    func cancelPlace(_ key: PlaceCacheKey, scope: MediaAccountScope, lease: String) async throws {
        guard try canRead(scope) else { return }
        let database = try preparedDatabase(scope: scope)
        try database.execute("UPDATE cache.place_lookups SET work_state='pending', attempts=MAX(0,attempts-1), lease=NULL WHERE scope=? AND lookup_id=? AND lease=?",
                             [.text(scope.cacheNamespace), .text(key.id), .text(lease)])
    }

    func rebuildPlaces(scope: MediaAccountScope, sessionID: String) async throws {
        let database = try preparedDatabase(scope: scope)
        try database.transaction {
            guard try database.scalarText("SELECT session_id FROM cache.place_accounts WHERE scope=?", [.text(scope.cacheNamespace)]) == sessionID else { return }
            let records = try database.query("""
            SELECT \(Self.placeColumns) FROM cache.place_lookups p WHERE scope=? AND work_state!='running'
            AND EXISTS(SELECT 1 FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1)
            """, [.text(scope.cacheNamespace)], map: Self.readPlace)
            for record in records where !PlaceCacheKey.isPublicService(record.key.endpoint) {
                // Keep the last usable address while refreshing; active requests already fetch fresh data.
                try database.execute("""
                UPDATE cache.place_lookups SET work_state='pending', attempts=0, retry_after=NULL, last_error=NULL, lease=NULL,
                    outcome=CASE WHEN location_json IS NULL THEN 'unresolved' ELSE outcome END
                WHERE scope=? AND lookup_id=?
                """, [.text(scope.cacheNamespace), .text(record.key.id)])
            }
        }
    }

    func pendingPlaces(scope: MediaAccountScope, retryFailed: Bool, now: Date) async throws -> [CachedPlaceLookup] {
        let database = try preparedDatabase(scope: scope)
        if retryFailed {
            try database.execute("""
                                 UPDATE cache.place_lookups SET attempts=0, retry_after=NULL WHERE scope=? AND work_state='failed'
                                 AND EXISTS(SELECT 1 FROM cache.asset_places a WHERE a.scope=cache.place_lookups.scope AND a.lookup_id=cache.place_lookups.lookup_id AND a.desired=1)
                                 """,
                                 [.text(scope.cacheNamespace)])
        }
        let records = try database.query("""
        SELECT \(Self.placeColumns) FROM cache.place_lookups p WHERE scope=?
        AND EXISTS(SELECT 1 FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1)
        AND (outcome='unresolved' OR work_state='failed'
             OR (outcome='noResult' AND (expires_at IS NULL OR expires_at <= ?))
             OR (outcome='found' AND work_state!='idle'))
        AND work_state NOT IN ('running','onDemand') AND attempts < 5
        AND (retry_after IS NULL OR retry_after <= ?)
        ORDER BY fetched_at ASC LIMIT 128
        """, [.text(scope.cacheNamespace), .date(now), .date(now)], map: Self.readPlace)
        return records.filter { !PlaceCacheKey.isPublicService($0.key.endpoint) }
    }

    func placeProgress(scope: MediaAccountScope, now: Date) async throws -> PlaceCacheProgress {
        let database = try preparedDatabase(scope: scope)
        let records = try database.query("""
        SELECT p.outcome, p.work_state, p.expires_at, p.endpoint, p.key_json, p.attempts, p.retry_after, p.last_error,
               (SELECT COUNT(*) FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1),
               (SELECT GROUP_CONCAT(a.asset_id) FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1)
        FROM cache.place_lookups p WHERE scope=?
        AND EXISTS(SELECT 1 FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1)
        """, [.text(scope.cacheNamespace)]) { row in
            (row.text(0), row.text(1), row.optionalDate(2), row.text(3), row.text(4), row.int(5), row.optionalDate(6), row.optionalText(7), row.int(8), row.text(9))
        }
        var progress = PlaceCacheProgress()
        for (outcome, work, expiry, endpoint, keyJSON, attempts, retry, error, count, ids) in records {
            progress.eligible += count
            if work == "idle", outcome == "found" || (outcome == "noResult" && expiry.map { $0 > now } == true) {
                progress.resolved += count
            } else if work == "failed" {
                progress.failed += count
                let key = try Self.decode(PlaceCacheKey.self, from: keyJSON)
                progress.diagnostics.append("Stage: Photon places\nAssets: \(ids)\nEndpoint: \(endpoint)\nLanguage: \(key.language.rawValue)\nAttempts: \(attempts)\nRetry after: \(retry?.ISO8601Format() ?? "manual retry")\nFailure: \(error ?? "unknown")")
            } else if work == "onDemand" {
                progress.demandOnly += count
            } else {
                progress.pending += count
            }
        }
        return progress
    }

    func nextPlaceRetry(scope: MediaAccountScope) async throws -> Date? {
        let database = try preparedDatabase(scope: scope)
        return try database.queryOne("""
        SELECT MIN(retry_after) FROM cache.place_lookups p WHERE scope=? AND work_state='failed' AND attempts<5
        AND EXISTS(SELECT 1 FROM cache.asset_places a WHERE a.scope=p.scope AND a.lookup_id=p.lookup_id AND a.desired=1)
        """, [.text(scope.cacheNamespace)]) { $0.optionalDate(0) } ?? nil
    }

    private static let placeColumns = "p.key_json, p.location_json, p.outcome, p.work_state, p.fetched_at, p.expires_at, p.attempts, p.retry_after, p.last_error"

    private static func readPlace(_ row: SQLiteRow) throws -> CachedPlaceLookup {
        try .init(key: decode(PlaceCacheKey.self, from: row.text(0)),
                  location: row.optionalText(1).map { try decode(PlaceLocation.self, from: $0) },
                  outcome: CachedPlaceLookup.Outcome(rawValue: row.text(2)) ?? .unresolved,
                  work: CachedPlaceLookup.WorkState(rawValue: row.text(3)) ?? .pending,
                  fetchedAt: row.optionalDate(4), expiresAt: row.optionalDate(5),
                  attempts: row.int(6), retryAfter: row.optionalDate(7), error: row.optionalText(8))
    }

    private func placeIsOwned(_ key: PlaceCacheKey, scope: MediaAccountScope, sessionID: String, database: SQLiteConnection) throws -> Bool {
        guard try database.scalarText("SELECT session_id FROM cache.place_accounts WHERE scope=?", [.text(scope.cacheNamespace)]) == sessionID else { return false }
        return try (database.scalarInt64("""
        SELECT COUNT(*) FROM cache.asset_places a JOIN cache.asset_details d ON a.scope=d.scope AND a.asset_id=d.asset_id
        WHERE a.scope=? AND a.lookup_id=? AND a.desired=1 AND d.latitude=? AND d.longitude=?
        """, [.text(scope.cacheNamespace), .text(key.id), .double(key.coordinate.latitude), .double(key.coordinate.longitude)]) ?? 0) > 0
    }

    private func reconcilePlaceAsset(_ assetID: String, coordinate: PlaceCoordinate?, scope: MediaAccountScope, database: SQLiteConnection,
                                     preserveWork: Bool = false) throws
    {
        let namespace = scope.cacheNamespace
        let previous = preserveWork ? try database.queryOne("""
        SELECT \(Self.placeColumns) FROM cache.place_lookups p
        JOIN cache.asset_places a ON a.scope=p.scope AND a.lookup_id=p.lookup_id
        WHERE a.scope=? AND a.asset_id=? AND a.desired=1
        """, [.text(namespace), .text(assetID)], map: Self.readPlace) : nil
        let priorKeys = try database.query("SELECT lookup_id FROM cache.asset_places WHERE scope=? AND asset_id=?", [.text(namespace), .text(assetID)]) { $0.text(0) }
        // Variants remain reusable, but no association may survive a GPS change.
        if let coordinate {
            try database.execute("""
            DELETE FROM cache.asset_places WHERE scope=? AND asset_id=? AND lookup_id NOT IN
            (SELECT lookup_id FROM cache.place_lookups WHERE scope=? AND latitude=? AND longitude=?)
            """, [.text(namespace), .text(assetID), .text(namespace), .double(coordinate.latitude), .double(coordinate.longitude)])
        } else {
            try database.execute("DELETE FROM cache.asset_places WHERE scope=? AND asset_id=?", [.text(namespace), .text(assetID)])
            try pruneDetachedPlaces(priorKeys, scope: scope, database: database)
            return
        }
        try pruneDetachedPlaces(priorKeys, scope: scope, database: database)
        guard let coordinate,
              let json = try database.scalarText("SELECT preferences FROM cache.place_accounts WHERE scope=?", [.text(namespace)]) else { return }
        let preferences = try Self.decode(MapsPlacesPreferences.self, from: json)
        let endpoint = try MapsPlacesPreferences.endpointURL(preferences.endpoint)
        let known = try database.queryOne("""
        SELECT location_json FROM cache.place_lookups WHERE scope=? AND latitude=? AND longitude=? AND location_json IS NOT NULL
        ORDER BY fetched_at DESC LIMIT 1
        """, [.text(namespace), .double(coordinate.latitude), .double(coordinate.longitude)]) {
            try Self.decode(PlaceLocation.self, from: $0.text(0)).countryCode
        }
        let key = try PlaceCacheKey(endpoint: endpoint, coordinate: coordinate, language: preferences.language(countryCode: known ?? ""))
        try database.execute("""
        INSERT OR IGNORE INTO cache.place_lookups(scope,lookup_id,key_json,latitude,longitude,endpoint)
        VALUES(?,?,?,?,?,?)
        """, [.text(namespace), .text(key.id), .text(Self.encode(key)), .double(coordinate.latitude),
              .double(coordinate.longitude), .text(key.endpoint.absoluteString)])
        if let previous, previous.key.id != key.id,
           previous.key.coordinate == coordinate, previous.key.language == key.language, previous.key.version == key.version
        {
            let complete = previous.isFresh(at: .now)
            // A different URL changes transport, not completed asset work.
            // Rebuild work stays pending; old-route cooldowns and leases do not
            // prevent the newly selected route from being tried.
            let locationJSON = try previous.location.map { try Self.encode($0) }
            try database.execute("""
            UPDATE cache.place_lookups SET
                location_json=CASE WHEN ? THEN ? ELSE COALESCE(?,location_json) END,
                outcome=CASE WHEN ? THEN ? WHEN COALESCE(?,location_json) IS NULL THEN 'unresolved' ELSE 'found' END,
                work_state=?,
                fetched_at=?, expires_at=?, attempts=0, retry_after=NULL, last_error=NULL, lease=NULL
            WHERE scope=? AND lookup_id=?
            """, [.bool(complete), .optionalText(locationJSON), .optionalText(locationJSON),
                  .bool(complete), .text(previous.outcome.rawValue), .optionalText(locationJSON),
                  .text(complete ? "idle" : "pending"), .optionalDate(previous.fetchedAt),
                  .optionalDate(complete ? previous.expiresAt : nil), .text(namespace), .text(key.id)])
        }
        try database.execute("UPDATE cache.asset_places SET desired=0 WHERE scope=? AND asset_id=?", [.text(namespace), .text(assetID)])
        try database.execute("""
        INSERT INTO cache.asset_places(scope,asset_id,lookup_id,desired) VALUES(?,?,?,1)
        ON CONFLICT(scope,asset_id,lookup_id) DO UPDATE SET desired=1
        """, [.text(namespace), .text(assetID), .text(key.id)])
    }

    private func pruneUnusedPlaces(scope: MediaAccountScope, database: SQLiteConnection) throws {
        try database.execute("""
        DELETE FROM cache.asset_places WHERE scope=? AND desired=0 AND lookup_id IN
        (SELECT lookup_id FROM cache.place_lookups WHERE scope=?
         AND NOT(outcome='found' AND location_json IS NOT NULL) AND (expires_at IS NULL OR expires_at <= ?))
        """, [.text(scope.cacheNamespace), .text(scope.cacheNamespace), .date(Date())])
        try database.execute("""
        DELETE FROM cache.place_lookups WHERE scope=? AND NOT EXISTS(
            SELECT 1 FROM cache.asset_places a WHERE a.scope=cache.place_lookups.scope AND a.lookup_id=cache.place_lookups.lookup_id)
        """, [.text(scope.cacheNamespace)])
    }

    private func pruneDetachedPlaces(_ keys: [String], scope: MediaAccountScope, database: SQLiteConnection) throws {
        for key in keys {
            try database.execute("""
            DELETE FROM cache.place_lookups WHERE scope=? AND lookup_id=? AND NOT EXISTS(
                SELECT 1 FROM cache.asset_places a WHERE a.scope=cache.place_lookups.scope AND a.lookup_id=cache.place_lookups.lookup_id)
            """, [.text(scope.cacheNamespace), .text(key)])
        }
    }

    func storageReport(scope: MediaAccountScope) async throws -> LibraryIndexStorageReport {
        guard try canRead(scope) else { return .empty }
        let database = try preparedDatabase(scope: scope)
        let metadataBytes = metadataFileBytes()
        // Reporting progress must not decode the entire asset/group catalog.
        var report = try database.queryOne(
            """
            SELECT COALESCE(SUM(CASE WHEN derivative IN ('thumbnail','preview','fullSize') THEN byte_count ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN derivative IN ('thumbnail','preview','fullSize') THEN 1 ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN derivative IN ('original','videoPlayback') THEN byte_count ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN derivative IN ('original','videoPlayback') THEN 1 ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN derivative = 'original' THEN byte_count ELSE 0 END),0),
                   COALESCE(SUM(CASE WHEN derivative = 'videoPlayback' THEN byte_count ELSE 0 END),0)
            FROM cache.derivatives WHERE scope = ?
            """,
            [.text(scope.cacheNamespace)]
        ) { row in
            LibraryIndexStorageReport(metadataBytes: metadataBytes, derivativeBytes: row.int64(0),
                                      derivativeCount: row.int(1), downloadBytes: row.int64(2), downloadCount: row.int(3),
                                      originalBytes: row.int64(4), playbackBytes: row.int64(5))
        } ?? .empty
        try addStorageStatistics(to: &report, scope: scope, database: database)
        return report
    }

    func storageReport(snapshot: LibraryIndexSnapshot, scope: MediaAccountScope) async throws -> LibraryIndexStorageReport {
        guard try canRead(scope) else { return .empty }
        let database = try preparedDatabase(scope: scope)
        let metadataBytes = metadataFileBytes()
        var report = LibraryIndexStorageReport(
            metadataBytes: metadataBytes,
            derivativeBytes: snapshot.derivatives
                .filter { [.thumbnail, .preview, .fullSize].contains($0.derivative) }
                .reduce(0) { $0 + $1.byteCount },
            derivativeCount: snapshot.derivatives
                .filter { [.thumbnail, .preview, .fullSize].contains($0.derivative) }.count,
            downloadBytes: snapshot.derivatives
                .filter { [.original, .videoPlayback].contains($0.derivative) }
                .reduce(0) { $0 + $1.byteCount },
            downloadCount: snapshot.derivatives
                .filter { [.original, .videoPlayback].contains($0.derivative) }.count,
            originalBytes: snapshot.derivatives
                .filter { $0.derivative == .original }
                .reduce(0) { $0 + $1.byteCount },
            playbackBytes: snapshot.derivatives
                .filter { $0.derivative == .videoPlayback }
                .reduce(0) { $0 + $1.byteCount }
        )
        try addStorageStatistics(to: &report, scope: scope, database: database)
        return report
    }

    private func addStorageStatistics(to report: inout LibraryIndexStorageReport, scope: MediaAccountScope, database: SQLiteConnection) throws {
        report.cacheMetadataBytes = AccountStorageLayout.databaseBytes(layout.cache(namespace: scope.cacheNamespace))
        for (feature, stats) in try database.query("SELECT feature,byte_count,asset_count,measured_at FROM storage_statistics", map: {
            ($0.text(0), FeatureIndexStorage(bytes: $0.int64(1), assetCount: $0.int(2), measuredAt: $0.date(3)))
        }) {
            report.featureStorage[feature] = stats
        }
    }

    func indexStorageReport(scope: MediaAccountScope, refresh: Bool = false) async throws -> LibraryIndexStorageReport {
        guard try canRead(scope) else { return .empty }
        let database = try preparedDatabase(scope: scope)
        if refresh {
            try refreshStorageStatistics(features: ["timeline", "assets", "albums", "library"], scope: scope, database: database)
        }
        var report = LibraryIndexStorageReport.empty
        report.metadataBytes = metadataFileBytes()
        try addStorageStatistics(to: &report, scope: scope, database: database)
        return report
    }

    func albumStorageStatistics(scope: MediaAccountScope, refresh: Bool) async throws -> FeatureIndexStorage? {
        guard try canRead(scope) else { return nil }
        let database = try preparedDatabase(scope: scope)
        if refresh {
            try refreshStorageStatistics(features: ["albums", "assets"], scope: scope, database: database)
        }
        return try database.queryOne("SELECT byte_count,asset_count,measured_at FROM storage_statistics WHERE feature='albums'") {
            .init(bytes: $0.int64(0), assetCount: $0.int(1), measuredAt: $0.date(2))
        }
    }

    func cacheStorageReport(scope: MediaAccountScope, refresh: Bool) async throws -> LibraryIndexStorageReport {
        guard try canRead(scope) else { return .empty }
        let database = try preparedDatabase(scope: scope)
        if refresh {
            // The live estimate uses the same bytes/count sample as storage.
            // Discard the obsolete completion-only estimate checkpoint.
            try database.execute("DELETE FROM storage_statistics WHERE feature='places-sample'")
            let features = ["assetMetadata": ["asset_details", "derivatives"],
                            "places": ["place_accounts", "place_lookups", "asset_places"]]
            for (feature, tables) in features {
                let placeholders = Array(repeating: "?", count: tables.count).joined(separator: ",")
                // DBSTAT is optional and defaults to main. Explicitly inspect
                // the attached cache database and include each table's indexes.
                guard let bytes = try? database.scalarInt64("""
                SELECT COALESCE(SUM(d.pgsize),0) FROM dbstat('cache') d
                JOIN cache.sqlite_schema s ON d.name=s.name WHERE s.tbl_name IN (\(placeholders))
                """, tables.map { .text($0) }) else {
                    try database.execute("DELETE FROM storage_statistics WHERE feature=?", [.text(feature)])
                    continue
                }
                let count = try database.scalarInt64(feature == "places"
                    ? "SELECT COUNT(*) FROM cache.asset_places WHERE scope=? AND desired=1"
                    : "SELECT COUNT(*) FROM cache.asset_details WHERE scope=?", [.text(scope.cacheNamespace)]) ?? 0
                try saveCacheStorageStatistic(feature, bytes: bytes, count: count, database: database)
            }
        }
        return try await indexStorageReport(scope: scope)
    }

    private func saveCacheStorageStatistic(_ feature: String, bytes: Int64, count: Int64, database: SQLiteConnection) throws {
        try database.execute("""
        INSERT INTO storage_statistics(feature,byte_count,asset_count,measured_at) VALUES(?,?,?,?)
        ON CONFLICT(feature) DO UPDATE SET byte_count=excluded.byte_count,asset_count=excluded.asset_count,measured_at=excluded.measured_at
        """, [.text(feature), .int64(bytes), .int64(count), .date(.now)])
    }

    private func refreshStorageStatistics(features: [String], scope: MediaAccountScope, database: SQLiteConnection) throws {
        // Called after sync/maintenance or a throttled visible-page refresh,
        // never directly from scrolling or UI rendering.
        let tables = ["assets": ["catalog_assets"], "timeline": ["assets", "grouped_catalogs", "generations", "sync_state"],
                      "albums": ["albums", "album_lists", "album_catalogs", "album_assets"],
                      "library": ["library_timelines", "library_months", "library_assets", "library_directories"]]
        for feature in features {
            guard let names = tables[feature] else { continue }
            let placeholders = Array(repeating: "?", count: names.count).joined(separator: ",")
            let bytes = try database.scalarInt64("""
            SELECT COALESCE(SUM(d.pgsize),0) FROM dbstat d JOIN main.sqlite_schema s ON d.name=s.name
            WHERE s.tbl_name IN (\(placeholders))
            """, names.map { .text($0) }) ?? 0
            let count: Int64 = switch feature {
            case "albums": try database.scalarInt64("SELECT COUNT(*) FROM album_assets WHERE scope=?", [.text(scope.cacheNamespace)]) ?? 0
            case "library": try database.scalarInt64("SELECT COUNT(*) FROM library_assets WHERE scope=?", [.text(scope.cacheNamespace)]) ?? 0
            case "assets": try database.scalarInt64("SELECT COUNT(*) FROM catalog_assets WHERE scope=?", [.text(scope.cacheNamespace)]) ?? 0
            // Allocation includes retained/staging generations. Count their
            // distinct stored assets so cold sync can supply a sample too.
            default: try database.scalarInt64("SELECT COUNT(DISTINCT asset_id) FROM assets WHERE scope=? AND tombstone=0",
                                              [.text(scope.cacheNamespace)]) ?? 0
            }
            try database.execute("""
            INSERT INTO storage_statistics(feature,byte_count,asset_count,measured_at) VALUES(?,?,?,?)
            ON CONFLICT(feature) DO UPDATE SET byte_count=excluded.byte_count,asset_count=excluded.asset_count,measured_at=excluded.measured_at
            """, [.text(feature), .int64(bytes), .int64(count), .date(.now)])
            Self.logger.info("Account catalog statistics updated feature=\(feature, privacy: .public) bytes=\(bytes) assets=\(count) account=\(String(scope.cacheNamespace.prefix(8)), privacy: .public)")
        }
    }

    private func upsert(
        derivative: LibraryIndexDerivativeRecord,
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws {
        try database.execute(
            """
            INSERT INTO cache.derivatives(
                scope, asset_id, derivative, pixel_width, pixel_height,
                source_revision, relative_file_key, byte_count, digest,
                is_verified, last_accessed_at, completed_at
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(scope, asset_id, derivative, pixel_width, pixel_height) DO UPDATE SET
                source_revision = excluded.source_revision,
                relative_file_key = excluded.relative_file_key,
                byte_count = excluded.byte_count,
                digest = excluded.digest,
                is_verified = excluded.is_verified,
                last_accessed_at = excluded.last_accessed_at,
                completed_at = excluded.completed_at
            """,
            [
                .text(scope.cacheNamespace), .text(derivative.assetID),
                .text(derivative.derivative.rawValue),
                .int(derivative.pixelSize?.width ?? 0), .int(derivative.pixelSize?.height ?? 0),
                .text(derivative.sourceRevision), .text(derivative.relativeFileKey),
                .int64(derivative.byteCount), .text(derivative.digest),
                .bool(derivative.isVerified), .date(derivative.lastAccessedAt),
                .date(derivative.completedAt),
            ]
        )
    }

    func storedAccounts() async throws -> [StoredLibraryAccount] {
        var accounts: [StoredLibraryAccount] = []
        for namespace in try layout.namespaces() where !removedNamespaces.contains(namespace) {
            accounts += try storedAccounts(database: database(namespace: namespace))
        }
        return accounts.sorted { $0.createdAt > $1.createdAt }
    }

    private func storedAccounts(database: SQLiteConnection) throws -> [StoredLibraryAccount] {
        try database.query(
            """
            SELECT scopes.scope, scopes.server_identity, scopes.user_id,
                   COALESCE((
                       SELECT COUNT(*) FROM assets
                       WHERE assets.scope = scopes.scope
                         AND assets.generation = (
                             SELECT accepted_generation FROM sync_state
                             WHERE sync_state.scope = scopes.scope
                         )
                         AND assets.tombstone = 0
                   ), 0),
                   COALESCE((
                       SELECT SUM(byte_count) FROM cache.derivatives
                       WHERE cache.derivatives.scope = scopes.scope
                   ), 0),
                   COALESCE((
                       SELECT COUNT(*) FROM cache.derivatives
                       WHERE cache.derivatives.scope = scopes.scope
                   ), 0),
                   scopes.created_at,
                   state.expected_asset_count, COALESCE(state.is_paused, 0),
                   (SELECT COUNT(DISTINCT d.asset_id) FROM cache.derivatives AS d
                    WHERE d.scope = scopes.scope AND d.derivative = 'thumbnail' AND d.is_verified = 1
                      AND EXISTS (SELECT 1 FROM assets AS a WHERE a.scope = d.scope AND a.asset_id = d.asset_id
                                  AND a.generation = state.accepted_generation AND a.tombstone = 0
                                  AND d.source_revision = strftime('%Y-%m-%dT%H:%M:%SZ', a.updated_at, 'unixepoch'))),
                   (SELECT COUNT(*) FROM cache.asset_details AS m
                    WHERE m.scope = scopes.scope
                      AND EXISTS (SELECT 1 FROM assets AS a WHERE a.scope = m.scope AND a.asset_id = m.asset_id
                                  AND a.generation = state.accepted_generation AND a.tombstone = 0)),
                   (SELECT COUNT(*) FROM cache.asset_details AS m
                    WHERE m.scope = scopes.scope
                      AND EXISTS (SELECT 1 FROM assets AS a WHERE a.scope = m.scope AND a.asset_id = m.asset_id
                                  AND a.generation = state.accepted_generation AND a.tombstone = 0
                                  AND EXISTS (SELECT 1 FROM cache.derivatives AS d WHERE d.scope = a.scope AND d.asset_id = a.asset_id
                                              AND d.derivative = 'thumbnail' AND d.is_verified = 1
                                              AND d.source_revision = strftime('%Y-%m-%dT%H:%M:%SZ', a.updated_at, 'unixepoch')))),
                   COALESCE((SELECT SUM(d.byte_count) FROM cache.derivatives AS d
                    WHERE d.scope = scopes.scope AND d.derivative = 'thumbnail' AND d.is_verified = 1
                      AND EXISTS (SELECT 1 FROM assets AS a WHERE a.scope = d.scope AND a.asset_id = d.asset_id
                                  AND a.generation = state.accepted_generation AND a.tombstone = 0
                                  AND d.source_revision = strftime('%Y-%m-%dT%H:%M:%SZ', a.updated_at, 'unixepoch'))), 0),
                   state.last_index_sync_at, (SELECT last_cache_sync_at FROM cache.cache_state c WHERE c.scope=scopes.scope),
                   scopes.account_name, scopes.account_email
            FROM scopes
            LEFT JOIN sync_state AS state ON state.scope = scopes.scope
            ORDER BY scopes.created_at DESC
            """
        ) { row in
            StoredLibraryAccount(
                namespace: row.text(0),
                serverIdentity: row.text(1),
                userID: row.text(2),
                indexedAssetCount: row.int(3),
                derivativeBytes: row.int64(4),
                derivativeCount: row.int(5),
                createdAt: row.date(6),
                expectedAssetCount: row.optionalInt(7),
                isIndexPaused: row.bool(8),
                thumbnailCount: row.int(9), metadataCount: row.int(10),
                cachedAssetCount: row.int(11), thumbnailBytes: row.int64(12),
                lastIndexSyncAt: row.optionalDate(13), lastCacheSyncAt: row.optionalDate(14),
                accountName: row.optionalText(15), accountEmail: row.optionalText(16)
            )
        }
    }

    func removeAccount(namespace: String) async throws {
        guard AccountStorageLayout.isValidNamespace(namespace) else { throw CancellationError() }
        removedNamespaces.insert(namespace)
        if activeNamespace == namespace {
            connection = nil
            activeNamespace = nil
        }
        let directory = layout.directory(namespace: namespace)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func schemaVersion() async throws -> Int {
        guard let activeNamespace else { return Self.currentSchemaVersion }
        return try Int(database(namespace: activeNamespace).scalarInt64("PRAGMA user_version") ?? 0)
    }

    /// Call only after successful authentication at the incoming endpoint.
    /// An unrelated endpoint or user ID cannot select another account's scope.
    func sessionReusingRetainedAccount(_ authenticated: AccountSession) async throws -> AccountSession {
        let endpoint = MediaAccountScope.canonicalServerIdentity(authenticated.apiURL)
        var exact: String?
        var aliases: Set<String> = []
        for namespace in try layout.namespaces() where !removedNamespaces.contains(namespace) {
            let database = try database(namespace: namespace)
            exact = try database.queryOne(
                "SELECT server_identity FROM scopes WHERE server_identity = ? AND user_id = ?",
                [.text(endpoint), .text(authenticated.userID)]
            ) { $0.text(0) } ?? exact
            try aliases.formUnion(database.query(
                """
                SELECT DISTINCT scopes.server_identity FROM account_endpoint_aliases aliases
                JOIN scopes ON scopes.scope = aliases.scope
                WHERE aliases.endpoint = ? AND scopes.user_id = ?
                """, [.text(endpoint), .text(authenticated.userID)]
            ) { $0.text(0) })
        }
        var session = authenticated
        let identity = exact ?? (aliases.count == 1 ? aliases.first : nil)
        session.cacheServerIdentity = identity == endpoint ? nil : identity
        return session
    }

    /// The caller has authenticated this endpoint as the current session's user.
    func recordVerifiedEndpoint(_ endpoint: URL, session: AccountSession) async throws {
        let scope = MediaAccountScope(session: session)
        removedNamespaces.remove(scope.cacheNamespace)
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            "INSERT OR IGNORE INTO account_endpoint_aliases(scope, endpoint) VALUES(?, ?)",
            [.text(scope.cacheNamespace), .text(MediaAccountScope.canonicalServerIdentity(endpoint))]
        )
    }

    /// Display metadata survives credential revocation when local data is kept.
    /// Only an authenticated/restored session supplies these values, never email matching.
    func recordAccountIdentity(_ session: AccountSession) async throws {
        let scope = MediaAccountScope(session: session)
        removedNamespaces.remove(scope.cacheNamespace)
        let database = try preparedDatabase(scope: scope)
        try database.execute(
            "UPDATE scopes SET account_name = ?, account_email = ? WHERE scope = ?",
            [.text(session.name), .text(session.userEmail), .text(scope.cacheNamespace)]
        )
    }

    private func canRead(_ scope: MediaAccountScope) throws -> Bool {
        !removedNamespaces.contains(scope.cacheNamespace)
            && FileManager.default.fileExists(atPath: layout.catalog(namespace: scope.cacheNamespace).path)
    }

    private func preparedDatabase(scope: MediaAccountScope) throws -> SQLiteConnection {
        guard !removedNamespaces.contains(scope.cacheNamespace) else { throw CancellationError() }
        let database = try database(namespace: scope.cacheNamespace)
        try ensureScope(scope, database: database)
        return database
    }

    private func metadataFileBytes() -> Int64 {
        activeNamespace.map { AccountStorageLayout.databaseBytes(layout.catalog(namespace: $0)) } ?? 0
    }

    func databaseFiles(scope: MediaAccountScope) -> (catalog: URL, cache: URL) {
        (layout.catalog(namespace: scope.cacheNamespace), layout.cache(namespace: scope.cacheNamespace))
    }

    private func database(namespace: String) throws -> SQLiteConnection {
        guard AccountStorageLayout.isValidNamespace(namespace), !removedNamespaces.contains(namespace) else {
            throw CancellationError()
        }
        if activeNamespace == namespace, let connection {
            return connection
        }
        connection = nil
        activeNamespace = nil
        try FileManager.default.createDirectory(at: layout.directory(namespace: namespace), withIntermediateDirectories: true)
        let opened = try SQLiteConnection(url: layout.catalog(namespace: namespace))
        try opened.execute("ATTACH DATABASE ? AS cache", [.text(layout.cache(namespace: namespace).path)])
        try opened.execute("PRAGMA cache.journal_mode = WAL")
        try opened.execute("PRAGMA cache.synchronous = NORMAL")
        try prepareSchema(opened)
        try prepareCacheSchema(opened)
        connection = opened
        activeNamespace = namespace
        return opened
    }

    private func prepareSchema(_ database: SQLiteConnection) throws {
        let version = try Int(database.scalarInt64("PRAGMA user_version") ?? 0)
        if version == Self.currentSchemaVersion {
            return
        }
        if version == 1 {
            try database.transaction {
                try createLibraryCollectionSchema(database)
                try database.execute("PRAGMA user_version = \(Self.currentSchemaVersion)")
            }
            return
        }
        guard version == 0 else {
            throw LibraryIndexStoreError.unsupportedSchema(version)
        }
        try database.transaction {
            try database.execute("""
            CREATE TABLE IF NOT EXISTS scopes(
                scope TEXT PRIMARY KEY,
                server_identity TEXT NOT NULL,
                user_id TEXT NOT NULL,
                created_at REAL NOT NULL,
                account_name TEXT,
                account_email TEXT
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS generations(
                scope TEXT NOT NULL,
                generation INTEGER NOT NULL,
                state TEXT NOT NULL,
                started_at REAL NOT NULL,
                completed_at REAL,
                PRIMARY KEY(scope, generation)
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS assets(
                scope TEXT NOT NULL,
                asset_id TEXT NOT NULL,
                owner_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                live_photo_video_id TEXT,
                captured_at REAL NOT NULL,
                uploaded_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                checksum TEXT,
                width INTEGER,
                height INTEGER,
                aspect_ratio REAL NOT NULL,
                duration_ms INTEGER,
                is_favorite INTEGER NOT NULL,
                visibility TEXT NOT NULL,
                is_trashed INTEGER NOT NULL,
                is_offline INTEGER NOT NULL,
                bucket_key TEXT NOT NULL,
                day_key TEXT NOT NULL,
                week_key TEXT NOT NULL,
                month_key TEXT NOT NULL,
                year_key TEXT NOT NULL,
                local_offset_hours REAL NOT NULL DEFAULT 0,
                stack_id TEXT,
                stack_asset_count INTEGER,
                projection_type TEXT,
                thumbhash TEXT,
                generation INTEGER NOT NULL,
                tombstone INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(scope, generation, asset_id)
            )
            """)
            try database.execute("CREATE INDEX IF NOT EXISTS assets_scope_day ON assets(scope, day_key, captured_at)")
            try database.execute("CREATE INDEX IF NOT EXISTS assets_scope_week ON assets(scope, week_key, captured_at)")
            try database.execute("CREATE INDEX IF NOT EXISTS assets_scope_month ON assets(scope, month_key, captured_at)")
            try database.execute("CREATE INDEX IF NOT EXISTS assets_scope_updated ON assets(scope, updated_at, asset_id)")
            try database.execute("""
            CREATE TABLE IF NOT EXISTS grouped_catalogs(
                scope TEXT NOT NULL,
                generation INTEGER NOT NULL,
                media_scope TEXT NOT NULL,
                level TEXT NOT NULL,
                group_key TEXT NOT NULL,
                interval_start REAL NOT NULL,
                interval_end REAL NOT NULL,
                asset_count INTEGER NOT NULL,
                owning_buckets TEXT NOT NULL,
                cover_asset_ids TEXT NOT NULL,
                mosaic_seed TEXT NOT NULL,
                PRIMARY KEY(scope, generation, media_scope, level, group_key)
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS sync_state(
                scope TEXT PRIMARY KEY,
                accepted_generation INTEGER,
                last_watermark REAL,
                historical_cursor TEXT,
                is_paused INTEGER NOT NULL DEFAULT 0,
                expected_asset_count INTEGER,
                last_error TEXT,
                last_index_sync_at REAL
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS account_endpoint_aliases(
                scope TEXT NOT NULL,
                endpoint TEXT NOT NULL,
                PRIMARY KEY(scope, endpoint),
                FOREIGN KEY(scope) REFERENCES scopes(scope) ON DELETE CASCADE
            )
            """)
            try createAlbumSchema(database)
            try createMediaExportSchema(database)
            try createLibraryCollectionSchema(database)
            try database.execute("PRAGMA user_version = \(Self.currentSchemaVersion)")
        }
    }

    private func createLibraryCollectionSchema(_ database: SQLiteConnection) throws {
        try database.execute("""
        CREATE TABLE library_timelines(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            catalog_key TEXT NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY(scope,catalog_key)
        ) WITHOUT ROWID
        """)
        try database.execute("""
        CREATE TABLE library_months(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            catalog_key TEXT NOT NULL,
            bucket TEXT NOT NULL,
            PRIMARY KEY(scope,catalog_key,bucket)
        ) WITHOUT ROWID
        """)
        try database.execute("""
        CREATE TABLE library_assets(
            scope TEXT NOT NULL,
            catalog_key TEXT NOT NULL,
            bucket TEXT NOT NULL,
            asset_id TEXT NOT NULL,
            position INTEGER NOT NULL,
            place_key TEXT,
            stack_payload TEXT,
            place_payload TEXT,
            PRIMARY KEY(scope,catalog_key,bucket,asset_id),
            FOREIGN KEY(scope,catalog_key,bucket) REFERENCES library_months(scope,catalog_key,bucket) ON DELETE CASCADE
        ) WITHOUT ROWID
        """)
        try database.execute("CREATE INDEX library_asset_references ON library_assets(scope,asset_id)")
        try database.execute("""
        CREATE INDEX library_place_membership ON library_assets(scope,catalog_key,place_key,bucket DESC,position)
        WHERE place_key IS NOT NULL
        """)
        try database.execute("""
        CREATE TABLE library_directories(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            catalog_key TEXT NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY(scope,catalog_key)
        ) WITHOUT ROWID
        """)
    }

    private func prepareCacheSchema(_ database: SQLiteConnection) throws {
        let version = try Int(database.scalarInt64("PRAGMA cache.user_version") ?? 0)
        guard version != Self.currentCacheSchemaVersion else { return }
        guard version == 0 else { throw LibraryIndexStoreError.unsupportedSchema(version) }
        try database.transaction {
            try database.execute("""
            CREATE TABLE cache.scopes(
                scope TEXT PRIMARY KEY, server_identity TEXT NOT NULL,
                user_id TEXT NOT NULL, created_at REAL NOT NULL,
                account_name TEXT, account_email TEXT
            )
            """)
            try database.execute("""
            CREATE TABLE cache.cache_state(
                scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE,
                last_cache_sync_at REAL
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS cache.derivatives(
                scope TEXT NOT NULL,
                asset_id TEXT NOT NULL,
                derivative TEXT NOT NULL,
                pixel_width INTEGER NOT NULL DEFAULT 0,
                pixel_height INTEGER NOT NULL DEFAULT 0,
                source_revision TEXT NOT NULL,
                relative_file_key TEXT NOT NULL,
                byte_count INTEGER NOT NULL,
                digest TEXT NOT NULL,
                is_verified INTEGER NOT NULL,
                last_accessed_at REAL NOT NULL,
                completed_at REAL NOT NULL,
                PRIMARY KEY(scope, asset_id, derivative, pixel_width, pixel_height)
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS cache.asset_detail_strings(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                scope TEXT NOT NULL,
                kind TEXT NOT NULL,
                value TEXT NOT NULL,
                UNIQUE(scope, kind, value),
                FOREIGN KEY(scope) REFERENCES scopes(scope) ON DELETE CASCADE
            )
            """)
            try database.execute("""
            CREATE TABLE IF NOT EXISTS cache.asset_details(
                scope TEXT NOT NULL,
                asset_id TEXT NOT NULL,
                captured_at REAL NOT NULL,
                original_file_name TEXT NOT NULL,
                mime_type_id INTEGER,
                width INTEGER,
                height INTEGER,
                description TEXT,
                camera_make_id INTEGER,
                camera_model_id INTEGER,
                lens_model_id INTEGER,
                file_size_bytes INTEGER,
                iso INTEGER,
                focal_length REAL,
                aperture REAL,
                exposure_time_id INTEGER,
                latitude REAL,
                longitude REAL,
                city_id INTEGER,
                state_id INTEGER,
                country_id INTEGER,
                cached_at REAL NOT NULL,
                PRIMARY KEY(scope, asset_id),
                FOREIGN KEY(scope) REFERENCES scopes(scope) ON DELETE CASCADE,
                FOREIGN KEY(mime_type_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(camera_make_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(camera_model_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(lens_model_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(exposure_time_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(city_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(state_id) REFERENCES asset_detail_strings(id),
                FOREIGN KEY(country_id) REFERENCES asset_detail_strings(id)
            )
            """)
            try database.execute(
                "CREATE INDEX IF NOT EXISTS cache.asset_details_scope_cached ON asset_details(scope, cached_at)"
            )
            try createPlaceSchema(database)
            try database.execute("PRAGMA cache.user_version = \(Self.currentCacheSchemaVersion)")
        }
    }

    private func createAlbumSchema(_ database: SQLiteConnection) throws {
        try database.execute("""
        CREATE TABLE catalog_assets(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            asset_id TEXT NOT NULL, payload TEXT NOT NULL, revision REAL NOT NULL,
            PRIMARY KEY(scope,asset_id)
        )
        """)
        try database.execute("""
        CREATE TABLE albums(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            album_id TEXT NOT NULL,payload TEXT NOT NULL,position INTEGER NOT NULL,
            PRIMARY KEY(scope,album_id)
        )
        """)
        try database.execute("CREATE TABLE album_lists(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE)")
        try database.execute("""
        CREATE TABLE album_catalogs(
            scope TEXT NOT NULL,album_id TEXT NOT NULL,payload TEXT NOT NULL,
            PRIMARY KEY(scope,album_id),
            FOREIGN KEY(scope,album_id) REFERENCES albums(scope,album_id) ON DELETE CASCADE
        )
        """)
        try database.execute("""
        CREATE TABLE album_assets(
            scope TEXT NOT NULL,album_id TEXT NOT NULL,asset_id TEXT NOT NULL,
            bucket_key TEXT NOT NULL,position INTEGER NOT NULL,
            PRIMARY KEY(scope,album_id,asset_id),
            FOREIGN KEY(scope,album_id) REFERENCES albums(scope,album_id) ON DELETE CASCADE,
            FOREIGN KEY(scope,asset_id) REFERENCES catalog_assets(scope,asset_id)
        )
        """)
        try database.execute("CREATE INDEX album_assets_asset ON album_assets(scope,asset_id)")
        try database.execute("""
        CREATE TABLE storage_statistics(
            feature TEXT PRIMARY KEY,byte_count INTEGER NOT NULL,
            asset_count INTEGER NOT NULL,measured_at REAL NOT NULL
        )
        """)
    }

    private func createMediaExportSchema(_ database: SQLiteConnection) throws {
        try database.execute("CREATE TABLE IF NOT EXISTS main.media_exports(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE, payload TEXT NOT NULL)")
    }

    /// 仅在当前账号首次使用备份日志时创建独立辅助表，不改既有缓存schema或用户资料；删除账号时级联回收。
    private func createPhotoBackupSchema(_ database: SQLiteConnection) throws {
        try database.execute("CREATE TABLE IF NOT EXISTS main.photo_backups(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE, payload TEXT NOT NULL)")
        try database.execute("CREATE TABLE IF NOT EXISTS main.photo_backup_headers(scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE, payload TEXT NOT NULL)")
        try database.execute("""
        CREATE TABLE IF NOT EXISTS main.photo_backup_jobs(
            scope TEXT NOT NULL REFERENCES photo_backup_headers(scope) ON DELETE CASCADE,
            job_id TEXT NOT NULL,position INTEGER NOT NULL CHECK(position>=0),stage TEXT NOT NULL,payload TEXT NOT NULL,
            PRIMARY KEY(scope,job_id),UNIQUE(scope,position)
        )
        """)
        try database.execute("CREATE INDEX IF NOT EXISTS main.photo_backup_jobs_queue ON photo_backup_jobs(scope,stage,position)")
    }

    private func createPlaceSchema(_ database: SQLiteConnection) throws {
        try database.execute("""
        CREATE TABLE IF NOT EXISTS cache.place_accounts(
            scope TEXT PRIMARY KEY REFERENCES scopes(scope) ON DELETE CASCADE,
            preferences TEXT NOT NULL, session_id TEXT, selection_version INTEGER NOT NULL
        )
        """)
        try database.execute("""
        CREATE TABLE IF NOT EXISTS cache.place_lookups(
            scope TEXT NOT NULL REFERENCES scopes(scope) ON DELETE CASCADE,
            lookup_id TEXT NOT NULL, key_json TEXT NOT NULL,
            latitude REAL NOT NULL, longitude REAL NOT NULL, endpoint TEXT NOT NULL,
            location_json TEXT, outcome TEXT NOT NULL DEFAULT 'unresolved',
            work_state TEXT NOT NULL DEFAULT 'pending', fetched_at REAL, expires_at REAL,
            attempts INTEGER NOT NULL DEFAULT 0, retry_after REAL, last_error TEXT, lease TEXT,
            PRIMARY KEY(scope, lookup_id)
        )
        """)
        try database.execute("""
        CREATE TABLE IF NOT EXISTS cache.asset_places(
            scope TEXT NOT NULL, asset_id TEXT NOT NULL, lookup_id TEXT NOT NULL,
            desired INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY(scope, asset_id, lookup_id),
            FOREIGN KEY(scope, asset_id) REFERENCES asset_details(scope, asset_id) ON DELETE CASCADE,
            FOREIGN KEY(scope, lookup_id) REFERENCES place_lookups(scope, lookup_id) ON DELETE CASCADE
        )
        """)
        try database.execute("CREATE UNIQUE INDEX IF NOT EXISTS cache.asset_places_desired ON asset_places(scope, asset_id) WHERE desired = 1")
        try database.execute("CREATE INDEX IF NOT EXISTS cache.asset_places_lookup ON asset_places(scope, lookup_id, desired)")
        try database.execute("CREATE INDEX IF NOT EXISTS cache.place_work ON place_lookups(scope, work_state, retry_after)")
        try database.execute("CREATE INDEX IF NOT EXISTS cache.place_coordinates ON place_lookups(scope, latitude, longitude, endpoint, fetched_at)")
    }

    private func ensureScope(_ scope: MediaAccountScope, database: SQLiteConnection) throws {
        try database.execute(
            """
            INSERT OR IGNORE INTO scopes(scope, server_identity, user_id, created_at)
            VALUES(?, ?, ?, ?)
            """,
            [
                .text(scope.cacheNamespace), .text(scope.serverIdentity), .text(scope.userID),
                .date(Date()),
            ]
        )
        try database.execute(
            "INSERT OR IGNORE INTO sync_state(scope, is_paused) VALUES(?, 0)",
            [.text(scope.cacheNamespace)]
        )
        try database.execute("""
        INSERT OR IGNORE INTO cache.scopes(scope,server_identity,user_id,created_at)
        VALUES(?,?,?,?)
        """, [.text(scope.cacheNamespace), .text(scope.serverIdentity), .text(scope.userID), .date(.now)])
        try database.execute("INSERT OR IGNORE INTO cache.cache_state(scope) VALUES(?)", [.text(scope.cacheNamespace)])
    }

    private func pruneCanonicalAssets(scope: MediaAccountScope, database: SQLiteConnection) throws {
        // Membership ownership, not timeline visibility, determines lifetime.
        // New collection tables must join this policy before they are shipped.
        try database.execute("""
        DELETE FROM catalog_assets WHERE scope=?
          AND NOT EXISTS(SELECT 1 FROM album_assets m
                         WHERE m.scope=catalog_assets.scope AND m.asset_id=catalog_assets.asset_id)
          AND NOT EXISTS(SELECT 1 FROM library_assets m
                         WHERE m.scope=catalog_assets.scope AND m.asset_id=catalog_assets.asset_id)
          AND NOT EXISTS(SELECT 1 FROM assets a JOIN sync_state s
                         ON s.scope=a.scope AND s.accepted_generation=a.generation
                         WHERE a.scope=catalog_assets.scope AND a.asset_id=catalog_assets.asset_id AND a.tombstone=0)
        """, [.text(scope.cacheNamespace)])
    }

    private func requireBuildingGeneration(
        _ generation: Int64,
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws {
        let state = try database.scalarText(
            "SELECT state FROM generations WHERE scope = ? AND generation = ?",
            [.text(scope.cacheNamespace), .int64(generation)]
        )
        guard state == "building" else {
            throw LibraryIndexStoreError.invalidGeneration(generation)
        }
    }

    private func intern(
        _ value: String?,
        kind: String,
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws -> Int64? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        try database.execute(
            "INSERT OR IGNORE INTO cache.asset_detail_strings(scope, kind, value) VALUES(?, ?, ?)",
            [.text(scope.cacheNamespace), .text(kind), .text(value)]
        )
        return try database.scalarInt64(
            "SELECT id FROM cache.asset_detail_strings WHERE scope = ? AND kind = ? AND value = ?",
            [.text(scope.cacheNamespace), .text(kind), .text(value)]
        )
    }

    private func pruneUnusedDetailStrings(
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws {
        try database.execute(
            """
            DELETE FROM cache.asset_detail_strings
            WHERE scope = ? AND id NOT IN (
                SELECT mime_type_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT camera_make_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT camera_model_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT lens_model_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT exposure_time_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT city_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT state_id FROM cache.asset_details WHERE scope = ?
                UNION SELECT country_id FROM cache.asset_details WHERE scope = ?
            )
            """,
            Array(repeating: .text(scope.cacheNamespace), count: 9)
        )
    }

    private func readAssets(
        scope: MediaAccountScope,
        generation: Int64,
        database: SQLiteConnection,
        openingLimit: Int? = nil,
        videosOnly: Bool = false
    ) throws -> [LibraryIndexAssetRecord] {
        let source = openingLimit == nil ? "assets" : "assets INDEXED BY assets_scope_day"
        let kindFilter = videosOnly ? "AND kind = 'video'" : ""
        let order = openingLimit == nil
            ? "ORDER BY captured_at ASC, asset_id ASC"
            : "AND visibility = 'timeline' AND is_trashed = 0 \(kindFilter) ORDER BY day_key DESC, captured_at DESC, asset_id DESC LIMIT ?"
        let arguments: [SQLiteValue] = [.text(scope.cacheNamespace), .int64(generation)] + (openingLimit.map { [.int($0)] } ?? [])
        return try database.query(
            """
            SELECT asset_id, owner_id, kind, live_photo_video_id, captured_at,
                   uploaded_at, updated_at, checksum, width, height, aspect_ratio,
                   duration_ms, is_favorite, visibility, is_trashed, is_offline,
                   bucket_key, day_key, week_key, month_key, year_key,
                   local_offset_hours, stack_id, stack_asset_count, projection_type, thumbhash
            FROM \(source)
            WHERE scope = ? AND generation = ? AND tombstone = 0
            \(order)
            """,
            arguments
        ) { row in
            LibraryIndexAssetRecord(
                id: row.text(0), ownerID: row.text(1),
                kind: LibraryIndexAssetKind(rawValue: row.text(2)) ?? .other,
                livePhotoVideoID: row.optionalText(3), capturedAt: row.date(4),
                uploadedAt: row.date(5), updatedAt: row.date(6), checksum: row.optionalText(7),
                width: row.optionalInt(8), height: row.optionalInt(9), aspectRatio: row.double(10),
                durationMilliseconds: row.optionalInt(11), isFavorite: row.bool(12),
                visibility: row.text(13), isTrashed: row.bool(14), isOffline: row.bool(15),
                bucketKey: row.text(16), dayKey: row.text(17), weekKey: row.text(18),
                monthKey: row.text(19), yearKey: row.text(20),
                localOffsetHours: row.double(21), stackID: row.optionalText(22),
                stackAssetCount: row.optionalInt(23), projectionType: row.optionalText(24),
                thumbhash: row.optionalText(25)
            )
        }
    }

    private func readGroups(
        scope: MediaAccountScope,
        generation: Int64,
        database: SQLiteConnection
    ) throws -> [LibraryIndexGroupRecord] {
        try database.query(
            """
            SELECT media_scope, level, group_key, interval_start, interval_end,
                   asset_count, owning_buckets, cover_asset_ids, mosaic_seed
            FROM grouped_catalogs
            WHERE scope = ? AND generation = ?
            ORDER BY interval_start ASC, group_key ASC
            """,
            [.text(scope.cacheNamespace), .int64(generation)]
        ) { row in
            try LibraryIndexGroupRecord(
                mediaScope: LibraryIndexMediaScope(rawValue: row.text(0)) ?? .photos,
                level: row.text(1), key: row.text(2), intervalStart: row.date(3),
                intervalEnd: row.date(4), assetCount: row.int(5),
                owningBucketKeys: Self.decode([String].self, from: row.text(6)),
                coverAssetIDs: Self.decode([String].self, from: row.text(7)),
                mosaicSeed: UInt64(row.text(8)) ?? 0
            )
        }
    }

    private func readDerivatives(
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws -> [LibraryIndexDerivativeRecord] {
        try database.query(
            """
            SELECT asset_id, derivative, pixel_width, pixel_height, source_revision,
                   relative_file_key, byte_count, digest, is_verified,
                   last_accessed_at, completed_at
            FROM cache.derivatives WHERE scope = ?
            ORDER BY asset_id, derivative, pixel_width, pixel_height
            """,
            [.text(scope.cacheNamespace)],
            map: Self.derivativeRecord
        )
    }

    private static func derivativeRecord(_ row: SQLiteRow) -> LibraryIndexDerivativeRecord {
        let width = row.int(2)
        let height = row.int(3)
        return LibraryIndexDerivativeRecord(
            assetID: row.text(0),
            derivative: MediaDerivative(rawValue: row.text(1)) ?? .thumbnail,
            pixelSize: width > 0 && height > 0 ? .init(width: width, height: height) : nil,
            sourceRevision: row.text(4), relativeFileKey: row.text(5),
            byteCount: row.int64(6), digest: row.text(7), isVerified: row.bool(8),
            lastAccessedAt: row.date(9), completedAt: row.date(10)
        )
    }

    private func readSyncState(
        scope: MediaAccountScope,
        database: SQLiteConnection
    ) throws -> LibraryIndexSyncState {
        try database.queryOne(
            """
            SELECT accepted_generation, last_watermark, historical_cursor,
                   is_paused, expected_asset_count, last_error,
                   (SELECT COUNT(*) FROM assets
                    WHERE scope = ? AND generation = sync_state.accepted_generation AND tombstone = 0),
                   last_index_sync_at, (SELECT last_cache_sync_at FROM cache.cache_state c WHERE c.scope=sync_state.scope)
            FROM sync_state WHERE scope = ?
            """,
            [.text(scope.cacheNamespace), .text(scope.cacheNamespace)]
        ) { row in
            LibraryIndexSyncState(
                acceptedGeneration: row.optionalInt64(0),
                lastSuccessfulWatermark: row.optionalDate(1),
                lastIndexSyncAt: row.optionalDate(7),
                lastCacheSyncAt: row.optionalDate(8),
                historicalCursor: row.optionalText(2), isPaused: row.bool(3),
                expectedAssetCount: row.optionalInt(4), indexedAssetCount: row.int(6),
                lastError: row.optionalText(5)
            )
        } ?? .init(
            acceptedGeneration: nil, lastSuccessfulWatermark: nil,
            lastIndexSyncAt: nil, lastCacheSyncAt: nil,
            historicalCursor: nil, isPaused: false, expectedAssetCount: nil,
            indexedAssetCount: 0, lastError: nil
        )
    }

    private static func encode(_ value: some Encodable) throws -> String {
        try String(decoding: JSONEncoder().encode(value), as: UTF8.self)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from value: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(value.utf8))
    }
}

nonisolated enum LibraryIndexStoreError: LocalizedError, Equatable, Sendable {
    case sqlite(code: Int32, message: String)
    case unsupportedSchema(Int)
    case invalidGeneration(Int64)

    var errorDescription: String? {
        switch self {
        case let .sqlite(code, message): "Library index database error \(code): \(message)"
        case let .unsupportedSchema(version): "Local library schema \(version) is unsupported by this test build. Reset local app data before using this build."
        case let .invalidGeneration(generation): "Library index generation \(generation) is not writable."
        }
    }
}

private final nonisolated class SQLiteConnection {
    private var handle: OpaquePointer?

    init(url: URL) throws {
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let error = Self.error(handle)
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 5000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute("PRAGMA foreign_keys = ON")
    }

    deinit {
        sqlite3_close(handle)
    }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        try statement.bind(values)
        while true {
            switch sqlite3_step(statement.handle) {
            case SQLITE_ROW:
                continue
            case SQLITE_DONE:
                return
            default:
                throw Self.error(handle)
            }
        }
    }

    func scalarInt64(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64? {
        let matches: [Int64?] = try query(sql, values) { $0.optionalInt64(0) }
        return matches.first ?? nil
    }

    func scalarText(_ sql: String, _ values: [SQLiteValue] = []) throws -> String? {
        let matches: [String?] = try query(sql, values) { $0.optionalText(0) }
        return matches.first ?? nil
    }

    func query<T>(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        map: (SQLiteRow) throws -> T
    ) throws -> [T] {
        let statement = try prepare(sql)
        try statement.bind(values)
        var output: [T] = []
        while true {
            switch sqlite3_step(statement.handle) {
            case SQLITE_ROW:
                try output.append(map(SQLiteRow(handle: statement.handle)))
            case SQLITE_DONE:
                return output
            default:
                throw Self.error(handle)
            }
        }
    }

    func queryOne<T>(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        map: (SQLiteRow) throws -> T
    ) throws -> T? {
        try query(sql, values, map: map).first
    }

    func transaction(_ operation: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try operation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw Self.error(handle) }
        return SQLiteStatement(handle: statement, database: handle)
    }

    private static func error(_ handle: OpaquePointer?) -> LibraryIndexStoreError {
        let code = sqlite3_errcode(handle)
        let message = sqlite3_errmsg(handle).map(String.init(cString:)) ?? "Unknown SQLite error"
        return .sqlite(code: code, message: message)
    }
}

private final nonisolated class SQLiteStatement {
    let handle: OpaquePointer
    private let database: OpaquePointer?

    init(handle: OpaquePointer, database: OpaquePointer?) {
        self.handle = handle
        self.database = database
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ values: [SQLiteValue]) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32 = switch value {
            case .null:
                sqlite3_bind_null(handle, index)
            case let .int64(value):
                sqlite3_bind_int64(handle, index, value)
            case let .double(value):
                sqlite3_bind_double(handle, index, value)
            case let .text(value):
                sqlite3_bind_text(handle, index, value, -1, sqliteTransient)
            }
            guard result == SQLITE_OK else {
                let message = sqlite3_errmsg(database).map(String.init(cString:)) ?? "Binding failed"
                throw LibraryIndexStoreError.sqlite(code: result, message: message)
            }
        }
    }
}

private nonisolated struct SQLiteRow {
    let handle: OpaquePointer

    func text(_ index: Int32) -> String {
        optionalText(index) ?? ""
    }

    func optionalText(_ index: Int32) -> String? {
        guard sqlite3_column_type(handle, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(handle, index)
        else { return nil }
        return String(cString: pointer)
    }

    func int(_ index: Int32) -> Int {
        Int(sqlite3_column_int64(handle, index))
    }

    func optionalInt(_ index: Int32) -> Int? {
        optionalInt64(index).map(Int.init)
    }

    func int64(_ index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    func optionalInt64(_ index: Int32) -> Int64? {
        sqlite3_column_type(handle, index) == SQLITE_NULL ? nil : int64(index)
    }

    func double(_ index: Int32) -> Double {
        sqlite3_column_double(handle, index)
    }

    func bool(_ index: Int32) -> Bool {
        int(index) != 0
    }

    func date(_ index: Int32) -> Date {
        Date(timeIntervalSince1970: double(index))
    }

    func optionalDate(_ index: Int32) -> Date? {
        sqlite3_column_type(handle, index) == SQLITE_NULL ? nil : date(index)
    }

    func optionalDouble(_ index: Int32) -> Double? {
        sqlite3_column_type(handle, index) == SQLITE_NULL ? nil : double(index)
    }
}

private nonisolated enum SQLiteValue {
    case null
    case int64(Int64)
    case double(Double)
    case text(String)

    static func int(_ value: Int) -> Self {
        .int64(Int64(value))
    }

    static func bool(_ value: Bool) -> Self {
        .int64(value ? 1 : 0)
    }

    static func date(_ value: Date) -> Self {
        .double(value.timeIntervalSince1970)
    }

    static func optionalDate(_ value: Date?) -> Self {
        value.map(date) ?? .null
    }

    static func optionalText(_ value: String?) -> Self {
        value.map(text) ?? .null
    }

    static func optionalInt(_ value: Int?) -> Self {
        value.map(int) ?? .null
    }

    static func optionalInt64(_ value: Int64?) -> Self {
        value.map(int64) ?? .null
    }

    static func optionalDouble(_ value: Double?) -> Self {
        value.map(double) ?? .null
    }
}

private nonisolated let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
