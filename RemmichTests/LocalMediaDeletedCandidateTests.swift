import Foundation
import Testing
@testable import Remmich

/// 两个本机项目穿过真实Controller和原子JSON；仅系统清单/字节/只读远端被替换，不访问照片或上传。
@Suite("Deleted local-match candidates")
@MainActor struct LocalMediaDeletedCandidateTests {
    /// path选择metadata或checksum；首项确定404须撤销旧ID，第二项仍确认，完整结果真实落盘。
    @Test(arguments: ["metadata", "checksum"])
    func missingFirstCandidateContinuesAndPersistsSecond(_ path: String) async throws {
        let fixture = try await deletedCandidateFixture(path: path)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let operation = try #require(fixture.controller.scan(using: fixture.manager))
        await operation.value
        let second = try #require(fixture.controller.association(assetID: deletedSecondID.uuidString, revision: deletedRevision))
        #expect(second.localIdentity == fixture.snapshots[1].identity)
        #expect(second.source == (path == "metadata" ? .mobileMetadata : .checksum))
        #expect(fixture.controller.association(assetID: deletedFirstID.uuidString, revision: deletedRevision) == nil)
        #expect(fixture.controller.total == 2 && fixture.controller.scanned == 2 && fixture.controller.unmatched == 1)
        #expect(fixture.controller.metadataMatches == (path == "metadata" ? 1 : 0))
        #expect(fixture.controller.checksumMatches == (path == "checksum" ? 1 : 0) && fixture.controller.metadataFailures == 0)
        #expect(fixture.controller.status.contains("已完成") && !fixture.controller.running)
        let persisted = try await fixture.store.load(scope: fixture.scope)
        #expect(persisted?.enabled == true && persisted?.associations == [second])
        let calls = await fixture.remote.assetCalls
        let lookups = await fixture.remote.lookupCalls
        #expect(calls == [deletedFirstID, deletedSecondID] && lookups == (path == "checksum" ? 1 : 0))
        #expect(fixture.checksum.localIDs == (path == "metadata" ? ["synthetic-first"] : ["synthetic-first", "synthetic-second"]))
        #expect(fixture.manager.revision == 0 && !fixture.manager.busy)
    }

