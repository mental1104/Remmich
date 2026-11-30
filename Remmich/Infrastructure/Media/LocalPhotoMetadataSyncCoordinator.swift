import Foundation

/// 已接受字典的会话绑定检查点；不保存凭据，不参与备份完成判定。
nonisolated struct LocalPhotoMetadataSyncCursor: Codable, Equatable, Sendable {
    var dictionaryVersion = 2
    let snapshotID: UUID
    let sessionProof: String
    let previousAcks: [String]
    let appliedAcks: [String]
}

/// 串行维护完整身份字典及其官方ACK；展示匹配和旧备份入口共享同一新鲜字典，禁止消费裸增量。
actor LocalPhotoMetadataSyncCoordinator {
    static let shared = LocalPhotoMetadataSyncCoordinator()
    private struct Operation: Sendable {
        let id: UUID
        let key: String
        let task: Task<LocalPhotoDisplayMetadataSnapshot, Error>
    }

    private var operations: [String: Operation] = [:]

    /// scope/permit固定账户与撤销边界；同通道并发读取合并，不同通道等待前一事务退休。
    func snapshot(client: LibraryMutationClient, scope: MediaAccountScope,
                  store: LocalPhotoDisplayReconciliationStore, permit: LocalMediaSavePermit,
                  progress: @escaping @Sendable (Int, Int) async throws -> Void) async throws -> LocalPhotoDisplayMetadataSnapshot
    {
        let namespace = scope.cacheNamespace
        let key = client.metadataSessionProof + "|" + client.metadataChannelID.uuidString
        while let existing = operations[namespace] {
            do {
                let result = try await withTaskCancellationHandler {
                    try await existing.task.value
                } onCancel: { existing.task.cancel() }
                if existing.key == key {
                    try client.requireMetadataSyncCurrent()
                    try Task.checkCancellation()
                    return result
                }
            } catch {
                if existing.key == key {
                    throw error
                }
            }
            if operations[namespace]?.id == existing.id {
                operations[namespace] = nil
            }
        }
        let id = UUID()
        let task = Task { try await self.refresh(client: client, scope: scope, store: store, permit: permit, progress: progress) }
        operations[namespace] = Operation(id: id, key: key, task: task)
        defer {
            if operations[namespace]?.id == id {
                operations[namespace] = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    /// 先补发已落盘而网络结果不明的ACK，再开始增量；未知服务端检查点一律拒绝，绝不reset其他会话状态。
    private func refresh(client: LibraryMutationClient, scope: MediaAccountScope,
                         store: LocalPhotoDisplayReconciliationStore, permit: LocalMediaSavePermit,
                         progress: @escaping @Sendable (Int, Int) async throws -> Void) async throws -> LocalPhotoDisplayMetadataSnapshot
    {
        try client.requireMetadataSyncCurrent()
        let before = try await store.metadataSnapshot(scope: scope)
        let cursor = try await store.metadataSyncCursor(scope: scope)
        var remote = try await client.metadataAcknowledgements()
        let delta: Bool
        if let cursor, cursor.dictionaryVersion == 2, cursor.sessionProof == client.metadataSessionProof,
           cursor.snapshotID == before?.id
        {
            guard remote == cursor.appliedAcks || remote == cursor.previousAcks else { throw LocalPhotoDisplayIdentityStreamError.metadataCheckpointExists }
            if remote != cursor.appliedAcks {
                try await client.sendMetadataAcknowledgements(cursor.appliedAcks)
                remote = try await client.metadataAcknowledgements()
                guard remote == cursor.appliedAcks else { throw LocalPhotoDisplayIdentityStreamError.invalidAckResponse }
            }
            delta = true
        } else {
            // 新会话只有在远端无metadata检查点时才允许全量建基线；不能清除别的消费者进度。
            guard remote.isEmpty else { throw LocalPhotoDisplayIdentityStreamError.metadataCheckpointExists }
            delta = false
        }
        try client.requireMetadataSyncCurrent()
        let snapshotID: UUID = if delta, let before {
            try await store.beginMetadataDelta(base: before.id, scope: scope, permit: permit)
        } else {
            try await store.beginMetadataReplay(scope: scope, permit: permit)
        }
        let receipt = try await client.readPhotoIdentityStream(onBatch: { events in
            guard try await store.stageMetadata(events, snapshotID: snapshotID, scope: scope, permit: permit) else { throw CancellationError() }
        }, onProgress: { raw, recognized in
            guard try await store.recordMetadataProgress(rawRowCount: raw, recognizedEventCount: recognized,
                                                         snapshotID: snapshotID, scope: scope, permit: permit) else { throw CancellationError() }
            try await progress(raw, recognized)
        })
        try client.requireMetadataSyncCurrent()
        var next = Dictionary(uniqueKeysWithValues: remote.map { ($0.components(separatedBy: "|")[0], $0) })
        for ack in receipt.entityAcks ?? [] {
            next[ack.components(separatedBy: "|")[0]] = ack
        }
        // 官方完成检查点还承担删除审计保留期的过期检测，必须与已落盘字典一起推进。
        next["SyncCompleteV1"] = receipt.completeAck
        let applied = next.values.sorted()
        let pending = LocalPhotoMetadataSyncCursor(snapshotID: snapshotID, sessionProof: client.metadataSessionProof,
                                                   previousAcks: remote, appliedAcks: applied)
        var accepted = try await store.completeMetadataSnapshot(snapshotID: snapshotID, receipt: receipt, scope: scope,
                                                                permit: permit, cursor: pending, delta: delta)
        // 只有完整本地事务成功后才允许推进服务器；失败保留pending，下一次从已接受字典安全补发。
        try client.requireMetadataSyncCurrent()
        if applied != remote {
            do {
                try await client.sendMetadataAcknowledgements(applied)
            } catch {
                // 字典已提交，网络失败不能回滚有效本机证据；冷恢复先重发持久outbox。
                try client.requireMetadataSyncCurrent()
                try Task.checkCancellation()
                accepted.pendingServerAcknowledgement = true
            }
        }
        return accepted
    }
}