    /// metadata候选删除不否定独立本机字节；相同源可通过官方查重找到另一有效副本，同时继续第二项。
    @Test func deletedMetadataCanFindAnotherChecksumCopy() async throws {
        let fixture = try await deletedCandidateFixture(path: "metadata", recoverCopy: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let operation = try #require(fixture.controller.scan(using: fixture.manager))
        await operation.value
        let copy = try #require(fixture.controller.association(assetID: deletedCopyID.uuidString, revision: deletedRevision))
        let second = try #require(fixture.controller.association(assetID: deletedSecondID.uuidString, revision: deletedRevision))
        #expect(copy.source == .checksum && copy.localIdentity == fixture.snapshots[0].identity)
        #expect(second.source == .mobileMetadata && fixture.controller.metadataMatches == 1 && fixture.controller.checksumMatches == 1)
        #expect(fixture.controller.scanned == 2 && fixture.controller.total == 2 && fixture.controller.unmatched == 0)
        #expect(fixture.controller.association(assetID: deletedFirstID.uuidString, revision: deletedRevision) == nil)
        let persisted = try await fixture.store.load(scope: fixture.scope)
        #expect(Set(persisted?.associations.map(\.remoteID) ?? []) == [deletedSecondID, deletedCopyID])
        let calls = await fixture.remote.assetCalls
        #expect(calls == [deletedFirstID, deletedSecondID, deletedCopyID])
        #expect(fixture.checksum.localIDs == ["synthetic-first"] && fixture.controller.metadataFailures == 0)
        #expect(fixture.manager.revision == 0 && !fixture.manager.busy)
    }

    /// path/failure只控制首项fresh错误；非404和取消必须中止，不查第二项、不删旧ID、不保存虚假成功。
    @Test(arguments: ["metadata", "checksum"], DeletedFreshFailure.stoppingCases)
    func non404NeverDowngradesOrContinues(_ path: String, _ failure: DeletedFreshFailure) async throws {
        let fixture = try await deletedCandidateFixture(path: path, failure: failure)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let revision = fixture.controller.revision
        let operation = try #require(fixture.controller.scan(using: fixture.manager))
        await operation.value
        #expect(fixture.controller.association(assetID: deletedFirstID.uuidString, revision: deletedRevision) == fixture.seed)
        #expect(fixture.controller.association(assetID: deletedSecondID.uuidString, revision: deletedRevision) == nil)
        #expect(fixture.controller.total == 2 && fixture.controller.scanned == (path == "metadata" ? 0 : 2))
        #expect(fixture.controller.unmatched == 0 && fixture.controller.metadataFailures == 0 && fixture.controller.revision == revision)
        #expect(fixture.controller.status.contains(failure == .cancelled ? "已停止" : "未完成") && !fixture.controller.running)
        let persisted = try await fixture.store.load(scope: fixture.scope)
        #expect(persisted?.associations == [fixture.seed])
        let calls = await fixture.remote.assetCalls
        #expect(calls == [deletedFirstID])
        #expect(fixture.checksum.localIDs == (path == "metadata" ? [] : ["synthetic-first", "synthetic-second"]))
        #expect(fixture.manager.revision == 0 && !fixture.manager.busy)
    }

    /// path/action指定在fresh在途时撤销Task/账号/授权；迟到404先验context，不得删除旧ID后继续hash或第二项。
    @Test(.timeLimit(.minutes(1)), arguments: ["metadata", "checksum"], ["cancel", "account", "permission"])
    func retirementIsCheckedBeforeInterpreting404(_ path: String, _ action: String) async throws {
        let fixture = try await deletedCandidateFixture(path: path, holdFirst: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await withTaskCancellationHandler {
            let revision = fixture.controller.revision
            let operation = try #require(fixture.controller.scan(using: fixture.manager))
            // 业务若在fresh之前失败也唤醒观察门；测试失败/超时另外释放响应，不把CI永久悬挂。
            let completion = Task { await operation.value; await fixture.remote.scanFinished() }
            let started = await fixture.remote.waitForFirstAsset()
            #expect(started)
            if action == "cancel" {
                fixture.controller.cancel()
            } else if action == "account" {
                let session = deletedSession(owner: "22222222-2222-4222-8222-222222222222")
                fixture.manager.configure(session: session, endpoint: session.apiURL)
            } else {
                fixture.inventory.authorization = .denied
            }
            await fixture.remote.releaseFirstAsset()
            await completion.value
            #expect(fixture.controller.revision == revision && fixture.controller.unmatched == 0 && !fixture.controller.running)
            #expect(fixture.controller.association(assetID: deletedSecondID.uuidString, revision: deletedRevision) == nil)
            if action == "cancel" {
                #expect(fixture.controller.association(assetID: deletedFirstID.uuidString, revision: deletedRevision) == fixture.seed)
            }
            let persisted = try await fixture.store.load(scope: fixture.scope)
            #expect(persisted?.associations == [fixture.seed])
            let calls = await fixture.remote.assetCalls
            #expect(calls == [deletedFirstID])
            #expect(fixture.checksum.localIDs == (path == "metadata" ? [] : ["synthetic-first", "synthetic-second"]))
            #expect(fixture.manager.revision == 0 && !fixture.manager.busy)
        } onCancel: {
            Task { @MainActor in fixture.controller.cancel(); await fixture.remote.stop() }
        }
        await fixture.remote.stop()
    }
}

/// 稳定合成fresh错误；只有typed HTTP404可表示删除，其他错误保留原来显式中止行为。
nonisolated enum DeletedFreshFailure: String, CaseIterable, Sendable {
    case missing, unauthorized, forbidden, invalidRequest, server, unavailable, network, malformed, cancelled, changedAccount, other404
    static let stoppingCases = allCases.filter { $0 != .missing }

    /// 返回实际Controller必须判断的Error，不在替身中把网络/权限错误预先改成404或nil。
    var error: any Error {
        switch self {
        case .missing: LibraryWriteError.http(404)
        case .unauthorized: LibraryWriteError.http(401)
        case .forbidden: LibraryWriteError.http(403)
        case .invalidRequest: LibraryWriteError.http(400)
        case .server: LibraryWriteError.http(500)
        case .unavailable: LibraryWriteError.http(503)
        case .network: URLError(.timedOut)
        case .malformed: LibraryWriteError.malformedResponse
        case .cancelled: CancellationError()
        case .changedAccount: LibraryWriteError.changedAccount
        case .other404: NSError(domain: "SyntheticNonHTTP", code: 404)
        }
    }
}

private nonisolated let deletedFirstID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1")!
private nonisolated let deletedSecondID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2")!
private nonisolated let deletedCopyID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3")!
private nonisolated let deletedOwnerID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
private nonisolated let deletedRevision = Date(timeIntervalSince1970: 100.123)

/// path设置两条完整系统观察；通过真实离线冷恢复载入旧ID，然后连同scope在线刷新，避免直接改Controller私有状态。
@MainActor private func deletedCandidateFixture(path: String, failure: DeletedFreshFailure = .missing,
                                                recoverCopy: Bool = false, holdFirst: Bool = false) async throws -> DeletedCandidateFixture
{
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DeletedCandidate-\(UUID())", isDirectory: true)
    do {
        let session = deletedSession(); let scope = MediaAccountScope(session: session)
        let manager = LibraryManagementController(); manager.configure(session: session, endpoint: nil)
        let snapshots = [deletedSnapshot(first: true, cloud: path == "metadata"), deletedSnapshot(first: false, cloud: path == "metadata")]
        let inventory = DeletedInventory(ids: snapshots.map(\.identity.localIdentifier))
        let metadata = DeletedMetadata(snapshots)
        let checksum = DeletedChecksum(provideProofs: path == "checksum" || recoverCopy)
        let remote = try DeletedRemote(failure: failure, recoverCopy: recoverCopy, holdFirst: holdFirst)
        let store = LocalMediaAssociationStore(directory: directory)
        let seed = LocalMediaAssociation(remoteID: deletedFirstID, remoteRevision: deletedRevision, localIdentity: snapshots[0].identity,
                                         checksum: deletedChecksum(first: true), source: path == "metadata" ? .mobileMetadata : .checksum)
        let saved = try await store.save(.init(scope: scope, enabled: true, access: .full, associations: [seed]), scope: scope, permit: LocalMediaSavePermit())
        try #require(saved)
        let controller = LocalMediaMatchController(inventory: inventory, metadata: metadata, checksum: checksum, remote: remote, persistence: store, observeChanges: false)
        let restored = try #require(controller.restoreAndRefresh(using: manager, scope: scope))
        await restored.value
        try #require(controller.association(assetID: deletedFirstID.uuidString, revision: deletedRevision) == seed)
        manager.configure(session: session, endpoint: session.apiURL)
        controller.configure(using: manager, scope: scope)
        return .init(directory: directory, controller: controller, manager: manager, scope: scope, store: store, seed: seed,
                     snapshots: snapshots, inventory: inventory, checksum: checksum, remote: remote)
    } catch {
        try? FileManager.default.removeItem(at: directory); throw error
    }
}

/// 仅聚合本例真实Controller/存储与合成来源，不模拟统计或持久结果。
@MainActor private struct DeletedCandidateFixture {
    let directory: URL
    let controller: LocalMediaMatchController
    let manager: LibraryManagementController
    let scope: MediaAccountScope
    let store: LocalMediaAssociationStore
    let seed: LocalMediaAssociation
    let snapshots: [LocalPhotoSnapshot]
    let inventory: DeletedInventory
    let checksum: DeletedChecksum
    let remote: DeletedRemote
}

/// owner只能是本例合成UUID；默认endpoint不会接真实网络，所有读取通过独立remote边界。
private nonisolated func deletedSession(owner: String = deletedOwnerID.uuidString) -> AccountSession {
    .init(apiURL: URL(string: "https://deleted-candidate.invalid/api")!, accessToken: "synthetic-no-network", userID: owner,
          userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false, serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
}

/// first区分两个真实待扫描位置；cloud仅用于metadata路径，时间和唯一公开资源满足当前领域门禁。
private nonisolated func deletedSnapshot(first: Bool, cloud: Bool) -> LocalPhotoSnapshot {
    .init(identity: .init(localIdentifier: first ? "synthetic-first" : "synthetic-second", modificationDate: Date(timeIntervalSince1970: 15), mediaKind: .image),
          creationDate: Date(timeIntervalSince1970: 10), adjustmentTime: nil, hasAdjustments: false, latitude: nil, longitude: nil,
          pixelWidth: 64, pixelHeight: 48, duration: 0, mediaSubtypes: 0,
          resources: [.init(type: 1, role: .originalPhoto, originalFilename: "synthetic.jpg", uniformTypeIdentifier: "public.jpeg", pixelWidth: 64, pixelHeight: 48)],
          cloudIdentity: cloud ? .resolved(first ? "synthetic-cloud-first" : "synthetic-cloud-second") : .unavailable)
}

/// 两个合成digest来源互不相同；只替换字节系统边界，不声称实际PhotoKit或SHA1算法在本测试中执行。
private nonisolated func deletedChecksum(first: Bool) -> String {
    Data(repeating: first ? 0xAA : 0xBB, count: 20).base64EncodedString()
}

/// id/checksum控制独立fresh响应，全部其他状态均明确属于同owner的在线未编辑IMAGE。
private nonisolated func deletedAsset(id: UUID, first: Bool) -> LocalMediaRemoteAsset {
    .init(id: id, ownerId: deletedOwnerID, type: "IMAGE", isTrashed: false, isOffline: false, isEdited: false,
          checksum: deletedChecksum(first: first), updatedAt: deletedRevision)
}

/// 有限两项Photos清单与已有授权；更改authorization只模拟系统撤销，不调用任何系统权限对话。
@MainActor private final class DeletedInventory: LocalPhotoInventoryReading {
    var authorization = LocalPhotoLibraryAccess.full
    private let ids: [String]
    /// ids固定顺序，首项不能因404导致第二项丢失。
    init(ids: [String]) {
        self.ids = ids
    }

    /// 显式scan允许此窄调用，结果来自本例状态。
    func requestAuthorization() async -> LocalPhotoLibraryAccess {
        authorization
    }

    /// validateContext仍由真实Controller执行，未修正或过滤输入。
    func localIdentifiers(validateContext: @MainActor () throws -> Void) async throws -> [String] {
        try validateContext(); return ids
    }
}

/// 系统metadata观察只按请求顺序返回两份固定完整值，不在fixture内作候选确认。
@MainActor private struct DeletedMetadata: LocalPhotoMetadataReading {
    let snapshotsByID: [String: LocalPhotoSnapshot]
    /// snapshots来自本例两项目清单，键唯一。
    init(_ snapshots: [LocalPhotoSnapshot]) {
        snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.identity.localIdentifier, $0) })
    }

    /// localIdentifiers是产品实际batch；validateContext保持真实账号/Task/权限门禁。
    func snapshots(for localIdentifiers: [String], validateContext: @MainActor () throws -> Void) async throws -> [LocalPhotoSnapshot] {
        try validateContext(); return localIdentifiers.compactMap { snapshotsByID[$0] }
    }
}

/// 只替换本机字节来源，记录实际fallback顺序，proof仍经过生产领域构造器验证current资源。
@MainActor private final class DeletedChecksum: LocalPhotoChecksumReading {
    private let provideProofs: Bool
    private(set) var localIDs: [String] = []
    /// false表示本地字节不足，此时Controller必须正常统计unmatched而不能上传。
    init(provideProofs: Bool) {
        self.provideProofs = provideProofs
    }

    /// expected由真实Controller传入，validateContext失败不能被fixture转成不足。
    func checksum(for expected: LocalPhotoSnapshot, validateContext: @MainActor () throws -> Void) async throws -> LocalPhotoChecksumOutcome {
        try validateContext(); localIDs.append(expected.identity.localIdentifier)
        guard provideProofs else { return .insufficient(.notLocallyAvailable) }
        let source = expected.withCloudIdentity(.unavailable)
        let resource = LocalPhotoChecksumResource(descriptor: source.resources[0], format: .image)
        let digest = try LocalPhotoByteDigest(sha1Hex: String(repeating: expected.identity.localIdentifier == "synthetic-first" ? "aa" : "bb", count: 20), byteCount: 5)
        return try .verified(.init(asset: .init(snapshot: source, resources: [resource]), resource: resource, digest: digest))
    }
}

/// 远端替身只有三条只读合同；404可迟到，故意不替Controller预先检查取消或过滤已删除候选。
private actor DeletedRemote: LocalMediaMatchingReading {
    private let records: [LocalMediaRemoteMetadataRecord]
    private let failure: DeletedFreshFailure
    private let recoverCopy: Bool
    private let holdFirst: Bool
    private var firstStarted = false
    private var finished = false
    private var released = false
    private var held: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Bool, Never>?
    private(set) var assetCalls: [UUID] = []
    private(set) var lookupCalls = 0

    /// failure仅用于首项fresh；recoverCopy让独立hash找到新ID，holdFirst控制真实await而不是固定sleep。
    init(failure: DeletedFreshFailure, recoverCopy: Bool, holdFirst: Bool) throws {
        self.failure = failure; self.recoverCopy = recoverCopy; self.holdFirst = holdFirst
        records = try [(deletedFirstID, "synthetic-cloud-first"), (deletedSecondID, "synthetic-cloud-second")].map { id, cloud in
            try .init(assetID: id, value: JSONSerialization.data(withJSONObject: ["iCloudId": cloud, "createdAt": "1970-01-01T00:00:10Z"]))
        }
    }

    /// cloudIDs保持完整标识，仅返回匹配本例请求的元数据记录；没有media请求或持久写入入口。
    func localMediaMetadata(cloudIDs: Set<String>) async throws -> [LocalMediaRemoteMetadataRecord] {
        guard cloudIDs == ["synthetic-cloud-first", "synthetic-cloud-second"] else { throw LocalMediaMetadataError.invalidBatch }
        return records
    }

    /// id必须来自本例候选；首项等待释放后抛出原始错误，第二项/副本返回独立完整fresh响应。
    func localMediaAsset(_ id: String) async throws -> LocalMediaRemoteAsset {
        guard let id = UUID(uuidString: id) else { throw LocalMediaMetadataError.invalidMetadata }
        assetCalls.append(id)
        if id == deletedFirstID {
            firstStarted = true; observer?.resume(returning: true); observer = nil
            if holdFirst, !released {
                await withCheckedContinuation { held = $0 }
            }
            throw failure.error
        }
        if id == deletedSecondID {
            return deletedAsset(id: id, first: false)
        }
        if recoverCopy, id == deletedCopyID {
            return deletedAsset(id: id, first: true)
        }
        throw LocalMediaMetadataError.invalidMetadata
    }

    /// queries保留产品随机nonce；只按两个合成摘要查找，任何未知摘要作为坏协议中止，绝不上传。
    func lookupLocalMediaChecksums(_ queries: [LocalMediaChecksumQuery]) async throws -> [LocalMediaChecksumLookup] {
        lookupCalls += 1
        return try queries.map { query in
            let remoteID: UUID
            if query.digest.sha1Hex == String(repeating: "aa", count: 20) {
                remoteID = recoverCopy ? deletedCopyID : deletedFirstID
            } else if query.digest.sha1Hex == String(repeating: "bb", count: 20) {
                remoteID = deletedSecondID
            } else {
                throw LocalMediaMetadataError.invalidMetadata
            }
            return .init(id: query.id, outcome: .existing(remoteID))
        }
    }

    /// 业务尚未到达fresh就失败时返回false；真正开始时才返回true，不会永远等不到通知。
    func waitForFirstAsset() async -> Bool {
        if firstStarted {
            return true
        }
        if finished {
            return false
        }
        return await withCheckedContinuation { observer = $0 }
    }

    /// 测试在实际Task结束时调用，唤醒提前失败的开始门。
    func scanFinished() {
        finished = true; observer?.resume(returning: false); observer = nil
    }

    /// 放行实际fresh await；可在测试失败/取消清理中重复调用，不会二次恢复continuation。
    func releaseFirstAsset() {
        released = true; held?.resume(); held = nil
    }

    /// 失败/超时也释放两个门，避免本例挂起污染统一CI。
    func stop() {
        scanFinished(); releaseFirstAsset()
    }
}
